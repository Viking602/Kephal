//! Right-edge vertical scroll navigator for the chat timeline.
//! Maps user prompts, steering messages, approvals, errors, interruptions, and tool
//! milestones with fisheye hover zoom, drag-to-scrub, preview tooltip popover, and
//! arrival flash highlight.
const std = @import("std");
const b = @import("mod.zig");
const rect = b.rect;
const w = b.w;
const A = std.mem.Allocator;

pub const MarkerKind = enum {
    user,
    steer,
    approval,
    error_item,
    interrupted,
    milestone,

    pub fn label(self: MarkerKind, s: *const b.WorkbenchState) []const u8 {
        return switch (self) {
            .user => s.tr("User message", "用户消息"),
            .steer => s.tr("Steering", "中途插话"),
            .approval => s.tr("Waiting for input", "等待批准或输入"),
            .error_item => s.tr("Error", "错误"),
            .interrupted => s.tr("Interrupted", "已中断"),
            .milestone => s.tr("Tool milestone", "工具里程碑"),
        };
    }

    pub fn color(self: MarkerKind, pal: b.ui.theme.Palette, active: bool) w.Color {
        return switch (self) {
            .error_item => if (active) pal.danger else b.ui.theme.withAlpha(pal.danger, 0.78),
            .interrupted => if (active) pal.warning else b.ui.theme.withAlpha(pal.warning, 0.80),
            .approval => if (active) pal.wait_accent else b.ui.theme.withAlpha(pal.wait_accent, 0.84),
            .steer => if (active) pal.accent else b.ui.theme.withAlpha(pal.accent, 0.65),
            .milestone => if (active) pal.info else b.ui.theme.withAlpha(pal.info, 0.56),
            .user => if (active) pal.text else b.ui.theme.withAlpha(pal.text_muted, if (pal.dark) 0.44 else 0.38),
        };
    }

    pub fn isPriority(self: MarkerKind) bool {
        return self == .error_item or self == .interrupted or self == .approval;
    }
};

pub const Marker = struct {
    list_index: usize,
    segment_key: u64,
    kind: MarkerKind,
    title: []const u8,
    preview: []const u8 = "",
    pending: bool = false,
};

pub const NavState = struct {
    hovered: ?usize = null,
    dragging: bool = false,
    flash_key: ?u64 = null,
    flash_until: f64 = 0,
    markers: std.ArrayList(Marker) = .empty,

    pub fn deinit(self: *NavState, a: A) void {
        self.markers.deinit(a);
        self.* = .{};
    }

    pub fn triggerFlash(self: *NavState, key: u64, now: f64) void {
        self.flash_key = key;
        self.flash_until = now + 1.2;
    }

    pub fn flashStrength(self: *const NavState, key: u64, now: f64) f32 {
        if (self.flash_key != key or now >= self.flash_until) return 0;
        const remain = self.flash_until - now;
        return std.math.clamp(@as(f32, @floatCast(remain / 1.2)), 0, 1);
    }
};

pub fn fisheyeWidth(distance_px: f32, hovered: bool) f32 {
    if (!hovered) return 6;
    const sigma: f32 = 24;
    const norm = distance_px / sigma;
    const boost = @exp(-0.5 * norm * norm);
    return 6 + 10 * boost;
}

pub fn tickY(rail: b.R, index: usize, total: usize) f32 {
    const pad: f32 = 10;
    const span = @max(1, rail.h - 2 * pad);
    if (total <= 1) return rail.y + pad + span * 0.5;
    return rail.y + pad + span * (b.num(index) / b.num(total - 1));
}

pub fn nearestMarkerIndex(rail: b.R, y: f32, total: usize) usize {
    if (total <= 1) return 0;
    const pad: f32 = 10;
    const span = @max(1, rail.h - 2 * pad);
    const frac = std.math.clamp((y - (rail.y + pad)) / span, 0, 1);
    return @min(total - 1, @as(usize, @intFromFloat(@round(frac * b.num(total - 1)))));
}

fn splitHeadline(raw: []const u8, fallback_title: []const u8) struct { title: []const u8, preview: []const u8 } {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return .{ .title = fallback_title, .preview = "" };
    if (std.mem.indexOfScalar(u8, trimmed, '\n')) |nl| {
        const first = std.mem.trim(u8, trimmed[0..nl], " \t\r");
        const rest = std.mem.trim(u8, trimmed[nl + 1 ..], " \t\r\n");
        return .{ .title = b.fallback(first, fallback_title), .preview = rest };
    }
    return .{ .title = trimmed, .preview = "" };
}

