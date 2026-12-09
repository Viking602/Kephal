const std = @import("std");
const w = @import("widgets.zig");
const C = w.UiContext;
const Rect = w.Rect;
const glass = @import("glass.zig");
const rect = w.rect;
const num = @import("scene.zig").number;
pub const ModalOptions = struct {
    id: u64 = 0x4d4f44414c,
    open: ?*bool = null,
    content: ?w.View = null,
    radius: f32 = 18,
    dismiss_outside: bool = true,
};
pub const DismissResult = struct { dismissed: bool = false };
fn blocker(id: u64) u64 {
    return w.childId(id, std.math.maxInt(usize) - 1);
}
fn escape(c: *C, trap: u64) bool {
    if (c.layout.focus_trap != trap) return false;
    for (c.events.items) |e| if (e.input == .key and e.input.key.code == .escape) return true;
    return false;
}
fn outside(c: *C, trap: u64) bool {
    for (c.events.items) |e| if (e.target == trap and e.input == .down) return true;
    return false;
}
fn dismiss(open: ?*bool) DismissResult {
    if (open) |ptr| ptr.* = false;
    return .{ .dismissed = true };
}
pub fn glassModal(c: *C, viewport: Rect, r: Rect, o: ModalOptions) !DismissResult {
    if (o.open) |open| if (!open.*) return .{};
    const trap = blocker(o.id);
    if (escape(c, trap) or (o.dismiss_outside and outside(c, trap))) return dismiss(o.open);
    const parent = c.layer;
    try c.pushOverlay(trap, true);
    defer c.popOverlay();
    try c.region(trap, viewport, false, .default);
    try c.box(viewport, 0, .{ 0, 0, 0, if (c.palette.dark) 0.38 else 0.16 });
    try c.region(o.id, r, false, .default);
    try glass.paintOverlayGlass(c, r, o.radius, .modal);
    if (o.content) |paint| try paint(c, r);
    if (o.open) |open| if (!open.*) {
        _ = parent.children.pop();
        c.requestFrame();
        return .{ .dismissed = true };
    };
    return .{};
}
pub fn placePopover(view: Rect, anchor: Rect, width: f32, height: f32) Rect {
    const margin = @min(4, @min(view.w, view.h) / 2);
    const placed = @import("kit_popover").placePopover(
        .{ .x = anchor.x, .y = anchor.y, .w = anchor.w, .h = anchor.h },
        .{ @min(width, view.w - 2 * margin), @min(height, view.h - 2 * margin) },
        .{ .x = view.x, .y = view.y, .w = view.w, .h = view.h },
        .bottom_start,
        margin,
    ).rect;
    return rect(placed.x, placed.y, placed.w, placed.h);
}
pub fn popover(c: *C, id: u64, anchor: Rect, size: @import("core").geometry.Size, open: *bool, content: w.View) !DismissResult {
    if (!open.*) return .{};
    const trap = blocker(id);
    if (escape(c, trap) or outside(c, trap)) return dismiss(open);
    const r = placePopover(c.viewport, anchor, size.w, size.h);
    if (c.layout.focus_trap == trap) for (c.events.items) |e| {
        if (e.input == .key and (e.input.key.code == .down or e.input.key.code == .up))
            _ = c.layout.focusNext(e.input.key.code == .up);
    };
    const parent = c.layer;
    try c.pushOverlay(trap, false);
    defer c.popOverlay();
    try c.region(trap, c.viewport, false, .default);
    try c.region(id, r, false, .default);
    try glass.paintOverlayGlass(c, r, 14, .popover);
    try content(c, r);
    if (!open.*) {
        _ = parent.children.pop();
        c.requestFrame();
        return .{ .dismissed = true };
    }
    return .{};
}
pub const DropdownIcons = union(enum) {
    plain,
    files,
    runtimes: []const []const u8,
    models: struct { runtime: []const u8, ids: []const []const u8 },

    fn mark(icons: DropdownIcons, index: usize, label: []const u8) ?w.ItemMark {
        const logos = @import("rich").ai_logo;
        return switch (icons) {
            .plain => null,
            .files => .{ .file = label },
            .runtimes => |ids| if (index < ids.len) .{ .brand = logos.aiBrandSlug(ids[index]) } else null,
            .models => |m| if (index < m.ids.len) .{ .brand = logos.catalogModelBrandSlug(m.runtime, m.ids[index], label) } else null,
        };
    }
};

