const std = @import("std");
const core = @import("core");
const g = @import("drawing.zig");
const studio = @import("mod.zig");
const tr = studio.tr;
const rect = g.rect;
const Rect = g.Rect;
const Point = g.Point;
const Editor = core.editor_core.EditorCore;

pub const Status = enum { running, idle, exited };
pub const Pane = struct {
    id: []const u8,
    parent_id: []const u8 = "",
    title: []const u8 = "",
    runtime: []const u8 = "",
    status: Status = .idle,
    capture: []const u8 = "",
};

pub const State = struct {
    /// Supplied by the pane host. List order only breaks ties within a depth.
    panes: []const Pane = &.{},
    /// External terminal host metadata & active lead-agent DAG link.
    host_name: []const u8 = "",
    host_connected: bool = false,
    active_dag_run_id: []const u8 = "",
    active_dag_name: []const u8 = "",
    /// Request fresh scrollback. The host publishes the result in Pane.capture.
    capture_context: ?*anyopaque = null,
    request_capture: ?*const fn (?*anyopaque, []const u8) void = null,
    focused: ?u64 = null,
    preview: ?u64 = null,
    scroll_x: f32 = 0,
    scroll_y: f32 = 0,
    drag: ?Point = null,
    launch_args: Editor,
    send_input: Editor,

    pub fn init(a: std.mem.Allocator) !State {
        var launch_args = try Editor.init(a, .{ .multiline = false });
        errdefer launch_args.deinit();
        return .{
            .launch_args = launch_args,
            .send_input = try Editor.init(a, .{ .multiline = false }),
        };
    }

    pub fn deinit(t: *State, _: std.mem.Allocator) void {
        t.launch_args.deinit();
        t.send_input.deinit();
    }

    fn lookup(t: *const State, key: ?u64) ?Pane {
        for (t.panes) |pane| if (paneId(pane.id) == key) return pane;
        return null;
    }

    fn targetPane(t: *const State) ?Pane {
        if (t.lookup(t.focused)) |pane| return pane;
        if (t.panes.len > 0) return t.panes[0];
        return null;
    }
};

pub fn paneId(id: []const u8) u64 {
    return g.itemId(g.id("tern.pane"), id);
}

const viewport_id = g.id("tern.viewport");
const Geometry = struct { parent: ?usize, depth: usize = 0, row: usize = 0 };

fn statusInk(c: *g.C, status: Status) g.Color {
    return switch (status) {
        .running => c.palette.run_accent,
        .idle => c.palette.success,
        .exited => c.palette.text_subtle,
    };
}

fn statusLabel(lang: studio.Language, status: Status) []const u8 {
    return switch (status) {
        .running => tr(lang, "running", "运行中"),
        .idle => tr(lang, "idle", "空闲"),
        .exited => tr(lang, "exited", "已退出"),
    };
}

