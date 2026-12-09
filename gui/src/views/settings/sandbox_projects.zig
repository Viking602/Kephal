const std = @import("std");
const ui = @import("ui");
const w = ui.widgets;
const m = @import("mod.zig");
const l = @import("controls.zig");
const g = @import("tabs_general.zig");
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
    for (labels, icons, actions, 0..) |label, icon, action, i| {
        const col = l.column(r, i, 3, 8);
        const btn = rect(col.x, col.y + @max(0, (col.h - 30) / 2), col.w, @min(col.h, 30));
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

fn paintProjectBadge(c: *w.UiContext, r: w.Rect, project: pcol.Project) !void {
    const ic = project.Icon orelse pcol.ProjectIcon{};
    const sw = swatchFor(ic.color, m.fallback(project.Name, project.Path));
    const bg = ui.theme.hex(if (c.palette.dark) sw.dark_bg else sw.light_bg);
    const fg = ui.theme.hex(if (c.palette.dark) sw.dark_fg else sw.light_fg);
    try c.border(r, r.h * 0.28, bg, alpha(fg, 0.22), 1 / c.scale);
    if (m.equal(ic.kind, "lucide")) {
        try c.icon(symbolIcon(ic.name), l.centered(r, r.w * 0.56, r.h * 0.56), fg);
    } else {
        const src = m.fallback(ic.text, m.fallback(project.Name, "P"));
        const mono = src[0..@min(src.len, 2)];
        try c.labelWeight(r, mono, r.h * 0.44, .bold, fg, true);
    }
}

const IconPopCtx = struct {
    frame: *m.Frame,
    project: pcol.Project,
};

fn projectIconPopoverBody(c: *w.UiContext, r: w.Rect) !void {
    const ctx: *IconPopCtx = @ptrCast(@alignCast(c.user_data.?));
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
    try c.labelWeight(rect(inner.x, y, inner.w, 16), s.local("Color", "颜色"), 11.5, .semibold, c.palette.text_subtle, false);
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
        try c.labelWeight(rect(inner.x, y, inner.w, 16), s.local("Symbol", "符号"), 11.5, .semibold, c.palette.text_subtle, false);
        y += 20;
        for (0..2) |row_i| {
            const sym_row = rect(inner.x, y, inner.w, 34);
            for (0..6) |col_i| {
                const idx = row_i * 6 + col_i;
                const sym = project_symbols[idx];
                const cell = l.column(sym_row, col_i, 6, 4);
                const sel = std.ascii.eqlIgnoreCase(m.fallback(cur.name, "folder"), sym.key);
                const act = try c.control(w.childId(id("proj.icon.sym"), idx), cell, true);
                try c.border(cell, 8, if (sel) c.palette.accent_surface else if (act.hovered) c.palette.surface_hover else c.palette.surface, if (sel) c.palette.accent else c.palette.border_subtle, 1 / c.scale);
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
        try c.labelWeight(rect(inner.x, y, inner.w, 16), s.local("Custom initials", "自定义缩写"), 11.5, .semibold, c.palette.text_subtle, false);
        y += 20;
        const txt_key = m.keyed(id("proj.icon.text"), proj.ID);
        const ed = try s.editor(txt_key, cur.text, false);
        const inp = try w.textInput(c, txt_key, rect(inner.x, y, inner.w - 68, 30), ed, .{ .placeholder = "KP" });
        const apply_btn = try l.accentButton(c, id("proj.icon.apply"), rect(inner.right() - 62, y + 1, 62, 28), s.local("Apply", "应用"), null, true);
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

pub fn paintProjects(p: *Pane) !void {
    const f = p.f;
    const s = f.s;
    const c = f.c;
    try p.section(s.local("Add a project", "添加项目"));
    _ = try p.edit(id("clone.url"), s.local("Repository URL", "Git 仓库地址"), "", "https://");
    try projectButtons(f, p.row(36), id("project.actions"));

    if (s.data.projects.len == 0) {
        try p.note(s.local("No projects yet", "暂无项目"));
        return;
    }

    // Active project selector strip (when multiple projects exist)
    var active = s.data.projects[0];
    if (s.selected_project) |sel_key| {
        for (s.data.projects) |proj| if (m.keyed(id("project"), proj.ID) == sel_key) {
            active = proj;
            break;
        };
    }
    try p.section(s.local("Manage projects", "管理项目"));
    for (s.data.projects, 0..) |project, pi| {
        const key = m.keyed(id("project"), project.ID);
        const is_sel = m.equal(project.ID, active.ID);
        const row = p.row(44);
        if (!row.intersect(p.view).isEmpty()) {
            const act = try c.control(w.childId(key, 10), row, true);
            if (is_sel) try ui.glass.paintLiquidActivePill(c, row, 10, 1) else if (act.hovered) try l.hoverGlass(c, row, 10);
            var badge_right = row.right() - 8;
            if (project.Archived) {
                const albl = s.tr(.archive);
                const am = try c.text.measure(albl, .{ .px = 11 * c.scale }, 0);
                const aw = @max(44, @ceil(am.width / c.scale) + 14);
                try w.badge(c, rect(badge_right - aw, row.y + 12, aw, 20), albl, .neutral);
                badge_right -= aw + 4;
            }
            if (project.Pinned) {
                const plbl = s.tr(.pin);
                const pm = try c.text.measure(plbl, .{ .px = 11 * c.scale }, 0);
                const pw = @max(40, @ceil(pm.width / c.scale) + 14);
                try w.badge(c, rect(badge_right - pw, row.y + 12, pw, 20), plbl, .accent);
                badge_right -= pw + 4;
            }
            const text_w = @max(40, badge_right - (row.x + 44) - 4);
            try paintProjectBadge(c, rect(row.x + 8, row.y + 8, 28, 28), project);
            try c.labelWeight(rect(row.x + 44, row.y + 4, text_w, 18), m.fallback(project.Name, project.Path), 13.5, .semibold, c.palette.text, false);
            try c.label(rect(row.x + 44, row.y + 22, text_w, 16), project.Path, 11.5, c.palette.text_muted, false);
            if (act.clicked) {
                s.selected_project = key;
                s.project_icon_pop_open = false;
                s.project_confirm_delete = null;
                c.requestFrame();
            }
        }
        _ = pi;
    }

    // Selected Project Detail: Name, Icon Picker, Default Session Config, Checkouts/Worktrees, Pin/Archive/2-step Delete
    const pkey = m.keyed(id("project"), active.ID);
    try p.section(try f.fmt("{s} · {s}", .{ s.local("Project settings", "项目设置"), m.fallback(active.Name, active.Path) }));

    // Editable Project Name
    const name_key = w.childId(pkey, 20);
    const name_ed = try s.editor(name_key, active.Name, false);
    const name_r = try p.flatRow(s.local("Project name", "项目名称"), active.Path, @min(320, p.body.w * 0.55), 30, true);
    if (!name_r.intersect(p.view).isEmpty()) {
        const sw = try l.buttonWidth(c, s.tr(.save), .save);
        const inp = try w.textInput(c, name_key, rect(name_r.x, name_r.y, @max(60, name_r.w - sw - 6), 30), name_ed, .{ .placeholder = s.local("Project name", "项目名称") });
        const clicked = try l.accentButton(c, w.childId(pkey, 21), rect(name_r.right() - sw, name_r.y + 1, sw, 28), s.tr(.save), .save, true);
        if (inp.submitted or clicked) {
            const trimmed = std.mem.trim(u8, name_ed.text(), " \t");
            if (trimmed.len > 0) try f.emit(.{ .project_update = .{ .ProjectID = active.ID, .Name = trimmed } });
        }
    }

    // Custom Icon Picker
    const icon_r = try p.flatRow(s.local("Project icon", "项目图标"), s.local("Customize monogram initials, symbol, and badge color.", "自定义字母缩写、符号与徽章配色。"), 156, 30, true);
    if (!icon_r.intersect(p.view).isEmpty()) {
        try paintProjectBadge(c, rect(icon_r.x, icon_r.y + 2, 26, 26), active);
        const trig = rect(icon_r.x + 34, icon_r.y + 1, icon_r.w - 34, 28);
        if (try l.glassButton(c, w.childId(pkey, 22), trig, s.local("Choose icon", "选择图标"), .palette, true)) {
            s.project_icon_pop_open = !s.project_icon_pop_open;
            c.requestFrame();
        }
        if (s.project_icon_pop_open) {
            var open = true;
            var pop_ctx = IconPopCtx{ .frame = f, .project = active };
            const old_ud = c.user_data;
            c.user_data = &pop_ctx;
            defer c.user_data = old_ud;
            _ = try w.popover(c, w.childId(pkey, 23), trig, .{ .w = 290, .h = 266 }, &open, projectIconPopoverBody);
            if (!open) s.project_icon_pop_open = false;
        }
    }

    // Default Session Config (runtime / model / effort / service_tier / workspace_mode)
    var rt_ids: [g.runtime_ids.len + 1]m.Str = undefined;
    var rt_labels: [g.runtime_names.len + 1]m.Str = undefined;
    rt_ids[0] = "";
    rt_labels[0] = s.local("Global default", "全局默认");
    @memcpy(rt_ids[1..], &g.runtime_ids);
    @memcpy(rt_labels[1..], &g.runtime_names);
    if (try l.choice(f, w.childId(pkey, 24), try p.flatRow(s.tr(.default_agent), "", 210, 30, true), &rt_labels, l.selected(&rt_ids, active.DefaultRuntime))) |ri| {
        try f.emit(.{ .project_update = .{ .ProjectID = active.ID, .DefaultRuntime = rt_ids[ri] } });
    }
    const model_ed = try s.editor(w.childId(pkey, 25), active.DefaultModel, false);
    const mod_r = try p.flatRow(s.local("Default model", "默认模型"), "", 240, 30, true);
    if (!mod_r.intersect(p.view).isEmpty()) {
        const sw = @max(62, try l.buttonWidth(c, s.tr(.save), null));
        const inp = try w.textInput(c, w.childId(pkey, 25), rect(mod_r.x, mod_r.y, @max(60, mod_r.w - sw - 6), 30), model_ed, .{ .placeholder = s.local("Inherit runtime default", "继承运行时默认") });
        if (inp.submitted or try l.accentButton(c, w.childId(pkey, 26), rect(mod_r.right() - sw, mod_r.y + 1, sw, 28), s.tr(.save), null, true)) {
            try f.emit(.{ .project_update = .{ .ProjectID = active.ID, .DefaultModel = std.mem.trim(u8, model_ed.text(), " \t") } });
        }
    }
    const efforts = [_]m.Str{ "", "low", "medium", "high", "xhigh", "max", "ultra" };
    const effort_labels = [_]m.Str{ s.local("Default", "默认"), s.local("Low", "低"), s.local("Medium", "中"), s.local("High", "高"), s.local("Extra high", "极高"), s.local("Max", "最大"), s.local("Ultra", "极致") };
    if (try l.choice(f, w.childId(pkey, 27), try p.flatRow(s.tr(.reasoning_effort), "", 180, 30, true), &effort_labels, l.selected(&efforts, active.DefaultEffort))) |ei| {
        try f.emit(.{ .project_update = .{ .ProjectID = active.ID, .DefaultEffort = efforts[ei] } });
    }
    const tiers = [_]m.Str{ "", "standard", "fast" };
    const tier_labels = [_]m.Str{ s.local("Default", "默认"), s.local("Standard", "标准"), s.local("Fast", "极速") };
    if (try p.segmentAt(w.childId(pkey, 28), try p.flatRow(s.tr(.service_tier), "", 210, 30, true), &tier_labels, l.selected(&tiers, active.DefaultServiceTier))) |ti| {
        try f.emit(.{ .project_update = .{ .ProjectID = active.ID, .DefaultServiceTier = tiers[ti] } });
    }
    const ws_modes = [_]m.Str{ "", "worktree", "direct" };
    const ws_labels = [_]m.Str{ s.local("Auto", "自动"), s.local("Worktree", "工作树"), s.local("Direct", "直接目录") };
    if (try p.segmentAt(w.childId(pkey, 29), try p.flatRow(s.tr(.workspace_mode), "", 220, 30, false), &ws_labels, l.selected(&ws_modes, active.WorkspaceMode))) |wi| {
        try f.emit(.{ .project_update = .{ .ProjectID = active.ID, .WorkspaceMode = ws_modes[wi] } });
    }

    // Checkouts / Worktrees Card
    try p.section(s.local("Checkouts & worktrees", "Git 检出与工作树"));
    try p.pair(s.local("Git root", "Git 根目录"), m.fallback(active.GitRoot, active.Path));
    try p.pair(s.local("Branch", "当前分支"), m.fallback(active.Branch, "—"));
    if (active.BaseCommit.len > 0) try p.pair(s.local("Base commit", "基准提交"), active.BaseCommit[0..@min(active.BaseCommit.len, 10)]);
    try p.pair(s.local("Working tree", "工作树状态"), if (active.HasChanges) s.local("Modified", "有未提交更改") else s.local("Clean", "干净"));
    var wt_count: usize = 0;
    for (s.data.threads) |th| {
        if (m.equal(th.ProjectID, active.ID) and th.Worktree.len > 0) {
            wt_count += 1;
            try p.pair(m.fallback(th.Branch, m.fallback(th.Title, th.ID)), th.Worktree);
        }
    }
    if (wt_count == 0) try p.note(s.local("No active isolated worktrees for this project.", "该项目暂无活跃的隔离工作树。"));

    // Pin / Archive / 2-step Delete confirmation
    const act_r = p.row(32);
    if (!act_r.intersect(p.view).isEmpty()) {
        const c0 = l.column(act_r, 0, 3, 8);
        const c1 = l.column(act_r, 1, 3, 8);
        const c2 = l.column(act_r, 2, 3, 8);
        if (try l.glassButton(c, w.childId(pkey, 0), rect(c0.x, c0.y + 1, c0.w, 30), if (active.Pinned) s.tr(.unpin) else s.tr(.pin), .pin, true)) {
            try f.emit(.{ .project_pin = .{ .id = active.ID, .enabled = !active.Pinned } });
        }
        if (try l.glassButton(c, w.childId(pkey, 1), rect(c1.x, c1.y + 1, c1.w, 30), if (active.Archived) s.local("Unarchive", "取消归档") else s.tr(.archive), .archive, true)) {
            try f.emit(.{ .project_archive = .{ .id = active.ID, .enabled = !active.Archived } });
        }
        const confirming = s.project_confirm_delete == pkey;
        const del_r = rect(c2.x, c2.y + 1, c2.w, 30);
        const del_lbl = if (confirming) s.local("Confirm remove", "确认移除") else s.local("Remove", "移除");
        const del_clicked = if (confirming)
            try l.dangerGlassButton(c, w.childId(pkey, 2), del_r, del_lbl, .trash, true)
        else
            try l.glassButton(c, w.childId(pkey, 2), del_r, del_lbl, .trash, true);
        if (del_clicked) {
            if (confirming) {
                s.project_confirm_delete = null;
                try f.emit(.{ .project_remove = active.ID });
            } else {
                s.project_confirm_delete = pkey;
                c.requestFrame();
            }
        }
    }
    if (s.project_confirm_delete == pkey) {
        try l.banner(p, s.local("Click Confirm remove again to unregister this project from Kephal (local files are preserved).", "再次点击“确认移除”将从 Kephal 移除此项目（本地文件不会被删除）。"), .warning);
    }
}

pub fn paintSandbox(p: *Pane) !void {
    const f = p.f;
    const s = f.s;
    const c = f.c;
    var cfg = s.data.settings.sandbox;
    try p.section(s.tr(.sandbox_backend));
    const options = s.data.sandbox_backends;
    if (s.sandbox_mode == id(cfg.backend)) s.sandbox_mode = null;
    if (s.sandbox_network == cfg.network) s.sandbox_network = null;
    if (s.sandbox_ssh_agent == cfg.ssh_agent) s.sandbox_ssh_agent = null;
    if (s.sandbox_gpu == cfg.gpu) s.sandbox_gpu = null;
    if (options.len == 0) try p.pair(s.local("Current backend", "当前后端"), m.fallback(cfg.backend, "none"));
    for (options) |opt| if (s.sandbox_mode == id(opt.id)) {
        cfg.backend = opt.id;
        break;
    };
    for (options) |opt| {
        const key = m.keyed(id("sandbox.mode"), opt.id);
        const r = p.row(54);
        if (r.intersect(p.view).isEmpty()) continue;
        if ((try w.selectableCard(c, key, r, .{
            .label = s.local(opt.name, m.fallback(opt.name_zh, opt.name)),
            .subtitle = s.local(opt.desc, m.fallback(opt.desc_zh, opt.desc)),
            .disabled = !m.equal(opt.id, "none") and !(opt.available and opt.implemented),
            .selected = m.equal(opt.id, m.fallback(cfg.backend, "none")),
        })).clicked) {
            s.sandbox_mode = id(opt.id);
            cfg.backend = opt.id;
            c.requestFrame();
        }
    }

    // Prepare editors up front so Save/Test buttons always include all edited fields
    var rw_paths: std.ArrayList(m.Str) = .empty;
    var ro_paths: std.ArrayList(m.Str) = .empty;
    for (cfg.extra_binds orelse &.{}) |bind| {
        if (m.equal(bind.access, "rw")) {
            try rw_paths.append(c.temp(), bind.path);
        } else if (m.equal(bind.access, "ro")) {
            try ro_paths.append(c.temp(), bind.path);
        }
    }
    const roots_key = id("sandbox.roots");
    const ro_key = id("sandbox.ro_roots");
    const img_key = id("sandbox.image");
    const roots = try s.editor(roots_key, try std.mem.join(c.temp(), "\n", rw_paths.items), true);
    const ro_roots = try s.editor(ro_key, try std.mem.join(c.temp(), "\n", ro_paths.items), true);
    const img_ed = try s.editor(img_key, cfg.container_image, false);

    try p.section(s.local("Writable roots", "可写目录"));
    _ = try w.textArea(c, roots_key, p.row(80), roots, .{ .placeholder = s.local("One directory per line", "每行一个目录") });
    const network = s.sandbox_network orelse cfg.network orelse true;
    if (try p.toggle(id("sandbox.network"), s.local("Allow network access", "允许网络访问"), network)) |v| {
        s.sandbox_network = v;
        c.requestFrame();
    }
    if (s.sandbox_network) |v| cfg.network = v;
    cfg.ssh_agent = s.sandbox_ssh_agent orelse cfg.ssh_agent;
    cfg.gpu = s.sandbox_gpu orelse cfg.gpu;
    cfg.container_image = std.mem.trim(u8, img_ed.text(), " \t");

    // Visible diagnostic status card
    if (s.data.sandbox_status.len != 0) {
        const is_err = matches(s.data.sandbox_status, "error") or matches(s.data.sandbox_status, "fail");
        try l.banner(p, s.data.sandbox_status, if (is_err) .danger else .info);
    }

    const r = p.row(32);
    var emit_kind: ?u8 = null;
    if (!r.intersect(p.view).isEmpty()) {
        const test_lbl = s.tr(.sandbox_test);
        const save_lbl = s.tr(.save);
        const save_w = @min(r.w * 0.48, @max(88, try l.buttonWidth(c, save_lbl, .save)));
        const test_w = @min(r.w - save_w - 8, @max(96, try l.buttonWidth(c, test_lbl, .shield_check)));
        if (try l.glassButton(c, w.childId(id("sandbox.actions"), 0), rect(r.right() - save_w - 8 - test_w, r.y + 2, test_w, 28), test_lbl, .shield_check, true)) {
            emit_kind = 0;
        }
        if (try l.accentButton(c, w.childId(id("sandbox.actions"), 1), rect(r.right() - save_w, r.y + 2, save_w, 28), save_lbl, .save, true)) {
            emit_kind = 1;
        }
    }

    // Container image, SSH Agent, GPU passthrough, and Read-Only Bind Mounts
    try p.section(s.local("Container, devices & read-only mounts", "容器镜像、设备透传与只读挂载"));
    const img_r = try p.field(s.local("Container image", "容器镜像"));
    if (!img_r.intersect(p.view).isEmpty()) _ = try w.textInput(c, img_key, img_r, img_ed, .{ .placeholder = "ghcr.io/kephal/sandbox:latest" });
    cfg.container_image = std.mem.trim(u8, img_ed.text(), " \t");

    if (try p.toggle(id("sandbox.ssh_agent"), s.local("Forward SSH agent", "透传 SSH Agent"), cfg.ssh_agent)) |v| {
        s.sandbox_ssh_agent = v;
        cfg.ssh_agent = v;
        c.requestFrame();
    }
    if (try p.toggle(id("sandbox.gpu"), s.local("GPU passthrough", "透传 GPU 设备"), cfg.gpu)) |v| {
        s.sandbox_gpu = v;
        cfg.gpu = v;
        c.requestFrame();
    }
    try p.note(s.local("Extra read-only mounts (one directory per line)", "额外只读挂载目录（每行一个路径）"));
    _ = try w.textArea(c, ro_key, p.row(64), ro_roots, .{ .placeholder = "/usr/local/share" });

    // Per-project override selector
    if (s.data.projects.len > 0) {
        try p.section(s.local("Per-project overrides", "按项目单独覆盖"));
        const pnames = try c.temp().alloc(m.Str, s.data.projects.len);
        for (s.data.projects, pnames) |pr, *nm| nm.* = m.fallback(pr.Name, pr.Path);
        s.sandbox_project_idx = @min(s.sandbox_project_idx, s.data.projects.len - 1);
        if (try p.menu(id("sandbox.proj.pick"), s.local("Project", "项目"), pnames, s.sandbox_project_idx)) |pi| {
            s.sandbox_project_idx = pi;
            s.sandbox_project_backend = null;
            s.sandbox_project_read = null;
        }
        const proj = s.data.projects[s.sandbox_project_idx];
        const existing_ov = if (cfg.projects) |pmap| pmap.map.get(proj.Path) orelse pcol.SandboxProjectOverride{} else pcol.SandboxProjectOverride{};
        const ov_backends = [_]m.Str{ "", "none", "docker", "wsl", "seatbelt", "bwrap" };
        const ov_labels = [_]m.Str{ s.local("Inherit global", "继承全局"), s.local("No sandbox", "禁用沙箱"), "Docker", "WSL", "Seatbelt", "Bubblewrap" };
        var cur_ov_backend = existing_ov.backend;
        for (ov_backends) |b_id| if (s.sandbox_project_backend == id(b_id)) {
            cur_ov_backend = b_id;
            break;
        };
        if (try p.menu(id("sandbox.proj.backend"), s.local("Backend override", "后端覆盖"), &ov_labels, l.selected(&ov_backends, cur_ov_backend))) |bi| {
            s.sandbox_project_backend = id(ov_backends[bi]);
            cur_ov_backend = ov_backends[bi];
        }
        const read_val = s.sandbox_project_read orelse existing_ov.project_read;
        if (try p.toggle(id("sandbox.proj.readonly"), s.local("Mount project read-only", "项目目录只读挂载"), read_val)) |v| {
            s.sandbox_project_read = v;
        }
        if (s.sandbox_project_backend != null or s.sandbox_project_read != null) {
            var pmap = pcol.Map(pcol.SandboxProjectOverride){};
            if (cfg.projects) |existing| {
                var it = existing.map.iterator();
                while (it.next()) |e| try pmap.map.put(c.temp(), e.key_ptr.*, e.value_ptr.*);
            }
            try pmap.map.put(c.temp(), proj.Path, .{ .backend = cur_ov_backend, .project_read = s.sandbox_project_read orelse existing_ov.project_read });
            cfg.projects = pmap;
        }
    }

    // Effective Policy Preview panel
    if (s.data.sandbox_policy_preview.len > 0) {
        try p.section(s.local("Effective policy preview", "生效策略预览"));
        const prev_r = p.row(76);
        if (!prev_r.intersect(p.view).isEmpty()) {
            try c.border(prev_r, 8, c.palette.code_bg, c.palette.border_subtle, 1 / c.scale);
            const inner = prev_r.inset(.all(8));
            var lines = try c.text.layoutLines(c.temp(), s.data.sandbox_policy_preview, .{ .px = 11.5 * c.scale, .mono = true }, @max(1, inner.w * c.scale), .word, false);
            defer lines.deinit();
            try c.scene.pushClip(c.pixels(inner), 0);
            try lines.emitGlyphs(c.scene, inner.x * c.scale, inner.y * c.scale, c.palette.text_muted);
            try c.scene.popClip();
        }
    }

    if (emit_kind) |kind| {
        var binds: std.ArrayList(pcol.SandboxBind) = .empty;
        for (cfg.extra_binds orelse &.{}) |bind| {
            if (!m.equal(bind.access, "rw") and !m.equal(bind.access, "ro")) try binds.append(c.temp(), bind);
        }
        var ro_it = std.mem.tokenizeAny(u8, ro_roots.text(), "\r\n");
        while (ro_it.next()) |line| {
            const path = std.mem.trim(u8, line, " \t");
            if (path.len > 0) try binds.append(c.temp(), .{ .path = path, .access = "ro" });
        }
        var rw_it = std.mem.tokenizeAny(u8, roots.text(), "\r\n");
        while (rw_it.next()) |line| {
            const path = std.mem.trim(u8, line, " \t");
            if (path.len > 0) try binds.append(c.temp(), .{ .path = path, .access = "rw" });
        }
        cfg.extra_binds = binds.items;
        try f.emit(if (kind == 1) .{ .sandbox_save = cfg } else .{ .sandbox_test = cfg });
    }
}
