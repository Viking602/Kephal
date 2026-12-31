//! Logical pixel coordinates. Rectangles include the top and left edges and
//! exclude the bottom and right edges, so adjacent controls never overlap.
const zui = @import("zui");

pub const Vec2 = struct {
    x: f32 = 0,
    y: f32 = 0,

    pub fn add(a: Vec2, b: Vec2) Vec2 {
        return .{ .x = a.x + b.x, .y = a.y + b.y };
    }

    pub fn sub(a: Vec2, b: Vec2) Vec2 {
        return .{ .x = a.x - b.x, .y = a.y - b.y };
    }
};

pub const Size = struct { w: f32 = 0, h: f32 = 0 };

pub const Edges = struct {
    top: f32 = 0,
    right: f32 = 0,
    bottom: f32 = 0,
    left: f32 = 0,

    pub fn all(amount: f32) Edges {
        return .{ .top = amount, .right = amount, .bottom = amount, .left = amount };
    }

    pub fn symmetric(horizontal: f32, vertical: f32) Edges {
        return .{ .top = vertical, .right = horizontal, .bottom = vertical, .left = horizontal };
    }

    pub fn horizontalSum(e: Edges) f32 {
        return e.left + e.right;
    }

    pub fn verticalSum(e: Edges) f32 {
        return e.top + e.bottom;
    }
};

pub const Radii = struct {
    top_left: f32 = 0,
    top_right: f32 = 0,
    bottom_right: f32 = 0,
    bottom_left: f32 = 0,

    pub fn all(radius: f32) Radii {
        return .{ .top_left = radius, .top_right = radius, .bottom_right = radius, .bottom_left = radius };
    }
};

pub const Rect = struct {
    x: f32 = 0,
    y: f32 = 0,
    w: f32 = 0,
    h: f32 = 0,

    pub fn fromZui(r: zui.Rect) Rect {
        return .{ .x = r.x, .y = r.y, .w = r.w, .h = r.h };
    }

    pub fn toZui(r: Rect) zui.Rect {
        return .{ .x = r.x, .y = r.y, .w = r.w, .h = r.h };
    }

    pub fn size(r: Rect) Size {
        return .{ .w = r.w, .h = r.h };
    }

    pub fn right(r: Rect) f32 {
        return r.x + r.w;
    }

    pub fn bottom(r: Rect) f32 {
        return r.y + r.h;
    }

    pub fn isEmpty(r: Rect) bool {
        return r.w <= 0 or r.h <= 0;
    }

    pub fn contains(r: Rect, point: Vec2) bool {
        return point.x >= r.x and point.y >= r.y and point.x < r.right() and point.y < r.bottom();
    }

    /// Culling only needs the predicate. A zero-area selection or viewport
    /// inside a larger box must still be invisible.
    pub fn intersects(a: Rect, b: Rect) bool {
        return !a.isEmpty() and !b.isEmpty() and a.toZui().meets(b.toZui());
    }

    pub fn intersect(a: Rect, b: Rect) Rect {
        return fromZui(a.toZui().overlap(b.toZui()));
    }

    pub fn united(a: Rect, b: Rect) Rect {
        // Selections accumulate from an empty sentinel, never the origin.
        if (a.isEmpty()) return b;
        if (b.isEmpty()) return a;
        return fromZui(a.toZui().join(b.toZui()));
    }

    pub const @"union" = united;

    pub fn inset(r: Rect, e: Edges) Rect {
        return .{ .x = r.x + e.left, .y = r.y + e.top, .w = @max(0, r.w - e.horizontalSum()), .h = @max(0, r.h - e.verticalSum()) };
    }

    pub fn outset(r: Rect, e: Edges) Rect {
        return .{ .x = r.x - e.left, .y = r.y - e.top, .w = @max(0, r.w + e.horizontalSum()), .h = @max(0, r.h + e.verticalSum()) };
    }

    pub const clipTo = intersect;
};

/// Straight-alpha RGBA channels in [0, 1]. Hex uses CSS byte order RRGGBBAA.
pub const Color = struct {
    r: f32 = 0,
    g: f32 = 0,
    b: f32 = 0,
    a: f32 = 1,

    pub fn hex(rgba: u32) Color {
        return .{ .r = channel(rgba >> 24), .g = channel(rgba >> 16), .b = channel(rgba >> 8), .a = channel(rgba) };
    }

    fn channel(bits: u32) f32 {
        return @as(f32, @floatFromInt(bits & 255)) / 255.0;
    }

    pub fn premul(c: Color) Color {
        return .{ .r = c.r * c.a, .g = c.g * c.a, .b = c.b * c.a, .a = c.a };
    }
};

test "the ZUI visibility predicate agrees with clipping at empty and touching edges" {
    const viewport: Rect = .{ .x = 2, .y = 3, .w = 8, .h = 9 };
    const boxes = [_]Rect{
        .{},                                        .{ .x = 5, .y = 4, .w = 0, .h = 5 },
        .{ .x = 3, .y = 5, .w = 5, .h = -1 },       .{ .x = 10, .y = 5, .w = 2, .h = 2 },
        .{ .x = 9.75, .y = 11.75, .w = 2, .h = 2 }, .{ .x = -5, .y = -3, .w = 12, .h = 6 },
        viewport,
    };
    for (boxes) |box| {
        const visible = !box.intersect(viewport).isEmpty();
        try @import("std").testing.expectEqual(visible, box.intersects(viewport));
        try @import("std").testing.expectEqual(visible, viewport.intersects(box));
    }
}