fn statusCard(c: *g.C, bar: Rect, s: *studio.StudioState) !void {
    const t = &s.tern;
    const lang = s.language;
    const p = c.palette;
    try g.panel(c, bar);
    const inner = bar.inset(.symmetric(10, 6));

    // Left: host status dot + host name + pane count
    const running_count = blk: {
        var cnt: usize = 0;
        for (t.panes) |pane| if (pane.status == .running) {
            cnt += 1;
        };
        break :blk cnt;
    };
    const dot_col = if (t.host_connected or running_count > 0) p.success else p.text_subtle;
    try g.dot(c, .{ .x = inner.x + 6, .y = inner.y + inner.h * 0.5 }, 4, dot_col);
    const host = g.fallback(t.host_name, tr(lang, "Tern Host", "Tern 终端宿主"));
    const host_str = try std.fmt.allocPrint(c.temp(), "{s} · {d} {s}", .{ host, t.panes.len, tr(lang, "panes", "窗格") });
    const host_w = @min(210, inner.w * 0.25);
    try c.labelWeight(rect(inner.x + 16, inner.y, host_w, inner.h), host_str, 12.5, .semibold, p.text, false);

    // Custom launch args input + Launch / Attach / Focus / Relaunch / Close actions
    const target = t.targetPane();
    const target_id = if (target) |tp| tp.id else "";
    const has_target = target != null;
    const btn_h = inner.h;
    var rx = inner.right();
    if (has_target and inner.w >= 640) {
        if ((try g.w.iconButton(c, g.id("tern.bar.close"), rect(rx - 28, inner.y, 28, btn_h), .x, .{ .tooltip = tr(lang, "Close active pane", "关闭当前窗格") })).clicked)
            s.emit(.{ .tern_close = target_id });
        rx -= 32;
        if ((try g.w.iconButton(c, g.id("tern.bar.relaunch"), rect(rx - 28, inner.y, 28, btn_h), .rotate_cw, .{ .tooltip = tr(lang, "Relaunch active pane", "重启当前窗格") })).clicked)
            s.emit(.{ .tern_relaunch = target_id });
        rx -= 32;
        const att_w: f32 = if (lang == .zh_CN) 56 else 64;
        if (try g.button(c, g.id("tern.bar.attach"), rect(rx - att_w, inner.y, att_w, btn_h), tr(lang, "Attach", "附加"), .subtle))
            s.emit(.{ .tern_attach = target_id });
        rx -= att_w + 6;
        const foc_w: f32 = if (lang == .zh_CN) 56 else 60;
        if (try g.button(c, g.id("tern.bar.focus"), rect(rx - foc_w, inner.y, foc_w, btn_h), tr(lang, "Focus", "聚焦"), .secondary))
            s.emit(.{ .tern_focus = target_id });
        rx -= foc_w + 6;
    }

    const launch_w: f32 = if (lang == .zh_CN) 68 else 74;
    const launch_r = rect(rx - launch_w, inner.y, launch_w, btn_h);
    const launch_clicked = try g.button(c, g.id("tern.bar.launch"), launch_r, tr(lang, "Launch", "启动"), .primary);
    rx = launch_r.x - 6;

    const args_x = inner.x + 20 + host_w;
    const args_w = @max(80, rx - args_x);
    if (args_w >= 80) {
        const res = try g.w.textInput(c, g.id("tern.launch.args"), rect(args_x, inner.y, args_w, btn_h), &t.launch_args, .{
            .placeholder = tr(lang, "Custom launch args (e.g. --model sonnet)", "自定义启动参数…"),
            .font = .{ .px = 12 },
        });
        if (launch_clicked or res.submitted) {
            const focused = t.lookup(t.focused);
            s.emit(.{ .tern_launch = .{
                .parent_id = if (focused) |pane| pane.id else null,
                .args = std.mem.trim(u8, t.launch_args.text(), " \t\r\n"),
            } });
        }
    } else if (launch_clicked) {
        const focused = t.lookup(t.focused);
        s.emit(.{ .tern_launch = .{ .parent_id = if (focused) |pane| pane.id else null, .args = "" } });
    }
}

fn quickSendStrip(c: *g.C, bar: Rect, s: *studio.StudioState) !void {
    const t = &s.tern;
    const lang = s.language;
    try g.panel(c, bar);
    const inner = bar.inset(.symmetric(10, 5));
    const target = t.targetPane();
    const target_id = if (target) |tp| tp.id else "";
    const disabled = target == null;

    var x = inner.x;
    const btn_h = inner.h;
    const app_w: f32 = if (lang == .zh_CN) 82 else 90;
    if ((try g.w.button(c, g.id("tern.send.approve"), rect(x, inner.y, app_w, btn_h), .{ .variant = .accent_pill, .label = tr(lang, "Approve y", "同意 y"), .disabled = disabled })).clicked and !disabled) {
        s.emit(.{ .tern_send = .{ .pane_id = target_id, .data = "y\n" } });
    }
    x += app_w + 5;

    const int_w: f32 = if (lang == .zh_CN) 78 else 86;
    if ((try g.w.button(c, g.id("tern.send.ctrlc"), rect(x, inner.y, int_w, btn_h), .{ .variant = .danger, .label = "Ctrl+C", .disabled = disabled })).clicked and !disabled) {
        s.emit(.{ .tern_send = .{ .pane_id = target_id, .data = "\x03" } });
    }
    x += int_w + 5;

    const sp_w: f32 = if (lang == .zh_CN) 62 else 68;
    if ((try g.w.button(c, g.id("tern.split.h"), rect(x, inner.y, sp_w, btn_h), .{ .variant = .subtle, .label = tr(lang, "Split H", "水平分屏"), .disabled = disabled })).clicked and !disabled) {
        s.emit(.{ .tern_split = .{ .pane_id = target_id, .vertical = false } });
    }
    x += sp_w + 5;

    if ((try g.w.button(c, g.id("tern.split.v"), rect(x, inner.y, sp_w, btn_h), .{ .variant = .subtle, .label = tr(lang, "Split V", "垂直分屏"), .disabled = disabled })).clicked and !disabled) {
        s.emit(.{ .tern_split = .{ .pane_id = target_id, .vertical = true } });
    }
    x += sp_w + 8;

    const send_w: f32 = if (lang == .zh_CN) 64 else 70;
    const in_w = @max(60, inner.right() - x - send_w - 6);
    const res = try g.w.textInput(c, g.id("tern.send.input"), rect(x, inner.y, in_w, btn_h), &t.send_input, .{
        .placeholder = tr(lang, "Send command to focused pane (tern.send)…", "向聚焦窗格发送命令 (tern.send)…"),
        .font = .{ .px = 12 },
    });
    const txt = std.mem.trim(u8, t.send_input.text(), "\r\n");
    const send_btn = try g.w.button(c, g.id("tern.send.btn"), rect(inner.right() - send_w, inner.y, send_w, btn_h), .{
        .variant = .primary,
        .label = tr(lang, "Send", "发送"),
        .disabled = disabled or txt.len == 0,
    });
    if ((send_btn.clicked or res.submitted) and !disabled and txt.len > 0) {
        const payload = try std.fmt.allocPrint(c.temp(), "{s}\n", .{txt});
        s.emit(.{ .tern_send = .{ .pane_id = target_id, .data = payload } });
        try t.send_input.setText("");
        c.requestFrame();
    }
}