fn menu(c: *C, id: u64, anchor: Rect, options: []const []const u8, selected: usize, open: *bool, dropdown_icons: ?DropdownIcons) !w.IndexResult {
    var result = w.IndexResult{ .index = selected, .changed = false };
    const trap = blocker(id);
    if (dropdown_icons) |icons| {
        const label = if (selected < options.len) options[selected] else "";
        const pressed = try w.button(c, id, anchor, .{ .label = label, .mark = if (selected < options.len) icons.mark(selected, label) else null, .trailing = .chevron_down, .disabled = options.len == 0 });
        if (pressed.clicked) open.* = !open.*;
        for (c.events.items) |e| if (e.target == id and e.input == .key and e.input.key.code == .down) {
            open.* = true;
        };
    }
    if (!open.* or options.len == 0) {
        open.* = false;
        return result;
    }
    if (escape(c, trap) or outside(c, trap)) {
        open.* = false;
        return result;
    }
    const m = try c.memory(trap);
    const rows = @min(options.len, @as(usize, @intFromFloat(@max(1, @floor((c.viewport.h - 8) / 30)))));
    const r = placePopover(c.viewport, anchor, @max(144, anchor.w), 8 + num(rows) * 30);
    if (c.layout.focus_trap != trap) {
        m.index = @min(selected, options.len - 1);
        m.first = m.index -| (rows - 1);
    }
    m.index = @min(m.index, options.len - 1);
    m.first = @min(m.first, options.len - rows);
    for (c.events.items) |e| {
        if (c.layout.focus_trap != trap) continue;
        switch (e.input) {
            .key => |k| switch (k.code) {
                .tab => for (m.first..m.first + rows) |i| {
                    if (e.target == w.childId(id, i)) {
                        m.index = i;
                        break;
                    }
                },
                .down, .up, .home, .end => {
                    m.index = switch (k.code) {
                        .down => (m.index + 1) % options.len,
                        .up => (m.index + options.len - 1) % options.len,
                        .home => 0,
                        else => options.len - 1,
                    };
                    m.first = std.math.clamp(m.first, m.index -| (rows - 1), m.index);
                    _ = c.layout.setFocus(w.childId(id, m.index));
                },
                .enter, .space => {
                    open.* = false;
                    return .{ .index = m.index, .changed = m.index != selected };
                },
                else => {},
            },
            .move, .down => |p| if (r.inset(.all(4)).contains(p)) {
                m.index = @min(options.len - 1, m.first + @as(usize, @intFromFloat((p.y - r.y - 4) / 30)));
            },
            .scroll => |s| if (r.contains(s.at)) {
                const delta: usize = @intFromFloat(@max(1, @round(@abs(s.dy) / 30)));
                m.first = if (s.dy > 0) @min(options.len - rows, m.first +| delta) else m.first -| delta;
                m.index = std.math.clamp(m.index, m.first, m.first + rows - 1);
            },
            else => {},
        }
    }
    const parent = c.layer;
    try c.pushOverlay(trap, false);
    defer c.popOverlay();
    c.layer.initial_focus = w.childId(id, m.index);
    try c.region(trap, c.viewport, false, .default);
    try c.region(w.childId(trap, 0), r, false, .default);
    try glass.paintOverlayGlass(c, r, 12, .dropdown);
    for (m.first..m.first + rows) |i| {
        const tile = rect(r.x + 4, r.y + 4 + num(i - m.first) * 30, r.w - 8, 30);
        const row_id = w.childId(id, i);
        try c.region(row_id, tile, true, .pointer);
        if (i == m.index) try c.box(tile, 8, c.palette.accent_surface);
        var label = rect(tile.x + 7, tile.y, tile.w - 32, tile.h);
        const icons = dropdown_icons orelse DropdownIcons.plain;
        if (icons.mark(i, options[i])) |mark| {
            try mark.paint(c, rect(label.x, tile.y + 7, 16, 16));
            label = label.inset(.{ .left = 21 });
        }
        try c.label(label, options[i], 13, c.palette.text, false);
        if (i == selected) try c.icon(.check, rect(tile.right() - 21, tile.y + 7, 16, 16), c.palette.accent);
        for (c.events.items) |e| if (e.target == row_id and e.clicked) {
            open.* = false;
            result = .{ .index = i, .changed = i != selected };
        };
    }
    if (!open.*) {
        _ = parent.children.pop();
        c.requestFrame();
    }
    return result;
}
pub fn dropdown(c: *C, id: u64, anchor: Rect, options: []const []const u8, selected: usize, open: *bool) !w.IndexResult {
    return menu(c, id, anchor, options, selected, open, .plain);
}
pub fn dropdownWithIcons(c: *C, id: u64, anchor: Rect, options: []const []const u8, selected: usize, open: *bool, icons: DropdownIcons) !w.IndexResult {
    return menu(c, id, anchor, options, selected, open, icons);
}
/// The host opens at a context-click or keyboard menu anchor.
pub fn contextMenu(c: *C, id: u64, anchor: Rect, options: []const []const u8, selected: usize, open: *bool) !w.IndexResult {
    return menu(c, id, anchor, options, selected, open, null);
}
pub fn tooltip(c: *C, anchor: Rect, s: []const u8) !void {
    if (s.len == 0) return;
    const measured = try c.text.measure(s, .{ .px = 12 * c.scale }, 0);
    const r = placePopover(c.viewport, anchor, measured.width / c.scale + 16, 28);
    try c.pushOverlay(null, false);
    defer c.popOverlay();
    try w.glassCard(c, r, .{ .radius = 8 });
    try c.label(r.inset(.symmetric(6, 0)), s, 12, c.palette.text, true);
}
pub const Toast = @import("toast.zig").ToastItem;
pub fn toastOverlay(c: *C, viewport: Rect, toasts: []const Toast) !void {
    return @import("toast.zig").paint(c, viewport, toasts);
}
