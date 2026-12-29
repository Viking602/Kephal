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
    hovered: ?usize = null,
    wheel_over_rail: bool = false,
    dragging: bool = false,
    // Don't resample a long rail under the pointer as we move the list.
    press_active: usize = 0,
    // Retain the original selection through small pointer jitter. A null
    // origin during a press means the pointer already started scrubbing.
    press_y: ?f32 = null,
    scroll: ?struct { from: f64, to: f64, at: f64, historical: bool } = null,
    flash_key: ?u64 = null,
    flash_until: f64 = 0,
    pending_jump_seq: i64 = 0,
    markers: std.ArrayList(Marker) = .empty,
    // Positions of markers belonging to the materialized pages, in order.
    loaded: std.ArrayList(usize) = .empty,

    fn scrubbing(self: *const NavState, y: f32) bool {
        if (!self.dragging) return false;
        const origin = self.press_y orelse return true;
        return @abs(y - origin) >= 3;
    }

    pub fn resetPointer(self: *NavState) void {
        self.hovered = null;
        self.wheel_over_rail = false;
        self.dragging = false;
        self.press_y = null;
    }

    pub fn deinit(self: *NavState, a: A) void {
        self.loaded.deinit(a);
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

fn markerIndex(markers: []const b.p.NavMarker, seq: i64) usize {
    var lo: usize = 0;
    var hi = markers.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (markers[mid].Seq < seq) lo = mid + 1 else hi = mid;
    }
    return lo;
}

fn markerTimestampUs(f: *const b.Frame, entry: b.p.Entry) ?i64 {
    if (b.chat.entrySentTimeUs(f, entry)) |us| return us;
    const markers = f.store.nav_markers;
    const i = markerIndex(markers, entry.Seq);
    if (i < markers.len and markers[i].Seq == entry.Seq) return b.chat.timestamp(markers[i].StartedAt);
    return null;
}

