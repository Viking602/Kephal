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
    dialog_material: bool = false,
    shadow_y: ?f32 = null,
    shadow_blur: ?f32 = null,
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
        const enter_dur: f64 = if (start_v >= 1) 0 else if (rm) 0.15 else if (o.motion == .sheet) 0.18 else if (c.focus_visible) 0.17 else 0.22;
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
            const dur: f64 = if (rm) 0.15 else if (o.motion == .sheet) 0.18 else if (c.focus_visible) 0.17 else 0.22;
            panel_tw.retargetProportional(1, dur, 0.06, if (rm) .easeOut else .softEase);
            scrim_tw.retargetProportional(1, if (rm) 0.15 else 0.16, 0.05, .easeOut);
        } else {
            const dur: f64 = if (rm) 0.15 else if (o.motion == .sheet) 0.13 else 0.15;
            panel_tw.retargetProportional(0, dur, 0.05, if (rm) .easeOut else if (o.motion == .sheet) .softEase else .easeInOut);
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
    if (o.dialog_material and c.palette.glass_level > 0.005 and sp > 0.001) try c.scene.backdropBlur(c.pixels(viewport), 0, theme.glassBlur(7, c.palette.glass_level) * c.scale * sp);
    if (scrim_a > 0.001 or scrim_col[3] > 0.001) try c.box(viewport, 0, scrim_col);

    // Panel content layer (independent pose + opacity so scrim stays unscaled)
    const first_item = c.scene.items.items.len;
    const first_clip = c.scene.clips.items.len;
    if (want_open) try c.region(o.id, r, false, .default);
    if (o.motion == .sheet and o.shadow_y == null and o.shadow_blur == null) {
        try glass.paintOverlayGlass(c, r, o.radius, .modal);
    } else {
        const pal = c.palette;
        const bounds = c.pixels(r);
        var shadow = bounds;
        shadow[1] += (o.shadow_y orelse (if (o.motion == .sheet) @as(f32, 28) else 16)) * c.scale;
        try c.scene.shadow(shadow, o.radius * c.scale, glass.liquidGlassShadow(pal), (o.shadow_blur orelse (if (o.motion == .sheet) @as(f32, 84) else 40)) * 0.5 * c.scale, bounds, false);
        const base = if (o.motion == .sheet) theme.settingsSheetBase(pal) else pal.panel_opaque;
        if (pal.glass_level <= 0.005) {
            try c.border(r, o.radius, theme.withAlpha(base, 1), glass.liquidGlassBorder(pal), 1 / c.scale);
        } else {
            const short = @min(bounds[2], bounds[3]);
            const material = if (o.motion == .sheet) theme.settingsGlass(pal, short, c.scale) else if (!o.dialog_material) blk: {
                // Model sheets have a denser reading surface than spotlight dialogs.
                var surface = theme.settingsGlass(pal, short, c.scale);
                const level = std.math.clamp(pal.glass_level, 0, 1);
                const opacity: f32 = if (pal.dark) 0.76 else 0.72;
                const veil = if (level <= 0.6) std.math.lerp(@as(f32, 1), opacity, level / 0.6) else opacity - 0.14 * (level - 0.6) / 0.4;
                surface.tint = theme.withAlpha(if (pal.dark) pal.panel_opaque else theme.mix(pal.panel_opaque, theme.hex(0xffffff), 0.32), veil);
                break :blk surface;
            } else theme.regularGlass(pal, short, c.scale, theme.withAlpha(base, theme.glassTint(if (pal.preset == .graphite) (if (pal.dark) @as(f32, 0.44) else 0.40) else if (pal.dark) 0.38 else 0.34, pal.glass_level)), 0.38, @splat(0));
            try c.scene.backdropGlassLens(bounds, o.radius * c.scale, material);
            try c.border(r, o.radius, @splat(0), glass.liquidGlassBorder(pal), 1 / c.scale);
            try glass.paintLiquidGlassBevel(c, r, o.radius, true);
        }
    }
    if (o.content) |paint| try paint(c, r);
    const closed_inside = if (o.open) |open| !open.* else false;
    if (want_open and closed_inside) {
        // User clicked an in-modal Close button: release trap immediately & start smooth exit next frame.
        c.layer.interactive = false;
        c.layer.trap = null;
        c.layer.modal = false;
        if (instant) {
            _ = parent.children.pop();
            const live = c.state.getPtr(anim_id).?;
            live.flag = false;
            live.tween = null;
            live.tween2 = null;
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
            const op: f32 = if (want_open) 1 else p;
            c.scene.applyPoseAndOpacity(first_item, first_clip, 0, dy, 1, 1, cx, cy, op);
        } else {
            const min_sc: f32 = if (want_open) 0.975 else 0.985;
            const sc = min_sc + (1 - min_sc) * p;
            c.scene.applyPoseAndOpacity(first_item, first_clip, 0, (1 - p) * (if (want_open) @as(f32, -10) else -6) * c.scale, sc, sc, cx, cy, p);
        }
    }
    return .{ .dismissed = dismissed };
}
pub fn placePopover(view: Rect, anchor: Rect, width: f32, height: f32) Rect {
    return placePanel(view, anchor, width, height, false);
}

