const b = @import("mod.zig");
const w = b.w;
const rect = b.rect;
pub const height = 40;
pub const State = struct {
    buttons: [18]b.R = undefined,
    count: usize = 0,
    fn hit(s: *State, r: b.R) b.R {
        s.buttons[s.count] = r;
        s.count += 1;
        return r;
    }
};
extern "user32" fn IsZoomed(hwnd: ?*anyopaque) callconv(.winapi) i32;

fn maximized(c: *b.C) bool {
    if (@import("builtin").os.tag == .windows) {
        if (c.window) |window| return IsZoomed(window.hwnd) != 0;
    }
    return false;
}

fn chip(f: *b.Frame, r: b.R, icon: w.IconId, label: []const u8, key: ?u64) !bool {
    const c = f.c;
    const v = if (key) |id| try c.control(id, f.s.chrome.hit(r), true) else w.Interaction{};
    try c.border(r, 13, if (v.hovered) c.palette.surface_hover else c.palette.surface, if (v.focused) c.palette.focus else c.palette.border_subtle, 1);
    try c.icon(icon, rect(r.x + 9, r.y + 6, 14, 14), c.palette.icon_muted);
    try c.labelWeight(rect(r.x + 28, r.y, r.w - 34, r.h), label, 12.5, .medium, c.palette.text, false);
    return v.clicked;
}

pub fn paint(f: *b.Frame, view: b.R) !f32 {
    const c = f.c;
    const s = f.s;
    const bar = rect(view.x + 10, view.y + 10, @max(0, view.w - 20), height);
    s.chrome.count = 0;
    try b.ui.glass.paintIslandGlass(c, bar, 14, .toolbar);
    var edge = bar.right() - 6;
    inline for (.{ .{ "close", .x }, .{ "maximize", .maximize }, .{ "minimize", .minimize } }) |spec| {
        edge -= 28;
        const icon: w.IconId = if (comptime b.same(spec[0], "maximize")) (if (maximized(c)) .restore else .maximize) else spec[1];
        const tip = switch (icon) {
            .maximize => s.tr("Maximize", "最大化"),
            .restore => s.tr("Restore", "还原"),
            .minimize => s.tr("Minimize", "最小化"),
            else => s.tr("Close", "关闭"),
        };
        if ((try w.iconButton(c, b.id(spec[0]), s.chrome.hit(rect(edge, bar.y + 6, 28, 28)), icon, .{ .tooltip = tip })).clicked)
            try f.emit(@unionInit(b.WorkbenchAction, spec[0], {}));
        edge -= 2;
    }
    if (bar.w >= 300) {
        edge -= 6;
        inline for (.{ .{ "workspace.toggle", .panel_right }, .{ "drawer.toggle", .terminal } }, 0..) |spec, i| {
            edge -= 28;
            const v = try w.iconButton(c, b.id(spec[0]), s.chrome.hit(rect(edge, bar.y + 6, 28, 28)), spec[1], .{
                .active = if (i == 0) s.workspace_open else s.drawer_open,
                .tooltip = if (i == 0) s.tr("Workspace", "工作区") else s.tr("Terminal drawer", "终端抽屉"),
            });
            if (v.clicked) try f.emit(if (i == 0) .toggle_workspace_pane else .toggle_drawer);
            edge -= 4;
        }
    }
    if (bar.w > 450) {
        s.quota_rect = try b.quota_popover.headerPill(f, edge - 4, bar.y + 6);
        _ = s.chrome.hit(s.quota_rect);
        edge = s.quota_rect.x;
    } else {
        s.quota_open = false;
        s.quota_rect = .{};
    }
    if (bar.w >= 280) {
        const segment: f32 = if (s.language == .en and bar.w > 720) 66 else 48;
        const track = s.chrome.hit(rect(edge - 9 - 2 * segment - 7, bar.y + 6, 2 * segment + 7, 28));
        edge = track.x - 8;
        try c.border(track, 14, c.palette.surface, c.palette.border_subtle, 1);
        const position = try c.spring(b.id("cli.slide"), if (s.cli_mode) 1 else 0);
        try b.ui.glass.paintLiquidActivePill(c, rect(track.x + 2.5 + (segment + 2) * position, track.y + 2.5, segment, 23), 11.5, 1);
        for ([_][]const u8{ "GUI", "CLI" }, 0..) |label, i| {
            const tile = rect(track.x + 2.5 + b.num(i) * (segment + 2), track.y + 2.5, segment, 23);
            const v = try c.control(w.childId(b.id("cli.switch"), i), tile, true);
            try c.labelWeight(tile, label, 13, .medium, if (v.hovered or v.focused or s.cli_mode == (i == 1)) c.palette.text else c.palette.text_muted, true);
            if (v.clicked) try f.emit(.{ .set_cli_mode = i == 1 });
        }
    }
    var x = bar.x + 14;
    if (s.side.mode == .hidden and edge - x >= 28) {
        const toggle = s.chrome.hit(rect(x, bar.y + 6, 28, 28));
        if ((try w.iconButton(c, b.id("sidebar.toggle"), toggle, .panel_left, .{ .tooltip = s.tr("Show sidebar", "展开侧栏") })).clicked) s.side.mode = .expanded;
        x += 34;
    }
    if (edge - x >= 28) try c.kephalMark(rect(x, bar.y + (height - 14) / 2, 28, 14));
    x += 35;
    if (edge - x >= 50) try c.labelWeight(rect(x, bar.y, 52, height), "Kephal", 14, .bold, c.palette.text, false);
    x += 56;
    if (edge - x >= 62) {
        try c.box(rect(x, bar.y + 13.5, 1, 13), 0, c.palette.border);
        x += 10;
        const name = b.fallback(f.project.Name, s.tr("Projects", "项目"));
        const width = @min(180, edge - x, 36 + try b.textWidth(c, name, 12.5, .medium));
        if (try chip(f, rect(x, bar.y + 7, width, 26), .folder, name, b.id("project.picker"))) try f.emit(.open_project_picker);
        x += width + 8;
        if (f.project.Branch.len > 0 and edge - x >= 58) {
            const bw = @min(155, edge - x, 36 + try b.textWidth(c, f.project.Branch, 12.5, .medium));
            _ = try chip(f, rect(x, bar.y + 7, bw, 26), .git_branch, f.project.Branch, null);
        }
    }
    const daemon = if (f.store.daemon) |d| d.value else b.p.ConnectInfo{};
    if (f.store.connected and f.store.outdated_version and b.same(daemon.Backend, "kephal") and daemon.ActiveRuns == 0 and daemon.ActiveDAGRuns == 0 and f.store.active_runs.len == 0) {
        const r = rect(bar.x, bar.bottom() + 10, bar.w, 38);
        try c.box(r, 10, c.palette.warning_surface);
        try c.icon(.info, rect(r.x + 16, r.y + 10, 18, 18), c.palette.warning);
        try c.label(rect(r.x + 45, r.y, r.w - 210, r.h), b.app.i18n.tr(s.language, .backend_outdated), 14, c.palette.text, false);
        if ((try w.button(c, b.id("restart"), rect(r.right() - 154, r.y + 4, 142, 30), .{ .label = s.tr("Restart Backend", "重启后端"), .leading = .refresh })).clicked) try f.emit(.restart_daemon);
        return r.bottom();
    }
    return bar.bottom();
}
