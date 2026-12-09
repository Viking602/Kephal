const std = @import("std");
const ui = @import("ui");
pub const w = ui.widgets;
pub const C = w.UiContext;
pub const Rect = w.Rect;
pub const Point = @import("core").geometry.Vec2;
pub const rect = w.rect;
pub const num = ui.scene.number;
pub const Color = w.Color;
pub const theme = ui.theme;

pub fn id(key: []const u8) u64 {
    return std.hash.Wyhash.hash(0x53545544494f, key);
}

pub fn itemId(parent: u64, key: []const u8) u64 {
    return std.hash.Wyhash.hash(parent, key);
}

pub const Clip = struct {
    previous: Rect,
    wheel: ?u64,

    pub fn begin(c: *C, r: Rect, wheel: ?u64) !Clip {
        const saved = Clip{ .previous = c.layer.clip, .wheel = c.layer.wheel };
        const clipped = r.intersect(saved.previous);
        try c.scene.pushClip(c.pixels(clipped), 0);
        c.layer.clip = clipped;
        if (wheel) |owner| c.layer.wheel = owner;
        return saved;
    }

    pub fn end(saved: Clip, c: *C) void {
        c.layer.clip = saved.previous;
        c.layer.wheel = saved.wheel;
        c.scene.popClip() catch unreachable;
    }
};

pub fn panel(c: *C, r: Rect) !void {
    try c.border(r, 12, c.palette.panel_opaque, c.palette.border_subtle, 1);
}

pub fn title(c: *C, r: Rect, icon: w.IconId, name: []const u8) !void {
    try c.icon(icon, rect(r.x, r.y + (r.h - 22) / 2, 22, 22), c.palette.accent);
    try c.label(rect(r.x + 32, r.y, r.w - 32, r.h), name, 19, c.palette.text, false);
}

pub fn button(c: *C, key: u64, r: Rect, label: []const u8, variant: w.ButtonVariant) !bool {
    return (try w.button(c, key, r, .{ .label = label, .variant = variant })).clicked;
}

pub fn iconButton(c: *C, key: u64, r: Rect, icon: w.IconId, label: []const u8) !bool {
    return (try w.iconButton(c, key, r, icon, .{ .tooltip = label })).clicked;
}

pub fn pill(c: *C, r: Rect, label: []const u8, tint: Color, font: f32) !void {
    try c.box(r, r.h / 2, theme.withAlpha(tint, 0.13));
    try c.label(r.inset(.symmetric(4, 0)), label, font, tint, true);
}

pub fn dot(c: *C, p: Point, radius: f32, ink: Color) !void {
    try c.box(rect(p.x - radius, p.y - radius, 2 * radius, 2 * radius), radius, ink);
}

// Scene boxes provide the rounded-rect primitive. Rotate its local capsule
// about the first endpoint and publish the screen-space damage bounds.
pub fn line(c: *C, start: Point, end: Point, width: f32, ink: Color) !void {
    const d = end.sub(start);
    const len = @sqrt(d.x * d.x + d.y * d.y);
    if (len < 0.001) return;
    const scale = c.scale;
    const r = width * scale / 2;
    try c.scene.box(.{ -r, -r, len * scale + 2 * r, 2 * r }, r, ink);
    const item = &c.scene.items.items[c.scene.items.items.len - 1];
    item.i.transform0 = .{ d.x / len, -d.y / len, start.x * scale, 1 };
    item.i.transform1 = .{ d.y / len, d.x / len, start.y * scale, 3 };
    item.classes = 1; // General shader evaluates coverage in local coordinates.
    item.area = .{
        .left = @intFromFloat(@floor(@min(start.x, end.x) * scale - r - 2)),
        .top = @intFromFloat(@floor(@min(start.y, end.y) * scale - r - 2)),
        .right = @intFromFloat(@ceil(@max(start.x, end.x) * scale + r + 2)),
        .bottom = @intFromFloat(@ceil(@max(start.y, end.y) * scale + r + 2)),
    };
}

pub fn bezier(a: Point, b: Point, c: Point, d: Point, t: f32) Point {
    const u = 1 - t;
    return .{ .x = u * u * u * a.x + 3 * u * u * t * b.x + 3 * u * t * t * c.x + t * t * t * d.x, .y = u * u * u * a.y + 3 * u * u * t * b.y + 3 * u * t * t * c.y + t * t * t * d.y };
}