fn placePanel(view: Rect, anchor: Rect, width: f32, height: f32, align_end: bool) Rect {
    const margin = @min(if (align_end) @as(f32, 6) else 4, @min(view.w, view.h) / 2);
    const placed = @import("kit_popover").placePopover(
        .{ .x = anchor.x, .y = anchor.y, .w = anchor.w, .h = anchor.h },
        .{ @min(width, view.w - 2 * margin), @min(height, view.h - 2 * margin) },
        .{ .x = view.x, .y = view.y, .w = view.w, .h = view.h },
        if (align_end) .bottom_end else .bottom_start,
        margin,
    ).rect;
    return rect(placed.x, placed.y, placed.w, placed.h);
}
pub const CornerTransition = struct {
    progress: f32,
    opened_at: f64,

    fn key(id: u64) u64 {
        return w.childId(id, std.math.maxInt(usize) - 3);
    }

    pub fn mounted(c: *C, id: u64) bool {
        const mem = c.state.getPtr(key(id)) orelse return false;
        return mem.flag;
    }

    pub fn sample(c: *C, id: u64, open: bool) !?CornerTransition {
        if (!open and !mounted(c, id)) return null;
        const mem = try c.memory(key(id));
        const instant = c.instant_transition or c.serial <= 1;
        const target: f64 = if (open) 1 else 0;
        if (mem.tween == null) mem.tween = .init(0, 0, 0, .linear);
        const tw = &mem.tween.?;
        if (tw.to != target) {
            if (open) mem.stamp = if (instant) -std.math.inf(f64) else c.now;
            mem.flag = true;
            const rm = c.scheduler.reduce_motion;
            tw.retargetProportional(target, if (rm) 0.15 else if (open) 0.20 else 0.13, 0.05, if (rm) .easeOut else if (open) .softEase else .exitEase);
        } else {
            _ = tw.step(c.dt);
        }
        if (instant) tw.snap();
        if (!open and tw.value <= 0.002) {
            mem.flag = false;
            mem.tween = null;
            return null;
        }
        if (tw.active) c.animate();
        return .{ .progress = @floatCast(tw.value), .opened_at = mem.stamp };
    }

    pub fn apply(t: CornerTransition, c: *C, r: Rect, anchor: Rect, first_item: usize, first_clip: usize) void {
        const p = t.progress;
        if (p >= 1) return;
        const upward = r.y + r.h / 2 < anchor.y + anchor.h / 2;
        const right = anchor.x + anchor.w / 2 > r.x + r.w / 2;
        const sc: f32 = if (c.scheduler.reduce_motion) 1 else 0.95 + 0.05 * p;
        const dy = if (c.scheduler.reduce_motion) 0 else (1 - p) * (if (upward) @as(f32, 6) else -6) * c.scale;
        c.scene.applyPoseAndOpacity(first_item, first_clip, 0, dy, sc, sc, (if (right) r.right() else r.x) * c.scale, (if (upward) r.bottom() else r.y) * c.scale, p);
    }
};

pub const popoverMounted = CornerTransition.mounted;

