const std = @import("std");
const g = @import("drawing.zig");
const studio = @import("mod.zig");
const rect = g.rect;
const Rect = g.Rect;
const Point = g.Point;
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
    /// Request fresh scrollback. The host publishes the result in Pane.capture.
    capture_context: ?*anyopaque = null,
    request_capture: ?*const fn (?*anyopaque, []const u8) void = null,
    focused: ?u64 = null,
    preview: ?u64 = null,
    scroll_x: f32 = 0,
    scroll_y: f32 = 0,
    drag: ?Point = null,

    fn lookup(t: *const State, key: ?u64) ?Pane {
        for (t.panes) |pane| if (paneId(pane.id) == key) return pane;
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

pub fn paint(c: *g.C, r: Rect, s: *studio.StudioState) !void {
    const t = &s.tern;
    try g.title(c, rect(r.x + 15, r.y + 8, r.w - 205, 34), .git_fork, "Tern workers");
    if (try g.button(c, g.id("tern.spawn"), rect(r.right() - 160, r.y + 8, 146, 34), "Spawn new pane", .primary)) {
        const focused = t.lookup(t.focused);
        s.emit(.{ .tern_spawn = .{ .parent_id = if (focused) |pane| pane.id else null } });
    }
    if (t.lookup(t.preview) == null) t.preview = null;
    const preview_h: f32 = if (t.preview != null) @min(150, r.h * 0.27) else 0;
    const v = rect(r.x + 12, r.y + 55, r.w - 24, r.h - 67 - preview_h);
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
    const content_w = g.num(depth_count) * col_stride - 74 + 40;
    const content_h = g.num(row_count) * row_stride - 22 + 40;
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
            try g.pill(c, rect(q.x + 12, q.y + 43, 69, 20), @tagName(pane.status), tint, 11);
            try c.label(rect(q.x + 90, q.y + 41, 126, 24), g.fallback(pane.runtime, "Terminal"), 12, c.palette.text_muted, false);
            if (try g.button(c, g.w.childId(key, 0), rect(q.x + 10, q.y + 76, 61, 26), "Focus", .secondary)) {
                t.focused = key;
                s.emit(.{ .tern_focus = pane.id });
                c.requestFrame();
            }
            if (try g.iconButton(c, g.w.childId(key, 1), rect(q.x + 86, q.y + 75, 30, 27), .camera, "Capture")) {
                t.preview = key;
                if (t.request_capture) |request| request(t.capture_context, pane.id);
                c.requestFrame();
            }
            if (try g.iconButton(c, g.w.childId(key, 2), rect(q.x + 132, q.y + 75, 30, 27), .rotate_cw, "Relaunch")) s.emit(.{ .tern_relaunch = pane.id });
            if (try g.iconButton(c, g.w.childId(key, 3), rect(q.x + 183, q.y + 75, 30, 27), .x, "Close pane")) s.emit(.{ .tern_close = pane.id });
        }
        if (n == 0) try c.label(v, "No Tern panes", 16, c.palette.text_muted, true);
    }
    if (t.lookup(t.preview)) |pane| {
        const q = rect(r.x + 12, r.bottom() - preview_h - 4, r.w - 24, preview_h - 8);
        try g.panel(c, q);
        try c.label(rect(q.x + 12, q.y + 4, q.w - 65, 24), try std.fmt.allocPrint(c.temp(), "Capture · {s}", .{g.fallback(pane.title, pane.id)}), 14, c.palette.text, false);
        if (try g.iconButton(c, g.id("tern.preview.close"), rect(q.right() - 38, q.y + 4, 27, 23), .x, "Close capture")) {
            t.preview = null;
            c.requestFrame();
        }
        const text = g.fallback(pane.capture, "Waiting for pane output");
        try g.outputTail(c, rect(q.x + 12, q.y + 30, q.w - 24, q.h - 34), text, c.palette.terminal_fg);
    }
}