/// Scans timeline segments and pending approvals to extract chronological navigation markers.
pub fn extractMarkers(f: *b.Frame) !void {
    const s = &f.s.timeline;
    const nav = &s.navigator;
    nav.markers.clearRetainingCapacity();
    const a = f.s.allocator;
    const entries = f.store.timeline;
    const history_offset: usize = @intFromBool(s.history_slot);

    for (s.segments.items, 0..) |seg, si| {
        const list_idx = si + history_offset;
        if (seg.kind == .turn) {
            if (seg.calls >= 3) {
                const title = try std.fmt.allocPrint(f.c.temp(), "{d} {s}", .{ seg.calls, f.s.tr("tool calls", "次工具调用") });
                try nav.markers.append(a, .{
                    .list_index = list_idx,
                    .segment_key = seg.key,
                    .kind = .milestone,
                    .title = title,
                });
            }
            continue;
        }
        if (seg.start >= entries.len) continue;
        const e = entries[seg.start];
        if (b.same(e.Kind, "input") or b.same(e.Kind, "user")) {
            const sp = splitHeadline(e.Text, f.s.tr("User message", "用户消息"));
            try nav.markers.append(a, .{
                .list_index = list_idx,
                .segment_key = seg.key,
                .kind = .user,
                .title = sp.title,
                .preview = sp.preview,
            });
        } else if (b.same(e.Kind, "steer")) {
            const sp = splitHeadline(e.Text, f.s.tr("Steering message", "中途插话"));
            try nav.markers.append(a, .{
                .list_index = list_idx,
                .segment_key = seg.key,
                .kind = .steer,
                .title = sp.title,
                .preview = sp.preview,
            });
        } else if (b.same(e.Kind, "result") and (b.contains(e.Status, "fail") or b.contains(e.Status, "err"))) {
            const sp = splitHeadline(e.Text, f.s.tr("Turn failed", "本轮失败"));
            try nav.markers.append(a, .{
                .list_index = list_idx,
                .segment_key = seg.key,
                .kind = .error_item,
                .title = sp.title,
                .preview = sp.preview,
            });
        } else if (b.same(e.Kind, "result") and (b.contains(e.Status, "interrupt") or b.contains(e.Status, "cancel"))) {
            const sp = splitHeadline(e.Text, f.s.tr("Turn interrupted", "本轮已中断"));
            try nav.markers.append(a, .{
                .list_index = list_idx,
                .segment_key = seg.key,
                .kind = .interrupted,
                .title = sp.title,
                .preview = sp.preview,
            });
        } else if (b.same(e.Kind, "diagnostic") and std.ascii.eqlIgnoreCase(std.mem.trim(u8, e.Title, " "), "error")) {
            const sp = splitHeadline(e.Text, f.s.tr("Runtime error", "运行时错误"));
            try nav.markers.append(a, .{
                .list_index = list_idx,
                .segment_key = seg.key,
                .kind = .error_item,
                .title = sp.title,
                .preview = sp.preview,
            });
        } else if (seg.kind == .tools and seg.calls >= 2) {
            const title = try std.fmt.allocPrint(f.c.temp(), "{d} {s}", .{ seg.calls, f.s.tr("tool steps", "个工具步骤") });
            try nav.markers.append(a, .{
                .list_index = list_idx,
                .segment_key = seg.key,
                .kind = .milestone,
                .title = title,
            });
        }
    }

    const base_approval = s.segments.items.len + history_offset;
    for (s.approvals.items, 0..) |ai, idx| {
        const appr = f.snap.Approvals.?[ai];
        const sp = splitHeadline(b.fallback(appr.Summary, appr.Method), f.s.tr("Waiting for approval", "等待批准"));
        try nav.markers.append(a, .{
            .list_index = base_approval + idx,
            .segment_key = b.keyId(b.id("ask"), appr.ID),
            .kind = .approval,
            .title = sp.title,
            .preview = sp.preview,
            .pending = true,
        });
    }
}

pub fn jumpTo(f: *b.Frame, marker: Marker) void {
    const s = &f.s.timeline;
    s.list.following_bottom = false;
    const target_offset = s.list.rowOffset(marker.list_index);
    s.list.scrollTo(@max(0, target_offset - 24));
    s.navigator.triggerFlash(marker.segment_key, f.c.workbench_time);
    f.c.requestFrame();
}

pub fn paintArrivalHighlight(f: *b.Frame, key: u64, row_rect: b.R) !void {
    const strength = f.s.timeline.navigator.flashStrength(key, f.c.workbench_time);
    if (strength <= 0.01 or row_rect.w <= 4 or row_rect.h <= 4) return;
    const c = f.c;
    if (!c.scheduler.reduce_motion and !c.paused()) c.animate();
    const hl = c.palette.accent;
    try c.border(row_rect, 10, b.ui.theme.withAlpha(c.palette.accent_surface, 0.55 * strength), b.ui.theme.withAlpha(hl, 0.65 * strength), 1.25);
    if (row_rect.h >= 12) {
        try c.box(rect(row_rect.x + 2, row_rect.y + 4, 3, row_rect.h - 8), 1.5, b.ui.theme.withAlpha(hl, 0.90 * strength));
    }
}