/// Accepts a geometry.Size or dimensions with optional align_end and radius.
pub fn popover(c: *C, id: u64, anchor: Rect, size: anytype, open: *bool, content: w.View) !DismissResult {
    const was_open = open.*;
    const trap = blocker(id);
    if (open.* and (escape(c, trap) or outside(c, trap))) open.* = false;
    const t = try CornerTransition.sample(c, id, open.*) orelse return .{ .dismissed = was_open };
    const r = placePanel(c.viewport, anchor, size.w, size.h, @hasField(@TypeOf(size), "align_end") and size.align_end);
    const events = c.events;
    if (!open.*) c.events = .empty;
    defer c.events = events;
    if (c.layout.focus_trap == trap) for (c.events.items) |e| {
        if (e.input == .key and (e.input.key.code == .down or e.input.key.code == .up))
            _ = c.layout.focusNext(e.input.key.code == .up);
    };
    try c.pushOverlay(if (open.*) trap else null, false);
    defer c.popOverlay();
    c.layer.interactive = open.*;
    if (open.*) {
        try c.region(trap, c.viewport, false, .default);
        try c.region(id, r, false, .default);
    }
    const first_item = c.scene.items.items.len;
    const first_clip = c.scene.clips.items.len;
    const radius: f32 = if (@hasField(@TypeOf(size), "radius")) size.radius else 14;
    const overlay_kind: glass.OverlayKind = if (@hasField(@TypeOf(size), "kind")) size.kind else .popover;
    try glass.paintOverlayGlass(c, r, radius, overlay_kind);
    if (@hasField(@TypeOf(size), "shadow_y") and @hasField(@TypeOf(size), "shadow_blur") and !r.isEmpty()) {
        // The material paints its outer shadow first. Replace that draw with
        // the caller's elevation, including the enlarged damage bounds.
        var q = c.pixels(r);
        q[1] += size.shadow_y * c.scale;
        try c.scene.shadow(q, radius * c.scale, glass.liquidGlassShadow(c.palette), size.shadow_blur * c.scale / 2, c.pixels(r), false);
        const elevated = c.scene.items.pop().?;
        c.scene.items.items[first_item] = elevated;
    }
    try content(c, r);
    if (!open.*) {
        c.layer.children.clearRetainingCapacity();
        if (c.layer.interactive) {
            c.layer.interactive = false;
            c.layer.trap = null;
            c.requestFrame();
            if (try CornerTransition.sample(c, id, false) == null) {
                _ = c.layer.parent.?.children.pop();
                return .{ .dismissed = true };
            }
        }
    }
    t.apply(c, r, anchor, first_item, first_clip);
    return .{ .dismissed = was_open and !open.* };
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
    if (options.len == 0) {
        open.* = false;
        return result;
    }
    if (open.* and (escape(c, trap) or outside(c, trap))) open.* = false;
    if (!open.* and !CornerTransition.mounted(c, id)) return result;
    const m = try c.memory(trap);
    const rows = @min(options.len, @as(usize, @intFromFloat(@max(1, @floor((c.viewport.h - 8) / 30)))));
    const r = placePopover(c.viewport, anchor, @max(144, anchor.w), 8 + num(rows) * 30);
    if (open.* and c.layout.focus_trap != trap) {
        m.index = @min(selected, options.len - 1);
        m.first = m.index -| (rows - 1);
    }
    m.index = @min(m.index, options.len - 1);
    m.first = @min(m.first, options.len - rows);
    for (c.events.items) |e| {
        if (!open.* or c.layout.focus_trap != trap) break;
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
                    result = .{ .index = m.index, .changed = m.index != selected };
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
        if (e.clicked) for (m.first..m.first + rows) |i| {
            if (e.target == w.childId(id, i)) {
                open.* = false;
                result = .{ .index = i, .changed = i != selected };
                break;
            }
        };
    }
    const first = m.first;
    const index = m.index;
    const t = try CornerTransition.sample(c, id, open.*) orelse return result;
    const rm = c.scheduler.reduce_motion;
    try c.pushOverlay(if (open.*) trap else null, false);
    defer c.popOverlay();
    c.layer.interactive = open.*;
    if (open.*) {
        c.layer.initial_focus = w.childId(id, index);
        try c.region(trap, c.viewport, false, .default);
        try c.region(w.childId(trap, 0), r, false, .default);
    }
    const first_item = c.scene.items.items.len;
    const first_clip = c.scene.clips.items.len;
    try glass.paintOverlayGlass(c, r, 14, .dropdown);
    // Sliding menu highlight (MyGo `paintLiquidMenuHighlight`: translucent glass fill + subtle accent rim)
    const active_tile: ?Rect = if ((c.focus_visible or r.inset(.all(4)).contains(c.pointer)) and index >= first and index < first + rows)
        rect(4, 4 + num(index) * 30, r.w - 8, 30)
    else
        null;
    const hl = try c.slidingHighlight(w.childId(id, std.math.maxInt(usize) - 4), active_tile, c.focus_visible);
    if (hl.alpha > 0.01 and !hl.r.isEmpty()) {
        const list_clip = r.inset(.all(4));
        const hl_r = rect(r.x + hl.r.x, r.y + hl.r.y - num(first) * 30, hl.r.w, hl.r.h);
        if (!hl_r.intersect(list_clip).isEmpty()) {
            try c.scene.pushClip(c.pixels(list_clip), 9 * c.scale);
            const hl_fill = theme.withAlpha(c.palette.accent_surface, c.palette.accent_surface[3] * hl.alpha);
            const hl_rim = theme.withAlpha(c.palette.accent, (if (c.palette.dark) @as(f32, 0.26) else 0.22) * hl.alpha);
            try c.border(hl_r, 9, hl_fill, hl_rim, 1 / c.scale);
            try c.scene.popClip();
        }
    }
    const elapsed_open = c.now - t.opened_at;
    const stagger_end = 0.175 + 0.025 * @as(f64, @floatFromInt(@min(rows -| 1, 7)));
    const stagger_active = open.* and !rm and !c.instant_transition and !c.focus_visible and elapsed_open < stagger_end;
    if (stagger_active) c.animate();
    for (first..first + rows) |i| {
        const vis_idx = i - first;
        const tile = rect(r.x + 4, r.y + 4 + num(vis_idx) * 30, r.w - 8, 30);
        const row_id = w.childId(id, i);
        if (open.*) try c.region(row_id, tile, true, .pointer);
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
            const delay = 0.065 + 0.025 * @as(f64, @floatFromInt(@min(vis_idx, 7)));
            const u = std.math.clamp((elapsed_open - delay) / 0.110, 0, 1);
            const row_op: f32 = @floatCast(@import("core").motion.Easing.sample(.easeOutQuad, u));
            if (row_op < 0.999) c.scene.applyPoseAndOpacity(row_first, row_clip, 0, 0, 1, 1, 0, 0, row_op);
        }
    }
    t.apply(c, r, anchor, first_item, first_clip);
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

