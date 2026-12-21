//! Left-edge vertical scroll navigator for the chat timeline.
//! Maps each user-initiated message (prompt or steering message) to one node
//! with fisheye hover zoom, drag-to-scrub, preview tooltip popover, and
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
    seq: i64 = 0,
    loaded: bool = true,
    kind: MarkerKind,
    title: []const u8,
    preview: []const u8 = "",
    started_at_us: ?i64 = null,
    pending: bool = false,
};

pub const NavState = struct {
    halo_tick: ?f64 = null,
    halo_fraction: f32 = 0,
    hovered: ?usize = null,
    dragging: bool = false,
    scroll: ?struct { from: f64, to: f64, at: f64 } = null,
    flash_key: ?u64 = null,
    flash_until: f64 = 0,
    pending_jump_seq: i64 = 0,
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
    const pad: f32 = 8;
    const span = @max(1, rail.h - 2 * pad);
    if (total <= 1) return rail.y + pad + span * 0.5;
    return rail.y + pad + span * (b.num(index) / b.num(total - 1));
}

pub fn nearestMarkerIndex(rail: b.R, y: f32, total: usize) usize {
    if (total <= 1) return 0;
    const pad: f32 = 8;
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

fn unloadedKey(seq: i64) u64 {
    return b.keyId(b.id("chat.nav.unloaded"), std.mem.asBytes(&seq));
}

fn markerTimestampUs(f: *const b.Frame, entry: b.p.Entry) ?i64 {
    if (b.chat.entrySentTimeUs(f, entry)) |us| return us;
    for (f.store.nav_markers) |nm| {
        if (nm.Seq == entry.Seq) {
            if (b.chat.timestamp(nm.StartedAt)) |us| return us;
            break;
        }
    }
    return null;
}

/// Scans persistent thread markers plus loaded timeline segments to extract one
/// chronological navigation node per user-initiated message, including earlier
/// unloaded pages and initial loading before the full timeline arrives.
pub fn extractMarkers(f: *b.Frame) !void {
    const s = &f.s.timeline;
    const nav = &s.navigator;
    nav.markers.clearRetainingCapacity();
    const a = f.s.allocator;
    const entries = f.store.timeline;
    const history_offset: usize = @intFromBool(s.history_slot);
    const first_loaded_seq: i64 = if (entries.len > 0) entries[0].Seq else std.math.maxInt(i64);

    if (f.store.nav_markers.len > 0 and (entries.len == 0 or f.store.has_older)) {
        for (f.store.nav_markers) |nm| {
            if (entries.len > 0 and nm.Seq >= first_loaded_seq) continue;
            const is_steer = b.same(nm.Kind, "steer");
            const fallback_title = if (is_steer) f.s.tr("Steering message", "中途插话") else f.s.tr("User message", "用户消息");
            try nav.markers.append(a, .{
                .list_index = 0,
                .segment_key = unloadedKey(nm.Seq),
                .seq = nm.Seq,
                .loaded = false,
                .kind = if (is_steer) .steer else .user,
                .title = b.fallback(nm.Title, fallback_title),
                .preview = nm.Preview,
                .started_at_us = b.chat.timestamp(nm.StartedAt),
            });
        }
    }

    for (s.segments.items, 0..) |seg, si| {
        if (seg.kind != .entry or seg.start >= entries.len) continue;
        const e = entries[seg.start];
        if (e.AskReply != null) continue;
        const list_idx = si + history_offset;
        if (b.same(e.Kind, "input") or b.same(e.Kind, "user")) {
            const sp = splitHeadline(e.Text, f.s.tr("User message", "用户消息"));
            try nav.markers.append(a, .{
                .list_index = list_idx,
                .segment_key = seg.key,
                .seq = e.Seq,
                .loaded = true,
                .kind = .user,
                .title = sp.title,
                .preview = sp.preview,
                .started_at_us = markerTimestampUs(f, e),
            });
        } else if (b.same(e.Kind, "steer")) {
            const sp = splitHeadline(e.Text, f.s.tr("Steering message", "中途插话"));
            try nav.markers.append(a, .{
                .list_index = list_idx,
                .segment_key = seg.key,
                .seq = e.Seq,
                .loaded = true,
                .kind = .steer,
                .title = sp.title,
                .preview = sp.preview,
                .started_at_us = markerTimestampUs(f, e),
            });
        }
    }
}

pub fn activateMarker(f: *b.Frame, marker: Marker) !void {
    const s = &f.s.timeline;
    if (marker.loaded) {
        s.navigator.pending_jump_seq = 0;
        jumpTo(f, marker);
        if (marker.list_index + 1 >= s.list.itemCount()) s.list.following_bottom = true;
        return;
    }
    s.list.following_bottom = false;
    s.navigator.scroll = null;
    s.navigator.pending_jump_seq = marker.seq;
    try f.emit(.{ .load_history_to_seq = marker.seq });
    f.c.requestFrame();
}

pub fn resolvePendingJump(f: *b.Frame) void {
    const s = &f.s.timeline;
    const nav = &s.navigator;
    const target = nav.pending_jump_seq;
    if (target <= 0) return;
    var fallback_marker: ?Marker = null;
    for (nav.markers.items) |m| {
        if (!m.loaded) continue;
        if (m.seq == target) {
            nav.pending_jump_seq = 0;
            jumpTo(f, m);
            return;
        }
        if (fallback_marker == null and m.seq > target) {
            fallback_marker = m;
        }
    }
    if (!f.store.timeline_pending and !f.store.has_older and !f.store.loading_older) {
        nav.pending_jump_seq = 0;
        if (fallback_marker) |m| jumpTo(f, m);
    }
}

pub fn jumpTo(f: *b.Frame, marker: Marker) void {
    const s = &f.s.timeline;
    s.list.following_bottom = false;
    const target_offset = s.list.rowOffset(marker.list_index);
    if (f.c.scheduler.reduce_motion or f.c.instant_transition) {
        s.list.scrollTo(target_offset);
        s.navigator.scroll = null;
    } else s.navigator.scroll = .{ .from = s.list.scroll_y, .to = target_offset, .at = f.c.workbench_time };
    s.navigator.triggerFlash(marker.segment_key, f.c.workbench_time);
    f.c.requestFrame();
}

pub fn advance(f: *b.Frame) void {
    const s = &f.s.timeline;
    if (s.navigator.scroll == null and s.navigator.pending_jump_seq == 0) return;
    for (f.c.events.items) |ev| if (ev.input == .scroll or (ev.input == .down and ev.target != b.id("chat.nav.rail"))) {
        s.navigator.scroll = null;
        s.navigator.pending_jump_seq = 0;
        return;
    };
    const scroll = s.navigator.scroll orelse return;
    const u: f64 = if (f.c.instant_transition or f.c.scheduler.reduce_motion) 1 else std.math.clamp((f.c.workbench_time - scroll.at) / 0.22, 0, 1);
    s.list.scrollTo(std.math.lerp(scroll.from, scroll.to, b.core.motion.Easing.sample(.easeOutCubic, u)));
    if (u >= 1) s.navigator.scroll = null else if (!f.c.paused()) f.c.animate();
}

fn railRect(r: b.R, top: f32, n: usize, max_scroll: f64) ?b.R {
    const available = r.h - top - 24;
    if (n == 0 or r.w < 260 or available < 96 or (n < 2 and max_scroll <= 60)) return null;
    const budget = @min(available, @max(120, available * 0.68));
    const h = if (n < 2) @min(budget, std.math.clamp(available * 0.36, 72, 148)) else @min(budget, b.num(n - 1) * 8.5 + 16);
    const narrow = r.w < 840;
    return rect(r.x + @as(f32, if (narrow) 4 else 10), r.y + top + 10 + (available - h) / 2, if (narrow) 18 else 24, h);
}

fn sampledMarkers(a: A, markers: []const Marker, slots: usize, active: usize) ![]const Marker {
    if (markers.len <= slots) return markers;
    const picked = try a.alloc(bool, markers.len);
    @memset(picked, false);
    picked[0] = true;
    picked[markers.len - 1] = true;
    const clamped_active = @min(active, markers.len - 1);
    picked[clamped_active] = true;
    var count: usize = if (clamped_active == 0 or clamped_active == markers.len - 1) 2 else 3;
    for (markers, 0..) |m, i| {
        if (count >= slots) break;
        if (!picked[i] and m.kind.isPriority()) {
            picked[i] = true;
            count += 1;
        }
    }
    for (1..slots + 1) |k| {
        if (count >= slots) break;
        const i: usize = @intFromFloat(@round(b.num(k) * b.num(markers.len - 1) / b.num(slots + 1)));
        if (!picked[i]) {
            picked[i] = true;
            count += 1;
        }
    }
    for (picked) |*keep| {
        if (count >= slots) break;
        if (!keep.*) {
            keep.* = true;
            count += 1;
        }
    }
    var result: std.ArrayList(Marker) = .empty;
    for (markers, picked) |m, keep| if (keep) {
        try result.append(a, m);
    };
    return result.items;
}

/// Reports whether a timeline row paints its arrival highlight on its own message bubble.
/// User prompts and steering messages do. Folded receipts, errors, interruptions and other
/// full-width rows use the row-wide highlight of paintArrivalHighlight.
pub fn isSelfHighlightedRow(kind: anytype, e: b.p.Entry) bool {
    return kind == .entry and e.AskReply == null and (b.same(e.Kind, "input") or b.same(e.Kind, "user") or b.same(e.Kind, "steer"));
}

/// Paints the arrival highlight strictly inside a message bubble contour: a translucent accent
/// fill, an inner glow, and a 2 px accent ring inset by 1 px. The corner radii follow the bubble,
/// including its smaller bottom-right tail corner, so no edge escapes the bubble and the
/// layout does not move.
pub fn paintBubbleHighlight(f: *b.Frame, key: u64, bubble: b.R, radius: f32, tail: f32) !void {
    const strength = f.s.timeline.navigator.flashStrength(key, f.c.workbench_time);
    if (strength <= 0.01 or bubble.w <= 2 or bubble.h <= 2) return;
    const c = f.c;
    if (!c.scheduler.reduce_motion and !c.paused()) c.animateAmbient();
    const p = c.palette;
    const hl = if (p.preset == .graphite) p.text else p.accent;
    const fill_alpha: f32 = if (p.dark) 0.16 else 0.11;
    const glow_alpha: f32 = if (p.dark) 0.34 else 0.24;
    const ring_alpha: f32 = if (p.dark) 0.94 else 0.90;
    const q = c.pixels(bubble);
    const rad = @min(radius, bubble.w / 2, bubble.h / 2) * c.scale;
    const tail_px = @min(tail, bubble.w / 2, bubble.h / 2) * c.scale;
    const first = c.scene.items.items.len;
    try c.scene.box(q, rad, b.ui.theme.withAlpha(hl, fill_alpha * strength));
    try c.scene.shadow(q, rad, b.ui.theme.withAlpha(hl, glow_alpha * strength), 12 * c.scale, q, true);
    for (c.scene.items.items[first..]) |*item| item.i.radii[2] = tail_px;
    const ring = rect(bubble.x + 1, bubble.y + 1, @max(0, bubble.w - 2), @max(0, bubble.h - 2));
    const ring_first = c.scene.items.items.len;
    try c.scene.border(c.pixels(ring), @max(0, rad - c.scale), @splat(0), b.ui.theme.withAlpha(hl, ring_alpha * strength), @splat(2 * c.scale), false);
    for (c.scene.items.items[ring_first..]) |*item| {
        item.i.radii[2] = @max(0, tail_px - c.scale);
        item.i.inner[2] = @max(0, tail_px - 3 * c.scale);
    }
}

pub fn paintArrivalHighlight(f: *b.Frame, key: u64, row_rect: b.R) !void {
    const strength = f.s.timeline.navigator.flashStrength(key, f.c.workbench_time);
    if (strength <= 0.01 or row_rect.w <= 4 or row_rect.h <= 4) return;
    f.s.timeline.live_row_painted = true;
    const c = f.c;
    if (!c.scheduler.reduce_motion and !c.paused()) c.animateAmbient();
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
    const rail = railRect(timeline_rect, s.top_pad, nav.markers.items.len, s.list.maxScroll()) orelse {
        nav.hovered = null;
        nav.dragging = false;
        return;
    };
    const range = s.list.visibleRange(s.list.viewport_h, 0);
    const mid = (range.first + range.last) / 2;
    var active: usize = 0;
    var found_visible = false;
    var found_before = false;
    var first_loaded: ?usize = null;
    for (nav.markers.items, 0..) |m, i| {
        if (!m.loaded) continue;
        if (first_loaded == null) first_loaded = i;
        if (m.list_index >= range.first and m.list_index < range.last) {
            active = i;
            found_visible = true;
        } else if (!found_visible and m.list_index <= mid) {
            active = i;
            found_before = true;
        }
    }
    if (first_loaded) |fl| {
        if (!found_visible and !found_before) {
            active = if (fl > 0) fl - 1 else fl;
        }
    } else if (nav.markers.items.len > 0) {
        active = nav.markers.items.len - 1;
    }
    const max_slots: usize = @max(3, 1 + @as(usize, @intFromFloat(@max(@as(f32, 0), (rail.h - 16) / 8.5))));
    const markers = try sampledMarkers(c.temp(), nav.markers.items, max_slots, active);
    const has_unloaded = markers.len > 0 and !markers[0].loaded;
    var loaded_first_slot: usize = markers.len;
    for (markers, 0..) |m, i| {
        if (m.loaded) {
            loaded_first_slot = i;
            break;
        }
    }
    const rail_id = b.id("chat.nav.rail");
    try c.region(rail_id, rail, true, .pointer);

    const rail_hovered = rail.contains(c.pointer) and c.layout.focus_trap == null;
    for (c.events.items) |ev| {
        if (ev.input == .key and ev.input.key.mods.primary() and ev.input.key.mods.alt and markers.len > 0) {
            if (ev.input.key.code == .up or ev.input.key.code == .down) {
                const target_i: usize = if (ev.input.key.code == .up) (active -| 1) else @min(nav.markers.items.len - 1, active + 1);
                try activateMarker(f, nav.markers.items[target_i]);
                continue;
            }
        }
        if (ev.target != rail_id) continue;
        if (ev.input == .key and markers.len > 0) {
            switch (ev.input.key.code) {
                .up => try activateMarker(f, nav.markers.items[active -| 1]),
                .down => try activateMarker(f, nav.markers.items[@min(nav.markers.items.len - 1, active + 1)]),
                .home => try activateMarker(f, nav.markers.items[0]),
                .end => {
                    const last = nav.markers.items[nav.markers.items.len - 1];
                    try activateMarker(f, last);
                    if (last.loaded) s.list.following_bottom = true;
                },
                else => {},
            }
            continue;
        }
        if (ev.input == .up or ev.input == .blur) {
            if (ev.input == .up and nav.dragging and markers.len > 0) {
                const chosen = markers[nearestMarkerIndex(rail, c.pointer.y, markers.len)];
                if (!chosen.loaded and nav.pending_jump_seq != chosen.seq) {
                    try activateMarker(f, chosen);
                }
            }
            nav.dragging = false;
        }
        if (ev.input != .down and ev.input != .move) continue;
        if (ev.input == .down) nav.dragging = true;
        const y = if (ev.input == .down) ev.input.down.y else ev.input.move.y;
        if (!nav.dragging and !ev.dragging) continue;
        const frac = std.math.clamp((y - rail.y - 8) / @max(1, rail.h - 16), 0, 1);
        if (ev.input == .move and nav.dragging) {
            if (s.list.maxScroll() > 0) {
                const scrub_frac: f64 = if (!has_unloaded or loaded_first_slot == 0 or markers.len <= 1)
                    frac
                else if (loaded_first_slot >= markers.len)
                    0
                else blk: {
                    const start_f = @as(f64, @floatFromInt(loaded_first_slot)) / @as(f64, @floatFromInt(markers.len - 1));
                    break :blk std.math.clamp((@as(f64, frac) - start_f) / @max(0.001, 1.0 - start_f), 0.0, 1.0);
                };
                // Direct scrub during drag instead of restarting 220ms tween per pixel.
                s.list.scrollTo(scrub_frac * s.list.maxScroll());
                s.list.following_bottom = scrub_frac >= 0.995;
                c.requestFrame();
            }
        } else {
            const chosen = markers[nearestMarkerIndex(rail, y, markers.len)];
            try activateMarker(f, chosen);
        }
    }
    nav.hovered = if ((rail_hovered or nav.dragging) and markers.len > 0) nearestMarkerIndex(rail, c.pointer.y, markers.len) else null;
    const active_idx = for (markers, 0..) |m, i| {
        if (m.segment_key == nav.markers.items[active].segment_key) break i;
    } else 0;

    const hovered = rail_hovered or nav.dragging;
    const narrow = rail.w == 18;
    const base_w: f32 = if (narrow) 4 else 4.5;
    const active_w: f32 = if (narrow) 11 else 14;
    const peak: f32 = if (hovered) (if (narrow) @as(f32, 15) else 19) else active_w;
    const tick = if (c.scene.scroll_blit) |blit| blit.decoration_tick else null;
    if (hovered or tick == null or tick != nav.halo_tick)
        nav.halo_fraction = @floatCast(s.list.scroll_y / @max(1, s.list.maxScroll()));
    nav.halo_tick = if (hovered) null else tick;
    const fraction = nav.halo_fraction;
    const focus_y = if (hovered) c.pointer.y else if (!has_unloaded and s.list.maxScroll() > 24 and markers.len >= 2) rail.y + 8 + (rail.h - 16) * fraction else tickY(rail, active_idx, markers.len);
    for (markers, 0..) |m, i| {
        const ty = tickY(rail, i, markers.len);
        const focused = if (nav.hovered) |idx| idx == i else i == active_idx;
        const active_tick = i == active_idx;
        const loading_tick = !m.loaded and nav.pending_jump_seq == m.seq;
        const sigma: f32 = if (hovered) 2 else 1.6;
        const d = (ty - focus_y) / (8.5 * sigma);
        var width = base_w + (peak - base_w) * @exp(-0.5 * d * d);
        if (focused) width = peak else if ((active_tick or loading_tick) and !hovered) width = active_w;
        if (m.kind.isPriority()) width = @max(width, base_w + 2);
        const height: f32 = if (focused) 1.9 else if (active_tick or loading_tick) 1.7 else if (m.kind.isPriority()) 1.5 else 1.25;
        const ink = if (loading_tick)
            c.palette.accent
        else if (!m.loaded and !focused and !active_tick)
            if (m.kind == .steer)
                b.ui.theme.withAlpha(c.palette.accent, if (hovered) 0.50 else 0.36)
            else
                b.ui.theme.withAlpha(c.palette.text_muted, if (hovered) (if (c.palette.dark) 0.40 else 0.34) else (if (c.palette.dark) 0.28 else 0.24))
        else if (hovered and !focused and !active_tick and !m.kind.isPriority())
            b.ui.theme.withAlpha(c.palette.text_muted, if (c.palette.dark) 0.52 else 0.46)
        else
            m.kind.color(c.palette, active_tick or focused);
        try c.box(rect(rail.x + 2, ty - height / 2, width, height), height / 2, ink);
    }

    if (nav.hovered) |hi| {
        const m = markers[hi];
        const ty = tickY(rail, hi, markers.len);
        const time_lbl = if (m.started_at_us) |us|
            try b.chat.formatLocalTimestamp(c.temp(), us)
        else
            "";
        const pop_w: f32 = 248;
        const has_preview = m.preview.len > 0;
        const has_time = time_lbl.len > 0;
        const pop_h: f32 = if (has_preview)
            (if (has_time) @as(f32, 91) else 76)
        else
            (if (has_time) @as(f32, 72) else 54);
        const pop_y = std.math.clamp(ty - pop_h / 2, timeline_rect.y + 8, @max(timeline_rect.y + 8, timeline_rect.bottom() - pop_h - 8));
        const pop = rect(@min(rail.right() + 8, timeline_rect.right() - pop_w), pop_y, pop_w, pop_h);
        try c.pushOverlay(null, false);
        defer c.popOverlay();
        try b.ui.glass.paintOverlayGlass(c, pop, 12, .popover);
        const chronological = for (nav.markers.items, 0..) |original, i| {
            if (original.segment_key == m.segment_key) break i;
        } else hi;
        const pos_lbl = try std.fmt.allocPrint(c.temp(), "{d} / {d}", .{ chronological + 1, nav.markers.items.len });
        const pos_w = try b.tnumWidth(c, pos_lbl, 10.5, .regular);
        const loading_this = !m.loaded and nav.pending_jump_seq == m.seq;
        const dot_col = if (loading_this) c.palette.accent else m.kind.color(c.palette, true);
        const hdr_lbl = if (m.loaded)
            m.kind.label(f.s)
        else if (loading_this)
            f.s.tr("Loading...", "正在加载...")
        else
            try std.fmt.allocPrint(c.temp(), "{s} · {s}", .{ m.kind.label(f.s), f.s.tr("Click to load", "点击加载") });
        const hdr_col = if (loading_this) c.palette.accent else if (m.kind.isPriority()) dot_col else c.palette.text_muted;
        try c.box(rect(pop.x + 11, pop.y + 13, 6, 6), 3, dot_col);
        try c.labelWeight(rect(pop.x + 22, pop.y + 7, @max(0, pop.w - 39 - pos_w), 18), hdr_lbl, 11, .medium, hdr_col, false);
        try b.composer.drawTnumLabel(c, rect(pop.right() - pos_w - 11, pop.y + 7, pos_w + 1, 18), pos_lbl, 10.5, .regular, false, c.palette.text_subtle);
        try c.labelWeight(rect(pop.x + 11, pop.y + 27, pop.w - 22, 20), m.title, 12.5, .medium, c.palette.text, false);
        if (has_preview) {
            try c.label(rect(pop.x + 11, pop.y + 48, pop.w - 22, if (has_time) 18 else 20), m.preview, 11.5, c.palette.text_muted, false);
        }
        if (has_time) {
            const time_y = pop.y + (if (has_preview) @as(f32, 68) else 49);
            try c.icon(.clock, rect(pop.x + 11, time_y + 2.5, 11, 11), c.palette.icon_muted);
            try b.composer.drawTnumLabel(c, rect(pop.x + 26, time_y, pop.w - 37, 16), time_lbl, 11, .regular, false, c.palette.text_subtle);
        }
    }
}

test "navigator left rail, sparse thresholds and slot pitch" {
    try std.testing.expect(railRect(rect(0, 0, 259, 300), 0, 4, 200) == null);
    try std.testing.expect(railRect(rect(0, 0, 840, 300), 0, 0, 120) == null);
    try std.testing.expect(railRect(rect(0, 0, 840, 300), 0, 0, 500) == null);
    try std.testing.expectEqual(@as(f32, 4), railRect(rect(0, 0, 839, 300), 0, 1, 61).?.x);
    try std.testing.expectEqual(@as(f32, 33), railRect(rect(0, 0, 840, 300), 0, 3, 0).?.h);
}

test "navigator tooltip carries consistent local timestamps for unloaded and loaded markers" {
    const t = std.testing;
    const a = t.allocator;
    const ts_prev2 = b.chat.timestamp("2026-12-17T08:15:00Z").?;
    const ts_prev1 = b.chat.timestamp("2026-12-18T14:32:00Z").?;
    const ts_today = b.chat.timestamp("2026-12-19T14:58:56Z").?;
    const ts_run_fb = b.chat.timestamp("2026-12-19T15:01:02Z").?;
    const now_unix = @divFloor(b.chat.timestamp("2026-12-19T15:16:27Z").?, 1_000_000);

    // Distinct local timestamps (`MM-DD HH:MM:SS`) separate day-before-yesterday, yesterday, and today.
    const lbl_prev2 = try b.chat.formatLocalTimestamp(a, ts_prev2);
    defer a.free(lbl_prev2);
    const lbl_prev1 = try b.chat.formatLocalTimestamp(a, ts_prev1);
    defer a.free(lbl_prev1);
    const lbl_today = try b.chat.formatLocalTimestamp(a, ts_today);
    defer a.free(lbl_today);
    try t.expect(!std.mem.eql(u8, lbl_prev2, lbl_prev1));
    try t.expect(!std.mem.eql(u8, lbl_prev1, lbl_today));
    try t.expectEqual(@as(usize, 14), lbl_prev2.len); // MM-DD HH:MM:SS
    try t.expectEqual(@as(usize, 14), lbl_prev1.len); // MM-DD HH:MM:SS
    try t.expectEqual(@as(usize, 14), lbl_today.len); // MM-DD HH:MM:SS

    const c = try b.C.init(a, null);
    defer c.deinit();
    var store = try b.Store.init(a, "nav-time");
    defer store.deinit();
    var state = try b.WorkbenchState.init(a);
    defer state.deinit();
    state.language = .zh_CN;
    state.now_unix = now_unix;

    const snap = try b.p.parse(b.p.Snapshot, a,
        \\{"CutoffSeq":60,"HasOlder":true,
        \\"Projects":[{"ID":"p1","Name":"Proj"}],
        \\"Threads":[{"ID":"t1","ProjectID":"p1","Runtime":"agy"}],
        \\"Runs":[{"ID":"r4","ThreadID":"t1","State":"completed","CreatedAt":"2026-12-19T15:01:02Z"}],
        \\"NavMarkers":[
        \\  {"ID":"m1","Seq":10,"Kind":"input","Title":"前天的问题","Preview":"历史预览","StartedAt":"2026-12-17T08:15:00Z"},
        \\  {"ID":"m2","Seq":20,"Kind":"steer","Title":"昨天的插话","StartedAt":"2026-12-18T14:32:00Z"},
        \\  {"ID":"m3","Seq":50,"Kind":"input","Title":"今天的消息","StartedAt":"2026-12-19T14:58:56Z"},
        \\  {"ID":"m4","Seq":55,"Kind":"input","Title":"无条目标记回退Run时间","StartedAt":"2026-12-19T15:01:02Z"}
        \\],
        \\"Timeline":[
        \\  {"ID":"m3","Seq":50,"Kind":"input","StartedAt":"2026-12-19T14:58:56Z","Text":"今天的消息\n第二行预览"},
        \\  {"ID":"m4","Seq":55,"RunID":"r4","Kind":"input","Text":"无条目标记回退Run时间"}
        \\]}
    );
    try store.select("p1", "t1");
    try store.applySnapshot(snap, "t1");

    try c.beginFrame(900, 600, 1, 1.0);
    var f = b.Frame{
        .c = c,
        .s = &state,
        .store = &store,
        .snap = store.snapshot.?.value,
        .thread = store.snapshot.?.value.Threads.?[0],
    };
    try state.timeline.segments.append(a, .{ .kind = .entry, .start = 0, .end = 1, .key = 101 });
    try state.timeline.segments.append(a, .{ .kind = .entry, .start = 1, .end = 2, .key = 102 });
    try extractMarkers(&f);

    const markers = state.timeline.navigator.markers.items;
    try t.expectEqual(@as(usize, 4), markers.len);
    try t.expect(!markers[0].loaded);
    try t.expect(!markers[1].loaded);
    try t.expect(markers[2].loaded);
    try t.expect(markers[3].loaded);
    // Unloaded and loaded markers resolve identical microsecond timestamps.
    try t.expectEqual(ts_prev2, markers[0].started_at_us.?);
    try t.expectEqual(ts_prev1, markers[1].started_at_us.?);
    try t.expectEqual(ts_today, markers[2].started_at_us.?);
    try t.expectEqual(ts_run_fb, markers[3].started_at_us.?);

    const area = rect(0, 0, 900, 600);
    const rail = railRect(area, state.timeline.top_pad, markers.len, 500).?;

    // Hover unloaded marker #0 with timestamp vs without timestamp -> overlay renders extra clock + time glyphs.
    c.pointer = .{ .x = rail.x + 8, .y = tickY(rail, 0, markers.len) };
    try paint(&f, area);
    try t.expectEqual(@as(?usize, 0), state.timeline.navigator.hovered);
    try t.expect(c.layer.children.items.len > 0);
    const with_ts_count = c.layer.children.items[c.layer.children.items.len - 1].scene.items.items.len;

    state.timeline.navigator.markers.items[0].started_at_us = null;
    try c.beginFrame(900, 600, 1, 2.0);
    c.pointer = .{ .x = rail.x + 8, .y = tickY(rail, 0, markers.len) };
    try paint(&f, area);
    try t.expect(c.layer.children.items.len > 0);
    const no_ts_count = c.layer.children.items[c.layer.children.items.len - 1].scene.items.items.len;
    try t.expect(with_ts_count >= no_ts_count + 8);

    // Hover loaded marker #2 with timestamp -> overlay renders popover with clock + time glyphs too.
    try c.beginFrame(900, 600, 1, 3.0);
    c.pointer = .{ .x = rail.x + 8, .y = tickY(rail, 2, markers.len) };
    try paint(&f, area);
    try t.expectEqual(@as(?usize, 2), state.timeline.navigator.hovered);
    try t.expect(c.layer.children.items.len > 0);
    const loaded_count = c.layer.children.items[c.layer.children.items.len - 1].scene.items.items.len;
    try t.expect(loaded_count >= 15);
}