pub fn edge(c: *C, a: Point, end: Point, scale: f32, ink: Color) !void {
    const handle = std.math.clamp(@abs(end.x - a.x) * 0.48, 42 * scale, 210 * scale);
    const back = end.x < a.x;
    const bow = @max(a.y, end.y) + 140 * scale;
    const b = Point{ .x = a.x + handle, .y = if (back) bow else a.y };
    const d = Point{ .x = end.x - handle, .y = if (back) bow else end.y };
    const spans: usize = @intFromFloat(std.math.clamp(@ceil((2 * handle + @abs(end.y - a.y) + @abs(end.x - a.x)) / 12), 12, 96));
    var last = a;
    for (1..spans + 1) |i| {
        const next = bezier(a, b, d, end, num(i) / num(spans));
        try line(c, last, next, @max(1.5, 2.6 * scale), ink);
        last = next;
    }
    const tangent = end.sub(d);
    const len = @sqrt(tangent.x * tangent.x + tangent.y * tangent.y);
    const dx = tangent.x / len;
    const dy = tangent.y / len;
    const tip = Point{ .x = end.x - 5 * scale * dx, .y = end.y - 5 * scale * dy };
    for ([_]f32{ -1, 1 }) |side| {
        try line(c, tip, .{ .x = tip.x - (8 * dx + side * 4 * dy) * scale, .y = tip.y - (8 * dy - side * 4 * dx) * scale }, @max(1.6, 2.5 * scale), ink);
    }
}

pub fn orthoEdge(c: *C, pts: []const Point, scale: f32, ink: Color, selected: bool) !void {
    if (pts.len < 2) return;
    const stroke = @max(1.5, (if (selected) @as(f32, 3.4) else 2.5) * scale);
    for (1..pts.len) |i| {
        try line(c, pts[i - 1], pts[i], stroke, ink);
    }
    const prev = pts[pts.len - 2];
    const end = pts[pts.len - 1];
    const d = end.sub(prev);
    const len = @sqrt(d.x * d.x + d.y * d.y);
    if (len < 0.001) return;
    const dx = d.x / len;
    const dy = d.y / len;
    const tip = Point{ .x = end.x - 4 * scale * dx, .y = end.y - 4 * scale * dy };
    for ([_]f32{ -1, 1 }) |side| {
        try line(c, tip, .{ .x = tip.x - (8 * dx + side * 4 * dy) * scale, .y = tip.y - (8 * dy - side * 4 * dx) * scale }, stroke, ink);
    }
}

pub fn wheelOffset(c: *C, owner: u64, offset: *f32, content: f32, viewport: f32) void {
    for (c.events.items) |ev| if (ev.target == owner and ev.input == .scroll) {
        offset.* += ev.input.scroll.dy;
    };
    offset.* = std.math.clamp(offset.*, 0, @max(0, content - viewport));
}

/// Display the most recent complete or partial output lines in time order.
pub fn outputTail(c: *C, r: Rect, bytes: []const u8, ink: Color) !void {
    const line_height = 18;
    const limit: usize = @intFromFloat(@floor(r.h / line_height));
    if (limit == 0) return;
    const text = std.mem.trimEnd(u8, bytes, "\r\n");
    var back = std.mem.splitBackwardsScalar(u8, text, '\n');
    for (0..limit) |_| _ = back.next() orelse break;
    const start = if (back.index) |separator| separator + 1 else 0;
    var lines = std.mem.splitScalar(u8, text[start..], '\n');
    var y = r.y;
    while (lines.next()) |line_bytes| : (y += line_height) {
        try c.label(rect(r.x, y, r.w, line_height), std.mem.trimEnd(u8, line_bytes, "\r"), 12, ink, false);
    }
}

pub fn firstLine(value: []const u8) []const u8 {
    return std.mem.trimEnd(u8, value[0 .. std.mem.findScalar(u8, value, '\n') orelse value.len], "\r");
}

pub fn fallback(value: []const u8, other: []const u8) []const u8 {
    return if (value.len == 0) other else value;
}