test "corner overlays release input on close and replay their entrance after settling" {
    const Fixture = struct {
        open: bool = false,
        menu: bool,

        fn paint(c: *C, _: Rect) !void {
            const f: *@This() = @ptrCast(@alignCast(c.user_data.?));
            const anchor = rect(20, 20, 90, 24);
            if (f.menu) {
                _ = try contextMenu(c, 42, anchor, &.{ "First", "Second" }, 0, &f.open);
            } else {
                _ = try popover(c, 42, anchor, .{ .w = 144, .h = 68 }, &f.open, body);
            }
        }
        fn body(c: *C, r: Rect) !void {
            try c.box(r.inset(.all(8)), 4, c.palette.accent);
        }
    };
    const expect = std.testing.expect;
    for ([_]bool{ true, false }) |is_menu| {
        const t = try @import("tester.zig").Tester.init(std.testing.allocator, 300, 220, false);
        defer t.deinit();
        var f = Fixture{ .menu = is_menu };
        t.setView(Fixture.paint, &f);
        try t.frame();
        for ([_]bool{ false, true }) |reduce_motion| {
            t.ctx.scheduler.reduce_motion = reduce_motion;
            f.open = true;
            try t.advance(1000);
            try t.advance(75);
            const entering = t.ctx.root.children.items[0].scene.items.items[0].i;
            try expect(entering.params[3] > 0 and entering.params[3] < 1);
            try expect((entering.transform0[0] < 1) != reduce_motion);
            try expect(t.ctx.layout.focus_trap != null);
            try t.advance(400);
            if (is_menu) {
                try t.moveMouse(40, 60);
                try t.frame();
                try t.advance(200);
                try t.moveMouse(280, 200);
                try t.advance(40);
                const highlight = w.childId(42, std.math.maxInt(usize) - 4);
                const alpha_now = t.ctx.state.get(highlight).?.rect_anim.?.alpha.value;
                try expect(alpha_now > 0 and alpha_now < 1);
                try t.advance(180);
                try expect(t.ctx.state.get(highlight).?.rect_anim.?.alpha.value == 0);
            }
            f.open = false;
            try t.frame();
            try t.advance(65);
            const closing = t.ctx.root.children.items[0];
            try expect(!closing.interactive and closing.trap == null and t.ctx.layout.focus_trap == null);
            const opacity = closing.scene.items.items[0].i.params[3];
            try expect(opacity > 0 and opacity < 1);
            try t.advance(160);
            try expect(t.ctx.root.children.items.len == 0 and !t.frameRequested());
        }
    }
}
