const std = @import("std");
const w = @import("widgets.zig");
const C = w.UiContext;
const Rect = w.Rect;
const glass = @import("glass.zig");
const theme = @import("theme.zig");
const rect = w.rect;
const num = @import("scene.zig").number;
pub const ModalMotion = enum { dialog, sheet, none };
pub const ModalOptions = struct {
    id: u64 = 0x4d4f44414c,
    open: ?*bool = null,
    content: ?w.View = null,
    radius: f32 = 18,
    dismiss_outside: bool = true,
    scrim_alpha: ?f32 = null,
    scrim_color: ?w.Color = null,
    motion: ModalMotion = .dialog,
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
    const is_open = if (o.open) |open| open.* else true;
    const trap = blocker(o.id);
    var dismissed = false;
    if (is_open and (escape(c, trap) or (o.dismiss_outside and outside(c, trap)))) {
        if (o.open) |open| open.* = false;
        dismissed = true;
    }
    const want_open = is_open and !dismissed;
    const anim_id = w.childId(o.id, std.math.maxInt(usize) - 2);
    const mem = try c.memory(anim_id);
    if (!mem.flag and !want_open) {
        // Never opened yet or fully dismissed; do not mount or animate.
        return .{ .dismissed = dismissed };
    }
    const rm = c.scheduler.reduce_motion;
    const instant = c.instant_transition or o.motion == .none;
    if (mem.tween == null) {
        // Already-open initial mount (o.open == null or frame 1) starts settled at 1; interactive opens animate from 0.
        const start_v: f64 = if (instant or o.open == null or c.serial <= 1) 1 else 0;
        const enter_dur: f64 = if (start_v >= 1) 0 else if (rm) 0.15 else if (o.motion == .sheet) 0.18 else 0.22;
        const enter_ease: @import("core").motion.Easing = if (rm) .easeOut else .softEase;
        mem.tween = @import("core").motion.Tween.init(start_v, 1, enter_dur, enter_ease);
        mem.tween2 = @import("core").motion.Tween.init(start_v, 1, if (start_v >= 1) 0 else if (rm) 0.15 else 0.16, .easeOut);
        mem.flag = true;
    }
    const panel_tw = &mem.tween.?;
    const scrim_tw = &mem.tween2.?;
    const target: f64 = if (want_open) 1 else 0;
    if (panel_tw.to != target) {
        if (instant) {
            panel_tw.* = @import("core").motion.Tween.init(target, target, 0, .linear);
            scrim_tw.* = @import("core").motion.Tween.init(target, target, 0, .linear);
        } else if (want_open) {
            const dur: f64 = if (rm) 0.15 else if (o.motion == .sheet) 0.18 else 0.22;
            panel_tw.retargetProportional(1, dur, 0.06, if (rm) .easeOut else .softEase);
            scrim_tw.retargetProportional(1, if (rm) 0.15 else 0.16, 0.05, .easeOut);
        } else {
            const dur: f64 = if (rm) 0.15 else if (o.motion == .sheet) 0.13 else 0.12;
            panel_tw.retargetProportional(0, dur, 0.05, if (rm) .easeOut else if (o.motion == .sheet) .softEase else .exitEase);
            scrim_tw.retargetProportional(0, if (rm) 0.15 else 0.12, 0.05, .easeIn);
        }
    }
    if (instant) {
        panel_tw.snap();
        scrim_tw.snap();
    } else {
        _ = panel_tw.step(c.dt);
        _ = scrim_tw.step(c.dt);
    }
    const p: f32 = @floatCast(panel_tw.value);
    const sp: f32 = @floatCast(scrim_tw.value);
    if (!want_open and p <= 0.002 and sp <= 0.002) {
        mem.flag = false;
        mem.tween = null;
        mem.tween2 = null;
        return .{ .dismissed = dismissed };
    }
    if (panel_tw.active or scrim_tw.active) {
        // Animate on overlay motion layer so modal enter/exit never stalls under modal occlusion.
        c.active[1] = true;
    }

    const parent = c.layer;
    // Scrim layer (pure fade, never scaled)
    try c.pushOverlay(if (want_open) trap else null, want_open);
    defer c.popOverlay();
    c.layer.interactive = want_open;
    c.layer.motion_layer = .overlay;
    if (want_open) try c.region(trap, viewport, false, .default);
    const scrim_a = (o.scrim_alpha orelse (if (c.palette.dark) @as(f32, 0.38) else 0.16)) * sp;
    const scrim_col = if (o.scrim_color) |sc| theme.withAlpha(sc, sc[3] * sp) else w.Color{ 0, 0, 0, scrim_a };
    if (scrim_a > 0.001 or scrim_col[3] > 0.001) try c.box(viewport, 0, scrim_col);

    // Panel content layer (independent pose + opacity so scrim stays unscaled)
    const first_item = c.scene.items.items.len;
    const first_clip = c.scene.clips.items.len;
    if (want_open) try c.region(o.id, r, false, .default);
    try glass.paintOverlayGlass(c, r, o.radius, .modal);
    if (o.content) |paint| try paint(c, r);
    const closed_inside = if (o.open) |open| !open.* else false;
    if (want_open and closed_inside) {
        // User clicked an in-modal Close button: release trap immediately & start smooth exit next frame.
        c.layer.interactive = false;
        c.layer.trap = null;
        c.layer.modal = false;
        if (instant) {
            _ = parent.children.pop();
            mem.flag = false;
            mem.tween = null;
            mem.tween2 = null;
        }
        c.requestFrame();
        return .{ .dismissed = true };
    }
    if (p < 0.999) {
        const cx = (r.x + r.w * 0.5) * c.scale;
        const cy = (r.y + r.h * 0.5) * c.scale;
        if (rm) {
            c.scene.applyPoseAndOpacity(first_item, first_clip, 0, 0, 1, 1, cx, cy, p);
        } else if (o.motion == .sheet) {
            const dy = (1 - p) * (if (want_open) @as(f32, 10) else 12) * c.scale;
            const op: f32 = if (want_open) 0.25 + 0.75 * p else p;
            c.scene.applyPoseAndOpacity(first_item, first_clip, 0, dy, 1, 1, cx, cy, op);
        } else {
            const min_sc: f32 = if (want_open) 0.97 else 0.98;
            const sc = min_sc + (1 - min_sc) * p;
            c.scene.applyPoseAndOpacity(first_item, first_clip, 0, 0, sc, sc, cx, cy, p);
        }
    }
    return .{ .dismissed = dismissed };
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
    const anim_id = w.childId(id, std.math.maxInt(usize) - 3);
    const mem = try c.memory(anim_id);
    const rm = c.scheduler.reduce_motion;
    if (mem.tween == null) {
        const start_v: f64 = if (c.instant_transition or c.serial <= 1) 1 else 0;
        mem.tween = @import("core").motion.Tween.init(start_v, 1, if (start_v >= 1) 0 else if (rm) 0.15 else 0.24, if (rm) .easeOut else .softEase);
    }
    const tw = &mem.tween.?;
    if (!c.instant_transition) _ = tw.step(c.dt) else tw.snap();
    const p: f32 = @floatCast(tw.value);
    const parent = c.layer;
    try c.pushOverlay(trap, false);
    defer c.popOverlay();
    if (tw.active) c.animate();
    try c.region(trap, c.viewport, false, .default);
    try c.region(id, r, false, .default);
    try glass.paintOverlayGlass(c, r, 14, .popover);
    try content(c, r);
    if (!open.*) {
        _ = parent.children.pop();
        c.requestFrame();
        return .{ .dismissed = true };
    }
    if (p < 0.999) {
        const upward = r.y + r.h * 0.5 < anchor.y + anchor.h * 0.5;
        c.layer.opacity = p;
        c.layer.offset_y = if (rm) 0 else (1 - p) * (if (upward) @as(f32, 7) else -7);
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
    const anim_id = w.childId(id, std.math.maxInt(usize) - 3);
    const am = try c.memory(anim_id);
    const rm = c.scheduler.reduce_motion;
    if (am.tween == null) {
        const already_open = c.instant_transition or c.serial <= 1;
        am.stamp = if (already_open) c.now - 10 else c.now;
        const start_v: f64 = if (already_open) 1 else 0;
        am.tween = @import("core").motion.Tween.init(start_v, 1, if (already_open) 0 else if (rm) 0.15 else 0.24, if (rm) .easeOut else .softEase);
    }
    const tw = &am.tween.?;
    if (!c.instant_transition) _ = tw.step(c.dt) else tw.snap();
    const p: f32 = @floatCast(tw.value);
    const parent = c.layer;
    try c.pushOverlay(trap, false);
    defer c.popOverlay();
    if (tw.active) c.animate();
    c.layer.initial_focus = w.childId(id, m.index);
    try c.region(trap, c.viewport, false, .default);
    try c.region(w.childId(trap, 0), r, false, .default);
    try glass.paintOverlayGlass(c, r, 12, .dropdown);
    // Sliding menu highlight (MyGo `attachSlidingMenuHighlight`: 130ms/100ms easeOutQuad)
    const active_tile: ?Rect = if (m.index >= m.first and m.index < m.first + rows)
        rect(r.x + 4, r.y + 4 + num(m.index - m.first) * 30, r.w - 8, 30)
    else
        null;
    const hl = try c.slidingHighlight(w.childId(id, std.math.maxInt(usize) - 4), active_tile, c.focus_visible);
    if (hl.alpha > 0.01 and !hl.r.isEmpty()) {
        try c.box(hl.r, 8, theme.withAlpha(c.palette.accent_surface, c.palette.accent_surface[3] * hl.alpha));
    }
    const elapsed_open = c.now - am.stamp;
    const stagger_active = !rm and !c.instant_transition and !c.focus_visible and elapsed_open < 0.38;
    if (stagger_active) c.animate();
    for (m.first..m.first + rows) |i| {
        const vis_idx = i - m.first;
        const tile = rect(r.x + 4, r.y + 4 + num(vis_idx) * 30, r.w - 8, 30);
        const row_id = w.childId(id, i);
        try c.region(row_id, tile, true, .pointer);
        const row_first = c.scene.items.items.len;
        const row_clip = c.scene.clips.items.len;
        var label = rect(tile.x + 7, tile.y, tile.w - 32, tile.h);
        const icons = dropdown_icons orelse DropdownIcons.plain;
        if (icons.mark(i, options[i])) |mark| {
            try mark.paint(c, rect(label.x, tile.y + 7, 16, 16));
            label = label.inset(.{ .left = 21 });
        }
        try c.label(label, options[i], 13, c.palette.text, false);
        if (i == selected) try c.icon(.check, rect(tile.right() - 21, tile.y + 7, 16, 16), c.palette.accent);
        if (stagger_active) {
            const delay = 0.065 + 0.025 * @as(f64, @floatFromInt(@min(vis_idx, 8)));
            const u = std.math.clamp((elapsed_open - delay) / 0.110, 0, 1);
            const row_op: f32 = @floatCast(@import("core").motion.Easing.sample(.easeOutQuad, u));
            if (row_op < 0.999) c.scene.applyPoseAndOpacity(row_first, row_clip, 0, 0, 1, 1, 0, 0, row_op);
        }
        for (c.events.items) |e| if (e.target == row_id and e.clicked) {
            open.* = false;
            result = .{ .index = i, .changed = i != selected };
        };
    }
    if (!open.*) {
        _ = parent.children.pop();
        c.requestFrame();
    } else if (p < 0.999) {
        const upward = r.y + r.h * 0.5 < anchor.y + anchor.h * 0.5;
        c.layer.opacity = p;
        c.layer.offset_y = if (rm) 0 else (1 - p) * (if (upward) @as(f32, 7) else -7);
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
    const tip_id = std.hash.Wyhash.hash(0x544f4f4c544950, s);
    const mem = try c.memory(tip_id);
    if (mem.spring == null) mem.spring = @import("core").motion.Spring.fromDurationBounce(if (c.scheduler.reduce_motion or c.instant_transition) 1 else 0, 0.28, 0.30, 0.015);
    const sp = &mem.spring.?;
    sp.setTarget(1);
    if (c.scheduler.reduce_motion or c.instant_transition) sp.snap() else _ = sp.step(c.dt);
    const p: f32 = std.math.clamp(@as(f32, @floatCast(sp.value)), 0, 1.08);
    try c.pushOverlay(null, false);
    defer c.popOverlay();
    c.layer.topmost = true;
    c.layer.interactive = false;
    if (sp.active) c.animate();
    try w.glassCard(c, r, .{ .radius = 8 });
    try c.label(r.inset(.symmetric(6, 0)), s, 12, c.palette.text, true);
    if (p < 0.999) {
        c.layer.opacity = std.math.clamp(p, 0, 1);
        c.layer.pivot_x = r.x + r.w * 0.5;
        c.layer.pivot_y = r.y + r.h * 0.5;
        const sc = 0.97 + 0.03 * p;
        c.layer.scale_x = sc;
        c.layer.scale_y = sc;
        c.layer.offset_y = (1 - std.math.clamp(p, 0, 1)) * -3;
    }
}
pub const Toast = @import("toast.zig").ToastItem;
pub fn toastOverlay(c: *C, viewport: Rect, toasts: []const Toast) !void {
    return @import("toast.zig").paint(c, viewport, toasts);
}
