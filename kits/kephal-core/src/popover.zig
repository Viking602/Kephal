//! Positions use logical pixels. The caller decides the panel size and
//! preferred side. ZUI Kit flips and constrains the panel to the viewport.
const kit = @import("zui_kit").overlays_extra.popover;
const Rect = @import("geometry.zig").Rect;

pub const Placement = kit.Placement;

pub fn place(anchor: Rect, size: [2]f32, viewport: Rect, preferred: Placement, margin: f32) Rect {
    const placed = kit.placePopover(anchor.toZui(), size, viewport.toZui(), preferred, margin);
    return Rect.fromZui(placed.rect);
}

test "an offset viewport flips a panel above its anchor and clamps the right edge" {
    const viewport: Rect = .{ .x = -20, .y = 100, .w = 160, .h = 120 };
    const anchor: Rect = .{ .x = 108, .y = 190, .w = 20, .h = 20 };
    const panel = place(anchor, .{ 80, 50 }, viewport, .bottom_start, 4);
    try @import("std").testing.expectEqual(Rect{ .x = 56, .y = 136, .w = 80, .h = 50 }, panel);
}