pub fn paint(f: *b.Frame, timeline_rect: b.R) !void {
    const c = f.c;
    const s = &f.s.timeline;
    const nav = &s.navigator;
    if (nav.markers.items.len < 2 or timeline_rect.w < 360 or timeline_rect.h < 90) {
        nav.hovered = null;
        nav.dragging = false;
        return;
    }

    const rail_h = @min(timeline_rect.h - 32, @max(72, b.num(nav.markers.items.len) * 14 + 20));
    const rail = rect(timeline_rect.right() - 26, timeline_rect.y + (timeline_rect.h - rail_h) / 2, 22, rail_h);
    const rail_id = b.id("chat.nav.rail");
    try c.region(rail_id, rail, true, .pointer);

    const rail_hovered = rail.contains(c.pointer) and c.layout.focus_trap == null;
    for (c.events.items) |ev| {
        if (ev.target != rail_id) continue;
        switch (ev.input) {
            .down => |pt| {
                nav.dragging = true;
                const idx = nearestMarkerIndex(rail, pt.y, nav.markers.items.len);
                nav.hovered = idx;
                jumpTo(f, nav.markers.items[idx]);
            },
            .move => |pt| {
                const idx = nearestMarkerIndex(rail, pt.y, nav.markers.items.len);
                nav.hovered = idx;
                if (nav.dragging or ev.dragging) jumpTo(f, nav.markers.items[idx]);
            },
            .up, .blur => nav.dragging = false,
            else => {},
        }
    }
    if (!rail_hovered and !nav.dragging) {
        nav.hovered = null;
    } else if (rail_hovered) {
        nav.hovered = nearestMarkerIndex(rail, c.pointer.y, nav.markers.items.len);
    }

    const active_idx = blk: {
        const range = s.list.visibleRange(s.list.viewport_h, 0);
        const mid = (range.first + range.last) / 2;
        var best: usize = 0;
        var best_dist: usize = std.math.maxInt(usize);
        for (nav.markers.items, 0..) |m, i| {
            const dist = if (m.list_index >= mid) m.list_index - mid else mid - m.list_index;
            if (dist < best_dist) {
                best_dist = dist;
                best = i;
            }
        }
        break :blk best;
    };

    if (rail_hovered or nav.dragging) {
        try c.box(rail, 11, b.ui.theme.withAlpha(c.palette.surface, 0.72));
        try c.border(rail, 11, @splat(0), c.palette.border_subtle, 1);
    }

    const pointer_y = if (nav.hovered) |hi| tickY(rail, hi, nav.markers.items.len) else c.pointer.y;
    for (nav.markers.items, 0..) |m, i| {
        const ty = tickY(rail, i, nav.markers.items.len);
        const dist = @abs(ty - pointer_y);
        const is_active = i == active_idx or (nav.hovered != null and nav.hovered.? == i);
        const tick_w = fisheyeWidth(dist, rail_hovered or nav.dragging) + (if (m.kind.isPriority()) @as(f32, 2) else 0);
        const tick_h: f32 = if (nav.hovered != null and nav.hovered.? == i) 3.5 else if (is_active) 3 else 2;
        const tick = rect(rail.right() - 4 - tick_w, ty - tick_h / 2, tick_w, tick_h);
        try c.box(tick, tick_h / 2, m.kind.color(c.palette, is_active));
    }

    if (nav.hovered) |hi| {
        const m = nav.markers.items[hi];
        const ty = tickY(rail, hi, nav.markers.items.len);
        const pop_w: f32 = 248;
        const pop_h: f32 = if (m.preview.len > 0) 76 else 54;
        const pop_y = std.math.clamp(ty - pop_h / 2, timeline_rect.y + 8, @max(timeline_rect.y + 8, timeline_rect.bottom() - pop_h - 8));
        const pop = rect(@max(timeline_rect.x + 8, rail.x - pop_w - 8), pop_y, pop_w, pop_h);
        try c.pushOverlay(null, false);
        defer c.popOverlay();
        try b.ui.glass.paintOverlayGlass(c, pop, 12, .popover);
        const pos_lbl = try std.fmt.allocPrint(c.temp(), "{d} / {d}", .{ hi + 1, nav.markers.items.len });
        const pos_w = try b.textWidth(c, pos_lbl, 10.5, .medium) + 4;
        const dot_col = m.kind.color(c.palette, true);
        try c.box(rect(pop.x + 11, pop.y + 13, 6, 6), 3, dot_col);
        try c.labelWeight(rect(pop.x + 22, pop.y + 7, pop.w - 34 - pos_w, 18), m.kind.label(f.s), 11, .semibold, if (m.kind.isPriority()) dot_col else c.palette.text_muted, false);
        try c.labelStyled(rect(pop.right() - pos_w - 10, pop.y + 7, pos_w, 18), pos_lbl, .{ .px = 10.5, .align_x = .right, .color = c.palette.text_subtle });
        try c.labelWeight(rect(pop.x + 11, pop.y + 27, pop.w - 22, 20), m.title, 12.5, .semibold, c.palette.text, false);
        if (m.preview.len > 0) {
            try c.label(rect(pop.x + 11, pop.y + 48, pop.w - 22, 20), m.preview, 11.5, c.palette.text_muted, false);
        }
    }
}