pub fn paint(c: *g.C, r: Rect, s: *studio.StudioState) !void {
    const t = &s.tern;
    const lang = s.language;

    // Header bar with Lead-Agent DAG badge + Spawn button
    const dag_id = if (t.active_dag_run_id.len > 0) t.active_dag_run_id else s.dag.run_id;
    const has_dag = dag_id.len > 0;
    const spawn_w: f32 = if (lang == .zh_CN) 128 else 146;
    const dag_badge_w: f32 = if (has_dag) 168 else 0;
    try g.title(c, rect(r.x + 15, r.y + 8, @max(80, r.w - spawn_w - dag_badge_w - 42), 34), .git_fork, tr(lang, "Tern workers", "Tern 终端工作流"));

    if (has_dag) {
        const dag_r = rect(r.right() - spawn_w - dag_badge_w - 22, r.y + 10, dag_badge_w, 30);
        const dag_lbl = if (t.active_dag_name.len > 0)
            try std.fmt.allocPrint(c.temp(), "DAG · {s}", .{t.active_dag_name})
        else
            try std.fmt.allocPrint(c.temp(), "DAG · {s}", .{dag_id[0..@min(12, dag_id.len)]});
        if ((try g.w.button(c, g.id("tern.dag.badge"), dag_r, .{ .variant = .accent_pill, .leading = .workflow_dag, .label = dag_lbl })).clicked) {
            s.emit(.{ .tern_open_dag = dag_id });
            s.mode = .dag_canvas;
            c.requestFrame();
        }
    }

    if (try g.button(c, g.id("tern.spawn"), rect(r.right() - spawn_w - 14, r.y + 8, spawn_w, 34), tr(lang, "Spawn new pane", "新建终端窗格"), .primary)) {
        const focused = t.lookup(t.focused);
        s.emit(.{ .tern_spawn = .{ .parent_id = if (focused) |pane| pane.id else null } });
    }

    // External Terminal / Tern status card
    const status_r = rect(r.x + 12, r.y + 50, r.w - 24, 42);
    try statusCard(c, status_r, s);

    if (t.lookup(t.preview) == null) t.preview = null;
    const send_h: f32 = 42;
    const preview_h: f32 = if (t.preview != null) @min(144, r.h * 0.25) else 0;
    const top = status_r.bottom() + 8;
    const v = rect(r.x + 12, top, r.w - 24, @max(60, r.bottom() - top - send_h - preview_h - 14));

    const n = t.panes.len;
    const geo = try c.temp().alloc(Geometry, n);
    var ids: std.StringHashMapUnmanaged(usize) = .empty;
    for (t.panes, 0..) |pane, i| try ids.put(c.temp(), pane.id, i);
    for (t.panes, geo, 0..) |pane, *cell, i| {
        const parent = ids.get(pane.parent_id);
        cell.* = .{ .parent = if (pane.parent_id.len == 0 or parent == i) null else parent };
    }
    const rows = try c.temp().alloc(usize, n + 1);
    @memset(rows, 0);
    var depth_count: usize = 0;
    var row_count: usize = 0;
    for (geo) |*cell| {
        var parent = cell.parent;
        while (parent) |ix| {
            cell.depth += 1;
            if (cell.depth >= n) {
                cell.depth = 0;
                cell.parent = null;
                break;
            }
            parent = geo[ix].parent;
        }
        cell.row = rows[cell.depth];
        rows[cell.depth] += 1;
        row_count = @max(row_count, rows[cell.depth]);
        depth_count = @max(depth_count, cell.depth + 1);
    }
    const card_w: f32 = 230;
    const card_h: f32 = 113;
    const col_stride: f32 = card_w + 74;
    const row_stride: f32 = card_h + 22;
    const content_w = if (depth_count > 0) g.num(depth_count) * col_stride - 74 + 40 else 0;
    const content_h = if (row_count > 0) g.num(row_count) * row_stride - 22 + 40 else 0;
    for (c.events.items) |e| if (e.target == viewport_id) switch (e.input) {
        .down => |pt| t.drag = pt,
        .move, .up => |pt| {
            if (t.drag) |last| {
                t.scroll_x += last.x - pt.x;
                t.scroll_y += last.y - pt.y;
                t.drag = if (e.input == .up) null else pt;
            }
        },
        .blur => t.drag = null,
        else => {},
    };
    t.scroll_x = std.math.clamp(t.scroll_x, 0, @max(0, content_w - v.w));
    g.wheelOffset(c, viewport_id, &t.scroll_y, content_h, v.h);
    const x = v.x + @max(20, (v.w - content_w) / 2 + 20) - t.scroll_x;
    const y = v.y + @max(20, (v.h - content_h) / 2 + 20) - t.scroll_y;
    const boxes = try c.temp().alloc(Rect, n);
    for (geo, boxes) |cell, *box| box.* = rect(x + col_stride * g.num(cell.depth), y + row_stride * g.num(cell.row), card_w, card_h);
    {
        const clip = try g.Clip.begin(c, v, viewport_id);
        defer clip.end(c);
        try c.box(v, 0, c.palette.bg2);
        try c.region(viewport_id, v, false, .grab);
        for (geo, boxes, t.panes) |cell, child, pane| if (cell.parent) |ix| {
            const parent = boxes[ix];
            try g.edge(c, .{ .x = parent.right(), .y = parent.y + 40 }, .{ .x = child.x, .y = child.y + 40 }, 1, statusInk(c, pane.status));
        };
        for (t.panes, boxes) |pane, q| {
            if (q.intersect(v).isEmpty()) continue;
            const key = paneId(pane.id);
            const tint = statusInk(c, pane.status);
            try c.border(q, 11, c.palette.panel_opaque, if (key == t.focused) c.palette.accent else c.palette.border_strong, if (key == t.focused) 2 else 1);
            const mark = rect(q.x + 13, q.y + 12, 23, 23);
            if (pane.runtime.len > 0) try c.runtimeBrand(pane.runtime, mark, null) else try c.icon(.terminal, mark, c.palette.accent);
            try c.label(rect(q.x + 44, q.y + 6, q.w - 57, 30), g.fallback(pane.title, pane.id), 16, c.palette.text, false);
            try g.pill(c, rect(q.x + 12, q.y + 43, 69, 20), statusLabel(lang, pane.status), tint, 11);
            try c.label(rect(q.x + 90, q.y + 41, 126, 24), g.fallback(pane.runtime, tr(lang, "Terminal", "终端")), 12, c.palette.text_muted, false);
            if (try g.button(c, g.w.childId(key, 0), rect(q.x + 10, q.y + 76, 61, 26), tr(lang, "Focus", "聚焦"), .secondary)) {
                t.focused = key;
                s.emit(.{ .tern_focus = pane.id });
                c.requestFrame();
            }
            if (try g.iconButton(c, g.w.childId(key, 1), rect(q.x + 86, q.y + 75, 30, 27), .camera, tr(lang, "Capture", "捕获输出"))) {
                t.preview = key;
                if (t.request_capture) |request| request(t.capture_context, pane.id);
                c.requestFrame();
            }
            if (try g.iconButton(c, g.w.childId(key, 2), rect(q.x + 132, q.y + 75, 30, 27), .rotate_cw, tr(lang, "Relaunch", "重新启动"))) s.emit(.{ .tern_relaunch = pane.id });
            if (try g.iconButton(c, g.w.childId(key, 3), rect(q.x + 183, q.y + 75, 30, 27), .x, tr(lang, "Close pane", "关闭窗格"))) s.emit(.{ .tern_close = pane.id });
        }
        if (n == 0) try c.label(v, tr(lang, "No Tern panes", "暂无 Tern 窗格"), 16, c.palette.text_muted, true);
    }

    var bottom_y = v.bottom() + 6;
    if (t.lookup(t.preview)) |pane| {
        const q = rect(r.x + 12, bottom_y, r.w - 24, preview_h - 6);
        try g.panel(c, q);
        try c.label(rect(q.x + 12, q.y + 4, q.w - 65, 24), try std.fmt.allocPrint(c.temp(), "{s} · {s}", .{ tr(lang, "Capture", "捕获输出"), g.fallback(pane.title, pane.id) }), 14, c.palette.text, false);
        if (try g.iconButton(c, g.id("tern.preview.close"), rect(q.right() - 38, q.y + 4, 27, 23), .x, tr(lang, "Close capture", "关闭捕获"))) {
            t.preview = null;
            c.requestFrame();
        }
        const text = g.fallback(pane.capture, tr(lang, "Waiting for pane output", "等待窗格输出"));
        try g.outputTail(c, rect(q.x + 12, q.y + 30, q.w - 24, @max(0, q.h - 34)), text, c.palette.terminal_fg);
        bottom_y = q.bottom() + 6;
    }

    try quickSendStrip(c, rect(r.x + 12, r.bottom() - send_h - 6, r.w - 24, send_h), s);
}