const MarkerWriter = struct {
    nav: *NavState,
    a: A,
    reuse: bool,
    count: usize = 0,

    fn put(self: *MarkerWriter, m: Marker) !void {
        if (m.loaded) try self.nav.loaded.append(self.a, self.count);
        if (self.count < self.nav.markers.items.len) {
            self.nav.markers.items[self.count] = m;
        } else try self.nav.markers.append(self.a, m);
        self.count += 1;
    }

    fn unloaded(self: *MarkerWriter, f: *b.Frame, first: i64, end: i64) !void {
        if (first >= end) return;
        const all = f.store.nav_markers;
        const rows = all[markerIndex(all, first)..markerIndex(all, end)];
        if (rows.len == 0) return;
        // A single tail delta cannot change the store's independent marker
        // arena. Skip both the prefix and the gap if they are still in place.
        // Loaded entries always refresh their borrowed strings below.
        const old = self.nav.markers.items;
        const next = self.count + rows.len;
        if (self.reuse and next <= old.len and !old[self.count].loaded and !old[next - 1].loaded and
            old[self.count].seq == rows[0].Seq and old[next - 1].seq == rows[rows.len - 1].Seq)
        {
            self.count = next;
            return;
        }
        try self.nav.markers.ensureTotalCapacity(self.a, next);
        for (rows) |nm| {
            const is_steer = b.same(nm.Kind, "steer");
            const fallback_title = if (is_steer) f.s.tr("Steering message", "中途插话") else f.s.tr("User message", "用户消息");
            try self.put(.{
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
};

/// Scans persistent thread markers plus loaded timeline segments to extract one
/// chronological navigation node per user-initiated message, including earlier
/// unloaded pages and initial loading before the full timeline arrives.
pub fn extractMarkers(f: *b.Frame) !void {
    const s = &f.s.timeline;
    const nav = &s.navigator;
    nav.loaded.clearRetainingCapacity();
    var writer = MarkerWriter{
        .nav = nav,
        .a = f.s.allocator,
        .reuse = s.revision != null and s.revision == f.store.tail_delta_from and !f.s.bot_active,
    };
    const entries = f.store.timeline;
    const history_offset: usize = @intFromBool(s.history_slot);
    const first_loaded_seq: i64 = if (entries.len > 0) entries[0].Seq else std.math.maxInt(i64);

    if (entries.len == 0 or f.store.has_older) try writer.unloaded(f, 0, first_loaded_seq);

    for (s.segments.items, 0..) |seg, si| {
        if (seg.kind != .entry or seg.start >= entries.len) continue;
        const e = entries[seg.start];
        if (e.AskReply != null) continue;
        const steer = b.same(e.Kind, "steer");
        if (!steer and !b.same(e.Kind, "input") and !b.same(e.Kind, "user")) continue;
        const sp = splitHeadline(e.Text, if (steer) f.s.tr("Steering message", "中途插话") else f.s.tr("User message", "用户消息"));
        try writer.put(.{
            .list_index = si + history_offset,
            .segment_key = seg.key,
            .seq = e.Seq,
            .kind = if (steer) .steer else .user,
            .title = sp.title,
            .preview = sp.preview,
            .started_at_us = markerTimestampUs(f, e),
        });
    }
    nav.markers.shrinkRetainingCapacity(writer.count);
}

fn historicalMarker(f: *const b.Frame, marker: Marker) bool {
    return !f.s.bot_active and marker.seq > 0 and marker.seq < f.store.oldest_seq;
}

fn positionMarker(f: *b.Frame, y: f64, historical: bool) void {
    const list = &f.s.timeline.list;
    list.scrollTo(y);
    // An entire page of folded tool calls can fit in the viewport. Clamping
    // its target to the bottom should not enable live follow.
    if (historical) list.following_bottom = false;
}

fn activateMarker(f: *b.Frame, marker: Marker) void {
    const s = &f.s.timeline;
    if (marker.loaded) {
        s.navigator.pending_jump_seq = 0;
        jumpTo(f, marker);
        if (marker.list_index + 1 >= s.list.itemCount() and !historicalMarker(f, marker)) s.list.following_bottom = true;
        return;
    }
    s.list.following_bottom = false;
    s.navigator.scroll = null;
    s.navigator.pending_jump_seq = marker.seq;
    f.c.requestFrame();
}

pub fn resolvePendingJump(f: *b.Frame) void {
    const s = &f.s.timeline;
    const nav = &s.navigator;
    const target = nav.pending_jump_seq;
    if (target <= 0) return;
    var fallback_marker: ?Marker = null;
    for (nav.loaded.items) |i| {
        const m = nav.markers.items[i];
        if (m.seq == target) {
            nav.pending_jump_seq = 0;
            // The previous scroll offset belongs to a different page.
            // Tweening from it would sweep through unrelated messages.
            positionMarker(f, s.list.rowOffset(m.list_index), historicalMarker(f, m));
            nav.scroll = null;
            nav.triggerFlash(m.segment_key, f.c.workbench_time);
            f.c.requestFrame();
            return;
        }
        if (fallback_marker == null and m.seq > target) {
            fallback_marker = m;
        }
    }
    if (!f.store.timeline_pending and !f.store.loading_older) {
        nav.pending_jump_seq = 0;
        if (!f.store.has_older) if (fallback_marker) |m| jumpTo(f, m);
    }
}

pub fn jumpTo(f: *b.Frame, marker: Marker) void {
    const s = &f.s.timeline;
    s.list.following_bottom = false;
    const target_offset = s.list.rowOffset(marker.list_index);
    const historical = historicalMarker(f, marker);
    if (f.c.scheduler.reduce_motion or f.c.instant_transition) {
        positionMarker(f, target_offset, historical);
        s.navigator.scroll = null;
    } else s.navigator.scroll = .{ .from = s.list.scroll_y, .to = target_offset, .at = f.c.workbench_time, .historical = historical };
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
    positionMarker(f, std.math.lerp(scroll.from, scroll.to, b.core.motion.Easing.sample(.easeOutCubic, u)), scroll.historical);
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

fn pickIndex(picked: *std.ArrayList(usize), index: usize) void {
    var lo: usize = 0;
    var hi = picked.items.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const other = picked.items[mid];
        if (index == other) return;
        if (index < other) hi = mid else lo = mid + 1;
    }
    picked.insertAssumeCapacity(lo, index);
}

// The rail only has room for a few dozen ticks. Sample their original
// positions directly, without a full-size bitmap or a scan of older pages.
fn sampledIndices(a: A, nav: *const NavState, slots: usize, active: usize) ![]const usize {
    const markers = nav.markers.items;
    if (markers.len <= slots) {
        const all = try a.alloc(usize, markers.len);
        for (all, 0..) |*index, i| index.* = i;
        return all;
    }
    std.debug.assert(slots >= 3);
    var picked = try std.ArrayList(usize).initCapacity(a, slots);
    pickIndex(&picked, 0);
    pickIndex(&picked, markers.len - 1);
    pickIndex(&picked, @min(active, markers.len - 1));
    // Unloaded entries are always user or steering messages.
    for (nav.loaded.items) |i| {
        if (picked.items.len == slots) break;
        if (markers[i].kind.isPriority()) pickIndex(&picked, i);
    }
    for (1..slots + 1) |k| {
        if (picked.items.len == slots) break;
        pickIndex(&picked, @intFromFloat(@round(b.num(k) * b.num(markers.len - 1) / b.num(slots + 1))));
    }
    for (0..slots) |i| {
        if (picked.items.len == slots) break;
        pickIndex(&picked, i);
    }
    return picked.items;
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

// The rail and its arrow keys follow the prompt owning the top row. A
// later prompt entering at the bottom must not advance the current turn.
fn activeMarker(s: *b.chat.State) usize {
    const nav = &s.navigator;
    const loaded = nav.loaded.items;
    if (loaded.len == 0) return nav.markers.items.len -| 1;
    // At the end (including a chat that fits on one screen), the latest
    // prompt may never reach the top of the viewport.
    if (s.list.scroll_y >= s.list.maxScroll()) return loaded[loaded.len - 1];

    const first = s.list.visibleRange(s.list.viewport_h, 0).first;
    const row = @max(first, @as(usize, @intFromBool(s.history_slot)));
    var lo: usize = 0;
    var hi = loaded.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (nav.markers.items[loaded[mid]].list_index <= row) lo = mid + 1 else hi = mid;
    }
    // A loaded page can start in the reply to an earlier, unloaded prompt.
    return if (lo == 0) loaded[0] -| 1 else loaded[lo - 1];
}

fn railIndices(a: A, rail: b.R, nav: *const NavState, active: usize) ![]const usize {
    const slots: usize = @max(3, 1 + @as(usize, @intFromFloat(@max(@as(f32, 0), (rail.h - 16) / 8.5))));
    return sampledIndices(a, nav, slots, if (nav.dragging) nav.press_active else active);
}

fn scrubOffset(s: *const b.chat.State, indices: []const usize, slot: usize, limit: f64) f64 {
    const marker = s.navigator.markers.items[indices[slot]];
    if (!marker.loaded) return 0;
    if (slot == indices.len - 1) return limit;
    return @min(limit, s.list.rowOffset(marker.list_index));
}

// A tick represents a prompt, not a fixed number of pixels. Interpolate only
// between adjacent displayed anchors so long replies get their full travel.
fn scrub(s: *b.chat.State, rail: b.R, indices: []const usize, y: f32) void {
    const nav = &s.navigator;
    nav.press_y = null;
    nav.scroll = null;
    nav.pending_jump_seq = 0;
    nav.flash_key = null;
    const limit = s.list.maxScroll();
    if (limit <= 0) return;
    const offset = if (indices.len == 1)
        limit * std.math.clamp((y - rail.y - 8) / @max(1, rail.h - 16), 0, 1)
    else blk: {
        const near = nearestMarkerIndex(rail, y, indices.len);
        const left = @min(indices.len - 2, if (y < tickY(rail, near, indices.len)) near -| 1 else near);
        const top = tickY(rail, left, indices.len);
        const bottom = tickY(rail, left + 1, indices.len);
        const u: f64 = std.math.clamp((y - top) / (bottom - top), 0, 1);
        break :blk std.math.lerp(scrubOffset(s, indices, left, limit), scrubOffset(s, indices, left + 1, limit), u);
    };
    s.list.scrollTo(offset);
    s.list.following_bottom = offset >= limit;
}

/// Apply rail input before the list measures and paints its visible window.
/// Wheel events are handled by the list itself, including over the rail.
pub fn handleInput(f: *b.Frame, timeline_rect: b.R) !void {
    const c = f.c;
    const s = &f.s.timeline;
    const nav = &s.navigator;
    if (c.events.items.len == 0) return;
    const rail = railRect(timeline_rect, s.top_pad, nav.markers.items.len, s.list.maxScroll()) orelse return;
    const rail_id = b.id("chat.nav.rail");
    var selection: ?usize = null;
    var samples: ?[]const usize = null;
    const previous_target = nav.pending_jump_seq;
    for (c.events.items) |ev| {
        switch (ev.input) {
            .scroll => |v| nav.wheel_over_rail = rail.contains(v.at),
            .move, .down, .leave, .blur => nav.wheel_over_rail = false,
            else => {},
        }
        if (ev.input == .key) {
            const key = ev.input.key;
            const shortcut = key.mods.primary() and key.mods.alt and (key.code == .up or key.code == .down);
            if (ev.target != rail_id and !shortcut) continue;
            const active = selection orelse activeMarker(s);
            const last = nav.markers.items.len - 1;
            selection = switch (key.code) {
                .up => active -| 1,
                .down => @min(last, active + 1),
                .home => 0,
                .end => last,
                else => continue,
            };
            const chosen = nav.markers.items[selection.?];
            activateMarker(f, chosen);
            if (key.code == .end and chosen.loaded) s.list.following_bottom = true;
            continue;
        }
        if (ev.target != rail_id or (ev.input != .down and !nav.dragging)) continue;
        if (ev.input == .down) {
            nav.press_active = activeMarker(s);
            nav.dragging = true;
            nav.press_y = ev.input.down.y;
        }
        if (samples == null) samples = try railIndices(c.temp(), rail, nav, nav.press_active);
        const indices = samples.?;
        if (ev.input == .up or ev.input == .blur) {
            // An append or a completed history read can resample the ticks
            // between down and up. Only an actual drag selects a new tick.
            if (ev.input == .up and nav.scrubbing(ev.input.up.y)) {
                const chosen = nav.markers.items[indices[nearestMarkerIndex(rail, ev.input.up.y, indices.len)]];
                // A coalesced drag can arrive without any move event. Short
                // lists have no scroll travel to position the chosen marker.
                if (!chosen.loaded or s.list.maxScroll() <= 0) {
                    activateMarker(f, chosen);
                } else scrub(s, rail, indices, ev.input.up.y);
            }
            nav.dragging = false;
            nav.press_y = null;
            continue;
        }
        if (ev.input == .down) {
            const chosen = nav.markers.items[indices[nearestMarkerIndex(rail, ev.input.down.y, indices.len)]];
            activateMarker(f, chosen);
        } else if (ev.input == .move and nav.scrubbing(ev.input.move.y)) {
            scrub(s, rail, indices, ev.input.move.y);
        }
    }
    // A down, drag, and release may arrive in one input batch. Only the
    // final selection should reach the history worker.
    if (nav.pending_jump_seq > 0 and nav.pending_jump_seq != previous_target)
        try f.emit(.{ .load_history_to_seq = nav.pending_jump_seq });
}

pub fn paint(f: *b.Frame, timeline_rect: b.R) !void {
    const c = f.c;
    const s = &f.s.timeline;
    const nav = &s.navigator;
    const rail = railRect(timeline_rect, s.top_pad, nav.markers.items.len, s.list.maxScroll()) orelse return nav.resetPointer();
    const active = activeMarker(s);
    const indices = try railIndices(c.temp(), rail, nav, active);
    {
        const previous = c.layer.wheel;
        c.layer.wheel = b.id("chat.list");
        defer c.layer.wheel = previous;
        try c.region(b.id("chat.nav.rail"), rail, true, .pointer);
    }
    const rail_hovered = !nav.wheel_over_rail and rail.contains(c.pointer) and c.layout.focus_trap == null;
    const hovered = rail_hovered or nav.dragging;
    nav.hovered = if (hovered) nearestMarkerIndex(rail, c.pointer.y, indices.len) else null;
    const active_idx = std.mem.indexOfScalar(usize, indices, active) orelse 0;

    const narrow = rail.w == 18;
    const base_w: f32 = if (narrow) 4 else 4.5;
    const active_w: f32 = if (narrow) 11 else 14;
    const peak: f32 = if (hovered) (if (narrow) @as(f32, 15) else 19) else active_w;
    // Ticks are spaced by message, not by scroll distance. Both the ink
    // and its falloff must follow the same turn in the frame just painted.
    const focus_y = if (hovered) c.pointer.y else tickY(rail, active_idx, indices.len);
    for (indices, 0..) |index, i| {
        const m = nav.markers.items[index];
        const ty = tickY(rail, i, indices.len);
        const focused = if (nav.hovered) |idx| idx == i else i == active_idx;
        const active_tick = !nav.dragging and index == active;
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
        const m = nav.markers.items[indices[hi]];
        const ty = tickY(rail, hi, indices.len);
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
        const chronological = indices[hi];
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

test "the rail follows the turn at the top even when three prompts fit on screen" {
    const t = std.testing;
    const a = t.allocator;
    const c = try b.C.init(a, null);
    defer c.deinit();
    var store = try b.Store.init(a, "rail");
    defer store.deinit();
    var state = try b.WorkbenchState.init(a);
    defer state.deinit();
    const list = &state.timeline.list;
    const nav = &state.timeline.navigator;
    try list.setItemCount(18);
    list.setViewportHeight(205);
    for (0..9) |i| {
        try nav.markers.append(a, .{ .list_index = i * 2, .segment_key = i + 1, .kind = .user, .title = "prompt" });
        try nav.loaded.append(a, i);
    }
    var f = b.Frame{ .c = c, .s = &state, .store = &store, .snap = .{} };
    list.scrollTo(0);
    try t.expectEqual(5, list.visibleRange(list.viewport_h, 0).last);
    try t.expectEqual(0, activeMarker(&state.timeline));

    // Down from the top must land on the second prompt, not skip to the fourth.
    try c.beginFrame(1280, 720, 1, 0);
    c.scheduler.reduce_motion = true;
    try c.events.append(c.input_arena.allocator(), .{ .target = b.id("chat.nav.rail"), .input = .{ .key = .{ .code = .down } } });
    try handleInput(&f, rect(280, 100, 960, 205));
    try paint(&f, rect(280, 100, 960, 205));
    try t.expectEqual(list.rowOffset(2), list.scroll_y);
    try t.expectEqual(2, nav.flash_key.?);
    _ = try c.finishFrame(false);
    try t.expectEqual(1, activeMarker(&state.timeline));
    list.scrollTo(list.rowOffset(4) - 0.5);
    try t.expectEqual(1, activeMarker(&state.timeline));
    list.scrollTo(list.rowOffset(4));
    try t.expectEqual(2, activeMarker(&state.timeline));
    list.scrollTo(list.maxScroll());
    try t.expectEqual(8, activeMarker(&state.timeline));
    list.scrollTo(0);
    try t.expectEqual(0, activeMarker(&state.timeline));
}

test "uneven replies keep one width peak at the current turn in both scroll directions" {
    const t = std.testing;
    const a = t.allocator;
    const c = try b.C.init(a, null);
    defer c.deinit();
    var store = try b.Store.init(a, "rail");
    defer store.deinit();
    var state = try b.WorkbenchState.init(a);
    defer state.deinit();
    var f = b.Frame{ .c = c, .s = &state, .store = &store, .snap = .{} };
    const list = &state.timeline.list;
    const nav = &state.timeline.navigator;
    try list.setItemCount(26);
    list.setViewportHeight(300);
    for (0..26) |i| list.updateItemHeight(i, if (i == 1) 720 else 54);
    for (0..13) |i| {
        try nav.markers.append(a, .{ .list_index = i * 2, .segment_key = i + 1, .kind = .user, .title = "prompt" });
        try nav.loaded.append(a, i);
    }
    for ([_]usize{ 5, 7, 4, 12, 0 }, 0..) |expected, frame| {
        try c.beginFrame(1280, 720, 1, @as(f64, @floatFromInt(frame)) / 120);
        list.scrollTo(list.rowOffset(expected * 2));
        try t.expectEqual(expected, activeMarker(&state.timeline));
        try paint(&f, rect(280, 100, 960, 300));
        const ticks = c.scene.items.items;
        try t.expectEqual(13, ticks.len);
        for (ticks, 0..) |tick, i| {
            if (i == expected) continue;
            const nearer = if (i < expected) i + 1 else i - 1;
            try t.expect(tick.i.rect[2] <= ticks[nearer].i.rect[2]);
        }
        _ = try c.finishFrame(false);
    }
}

test "the rail distinguishes a partial reply from the first loaded prompt" {
    const t = std.testing;
    const a = t.allocator;
    var s = try b.chat.State.init(a);
    defer s.deinit(a);
    const nav = &s.navigator;
    try nav.markers.append(a, .{ .list_index = 0, .segment_key = 1, .loaded = false, .kind = .user, .title = "earlier" });
    try t.expectEqual(0, activeMarker(&s));
    try nav.markers.append(a, .{ .list_index = 1, .segment_key = 2, .kind = .steer, .title = "steer" });
    try nav.markers.append(a, .{ .list_index = 3, .segment_key = 3, .kind = .user, .title = "next" });
    try nav.loaded.appendSlice(a, &.{ 1, 2 });
    try s.list.setItemCount(8);
    s.list.setViewportHeight(180);
    s.list.scrollTo(0);
    try t.expectEqual(0, activeMarker(&s));
    s.list.scrollTo(s.list.rowOffset(1));
    try t.expectEqual(1, activeMarker(&s));
    s.history_slot = true;
    s.list.scrollTo(0);
    try t.expectEqual(1, activeMarker(&s));
    s.list.setViewportHeight(600);
    try t.expectEqual(2, activeMarker(&s));
}

test "a short rail keeps endpoints, the active message and priority ticks in chronological order" {
    const t = std.testing;
    const a = t.allocator;
    var nav: NavState = .{};
    defer nav.deinit(a);
    for (0..513) |i| {
        const loaded = i == 8 or i == 252 or i == 444 or i == 491;
        if (loaded) try nav.loaded.append(a, i);
        try nav.markers.append(a, .{
            .segment_key = i + 1,
            .list_index = i,
            .loaded = loaded,
            .kind = if (i == 8) .approval else if (i == 444) .error_item else .user,
            .title = "",
        });
    }
    for ([_]usize{ 0, 252, 444, 512 }) |active| {
        for ([_]usize{ 5, 13, 48, 512, 520 }) |slots| {
            const sampled = try sampledIndices(a, &nav, slots, active);
            defer a.free(sampled);
            try t.expectEqual(@min(slots, nav.markers.items.len), sampled.len);
            for (sampled[1..], sampled[0 .. sampled.len - 1]) |index, prev| try t.expect(prev < index);
            for ([_]usize{ 0, 8, active, 444, 512 }) |index| try t.expect(std.mem.indexOfScalar(usize, sampled, index) != null);
        }
    }
}

test "markers keep their order when the full prefix arrives during a pending jump" {
    const t = std.testing;
    const a = t.allocator;
    const c = try b.C.init(a, null);
    defer c.deinit();
    var store = try b.Store.init(a, "nav-gap");
    defer store.deinit();
    var state = try b.WorkbenchState.init(a);
    defer state.deinit();
    store.oldest_seq = 5000;
    store.has_older = true;
    store.loading_older = true;
    store.nav_markers = &.{
        .{ .Seq = 1, .Kind = "input" },
        .{ .Seq = 100, .Kind = "input" },
        .{ .Seq = 120, .Kind = "steer" },
        .{ .Seq = 121, .Kind = "input" },
        .{ .Seq = 3500, .Kind = "steer" },
        .{ .Seq = 5000, .Kind = "input" },
    };
    store.timeline = &.{.{ .Seq = 5000, .Kind = "input", .Text = "live" }};
    try c.beginFrame(900, 600, 1, 1.0);
    var f = b.Frame{ .c = c, .s = &state, .store = &store, .snap = .{} };
    const s = &state.timeline;
    try s.segments.append(a, .{ .kind = .entry, .start = 0, .end = 1, .key = 105 });
    try extractMarkers(&f);
    const nav = &s.navigator;
    try t.expectEqualSlices(usize, &.{5}, nav.loaded.items);
    nav.pending_jump_seq = 120;
    resolvePendingJump(&f);
    try t.expectEqual(120, nav.pending_jump_seq);
    store.timeline = &.{
        .{ .Seq = 1, .Kind = "input", .Text = "start" },
        .{ .Seq = 100, .Kind = "input", .Text = "one" },
        .{ .Seq = 120, .Kind = "steer", .Text = "two" },
        .{ .Seq = 121, .Kind = "input", .Text = "three" },
        .{ .Seq = 3500, .Kind = "steer", .Text = "four" },
        .{ .Seq = 5000, .Kind = "input", .Text = "live" },
    };
    store.has_older = false;
    store.loading_older = false;
    s.segments.clearRetainingCapacity();
    for (0..6) |i| try s.segments.append(a, .{ .kind = .entry, .start = i, .end = i + 1, .key = i + 100 });
    try extractMarkers(&f);
    try t.expectEqual(store.nav_markers.len, nav.markers.items.len);
    try t.expectEqualSlices(usize, &.{ 0, 1, 2, 3, 4, 5 }, nav.loaded.items);
    s.revision = 10;
    store.tail_delta_from = 10;
    var moved = store.timeline[0..6].*;
    moved[5].Text = "relocated live prompt";
    store.timeline = &moved;
    try extractMarkers(&f);
    try t.expectEqualStrings("relocated live prompt", nav.markers.items[5].title);
    for (store.nav_markers, nav.markers.items) |expected, marker| {
        try t.expectEqual(expected.Seq, marker.seq);
        try t.expect(marker.loaded);
    }
    try s.list.setItemCount(6);
    s.list.viewport_h = 50;
    resolvePendingJump(&f);
    try t.expectEqual(0, nav.pending_jump_seq);
    try t.expectEqual(s.list.rowOffset(2), s.list.scroll_y);
    try t.expectEqual(102, nav.flash_key.?);
    try t.expect(nav.scroll == null);

    // Collapsing the tool groups can remove all scroll travel. Both kinds
    // of jump must keep the historical selection off live follow.
    s.list.setViewportHeight(1000);
    s.list.setStickToBottom(true);
    try t.expectEqual(0, s.list.maxScroll());
    nav.pending_jump_seq = 100;
    resolvePendingJump(&f);
    try t.expect(!s.list.following_bottom);
    activateMarker(&f, nav.markers.items[2]);
    c.workbench_time += 1;
    advance(&f);
    try t.expect(!s.list.following_bottom and nav.scroll == null);
    c.scheduler.reduce_motion = true;
    activateMarker(&f, nav.markers.items[1]);
    try t.expect(!s.list.following_bottom);
    activateMarker(&f, nav.markers.items[5]);
    try t.expect(s.list.following_bottom);
}

test "a click on the long history rail keeps the pressed message across a live append" {
    const t = std.testing;
    const a = t.allocator;
    const c = try b.C.init(a, null);
    defer c.deinit();
    var store = try b.Store.init(a, "rail");
    defer store.deinit();
    var state = try b.WorkbenchState.init(a);
    defer state.deinit();
    const list = &state.timeline.list;
    try list.setItemCount(1);
    list.setViewportHeight(420);
    const nav = &state.timeline.navigator;
    for (0..4096) |i| try nav.markers.append(a, .{
        .segment_key = i + 1,
        .seq = @intCast(i * 16 + 1),
        .list_index = 0,
        .loaded = i == 4095,
        .kind = .user,
        .title = "message",
    });
    try nav.loaded.append(a, 4095);
    const r = rect(280, 100, 960, 420);
    const rail = railRect(r, state.timeline.top_pad, nav.markers.items.len, list.maxScroll()).?;
    const x = rail.x + 3;
    const y = rail.y + rail.h * 0.75;
    var f = b.Frame{ .c = c, .s = &state, .store = &store, .snap = .{} };
    try c.beginFrame(1280, 720, 1, 0);
    try handleInput(&f, r);
    try paint(&f, r);
    _ = try c.finishFrame(false);
    try t.expectEqual(b.id("chat.nav.rail"), c.hitIdAt(x, y).?);

    try c.feed(.{ .down = .{ .x = x, .y = y } });
    try c.beginFrame(1280, 720, 1, 0.016);
    try handleInput(&f, r);
    try paint(&f, r);
    try t.expectEqual(1, f.actions.items.len);
    const pressed = f.actions.items[0].load_history_to_seq;
    try t.expect(pressed > 1 and pressed < 65521);
    try t.expectEqual(pressed, nav.pending_jump_seq);
    _ = try c.finishFrame(false);
    f.actions = .empty;

    // New messages can change the sample under a stationary pointer.
    try nav.markers.append(a, .{ .segment_key = 4097, .seq = 65537, .list_index = 0, .kind = .user, .title = "live" });
    try nav.loaded.append(a, 4096);
    try c.feed(.{ .move = .{ .x = x, .y = y + 1 } });
    try c.feed(.{ .up = .{ .x = x, .y = y + 1 } });
    try c.beginFrame(1280, 720, 1, 0.064);
    try handleInput(&f, r);
    try paint(&f, r);
    try t.expectEqual(pressed, nav.pending_jump_seq);
    try t.expectEqual(0, f.actions.items.len);
    try t.expect(!nav.dragging);
    _ = try c.finishFrame(false);

    // Coalesced events must not issue a second read for the tick we pressed.
    const first_y = rail.y + 8;
    try c.feed(.{ .down = .{ .x = x, .y = y } });
    try c.feed(.{ .move = .{ .x = x, .y = first_y } });
    try c.feed(.{ .up = .{ .x = x, .y = first_y } });
    try c.feed(.{ .move = .{ .x = x, .y = y } });
    try c.beginFrame(1280, 720, 1, 0.080);
    try handleInput(&f, r);
    try paint(&f, r);
    try t.expectEqual(1, f.actions.items.len);
    try t.expectEqual(1, f.actions.items[0].load_history_to_seq);
    try t.expectEqual(1, nav.pending_jump_seq);
    _ = try c.finishFrame(false);
    f.actions = .empty;

    // A drag back to the live end still works with no scrollable rows.
    const last_y = rail.y + rail.h - 8;
    try c.feed(.{ .down = .{ .x = x, .y = first_y } });
    try c.feed(.{ .move = .{ .x = x, .y = last_y } });
    try c.feed(.{ .up = .{ .x = x, .y = last_y } });
    try c.beginFrame(1280, 720, 1, 0.096);
    try handleInput(&f, r);
    try paint(&f, r);
    try t.expectEqual(0, nav.pending_jump_seq);
    try t.expectEqual(0, f.actions.items.len);
    try t.expect(list.following_bottom);
    _ = try c.finishFrame(false);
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
