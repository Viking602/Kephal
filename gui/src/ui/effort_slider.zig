//! Model picker thinking-depth track and its labelled settings control.
const std = @import("std");
const motion = @import("core").motion;
const kubai = @import("kubai_motion.zig");
const numericWeight = @import("widgets.zig").numericWeight;
const ui = @import("widget_context.zig");
const draw = @import("scene.zig");
const theme = ui.theme;
const C = ui.UiContext;
const Rect = ui.Rect;
const Color = ui.Color;
const rect = ui.rect;
const num = draw.number;
const mix = theme.mix;
const alpha = theme.withAlpha;
const white = theme.hex(0xffffff);
fn unit(x: f32) f32 {
    return std.math.clamp(x, 0, 1);
}
fn flag(value: bool) f32 {
    return @floatFromInt(@intFromBool(value));
}
fn fade(color: Color, opacity: f32) Color {
    return alpha(color, color[3] * opacity);
}

const Vendor = enum { codex, claude, agy, pi, dim };
fn vendor(runtime: []const u8) Vendor {
    const id = std.mem.trim(u8, runtime, " \t\r\n");
    inline for (std.enums.values(Vendor)) |rt| if (std.ascii.eqlIgnoreCase(@tagName(rt), id)) return rt;
    return .agy;
}

const liquid = @import("liquid.zig");

pub const EffortSliderState = struct {
    initialized: bool = false,
    index: usize = 0,
    position: motion.Spring = liquid.range.motion(0, 0.004),
    press: motion.Spring = liquid.press.motion(0, 0.008),
    hover: motion.Tween = .init(0, 0, 0, .disclosureOpen),
    ultra: motion.Tween = .init(0, 0, 0, .disclosureOpen),
    stretch: motion.Tween = .init(0, 0, 0, .disclosureOpen),
    last_vendor: Vendor = .agy,
    switch_at: f64 = -2,
    burst_until: f64 = -1,
    wave_phase: f64 = 0.14,
    wave_rate: f64 = 0,
    last_x: ?f32 = null,
    last_move: f64 = 0,
    drag_stretch: f32 = 0,
    pulse_start: ?f64 = null,
};
pub const EffortSliderOptions = struct {
    levels: []const []const u8,
    labels: []const []const u8 = &.{},
    current_index: usize,
    runtime: []const u8,
    compact: bool = false,
    disabled: bool = false,
    state: ?*EffortSliderState = null,
};
pub const EffortSliderResult = struct { index: usize, changed: bool };
pub const EffortControlOptions = struct {
    levels: []const []const u8,
    labels: []const []const u8 = &.{},
    current_index: usize,
    runtime: []const u8,
    compact: bool = false,
    disabled: bool = false,
    state: ?*EffortSliderState = null,
    title: []const u8 = "Thinking level",
    mode_label: []const u8 = "Persistent mode",
    description: []const u8 = "",
    descriptions: []const []const u8 = &.{},
    show_desc: bool = true,
};

fn stateFor(c: *C, id: u64, external: ?*EffortSliderState) !*EffortSliderState {
    if (external) |state| return state;
    const mem = try c.memory(id);
    if (mem.effort) |s| return s;
    const s = try c.a.create(EffortSliderState);
    s.* = .{};
    mem.effort = s;
    return s;
}
fn advanceSpring(c: *C, s: *motion.Spring, target: f32, snap: bool) f32 {
    const starting = !s.active and @abs(s.target - @as(f64, target)) > 1e-6;
    s.setTarget(target);
    const step_dt: f64 = if (starting) @min(c.dt, 1.0 / 60.0) else @min(c.dt, 0.1);
    if (snap or c.instant_transition or c.scheduler.reduce_motion) s.snap() else if (!c.paused() and s.step(step_dt)) c.animate();
    return @floatCast(s.value);
}
fn tween(c: *C, tr: *motion.Tween, target: f32, duration: f64, snap: bool) f32 {
    const starting = !tr.active and tr.to != target;
    if (tr.to != target) tr.retarget(target, duration, .disclosureOpen);
    const step_dt: f64 = if (starting) @min(c.dt, 1.0 / 60.0) else c.dt;
    if (snap or c.scheduler.reduce_motion) tr.snap() else if (!c.paused() and tr.step(step_dt)) c.animate();
    return @floatCast(tr.value);
}

fn activeDeepColors(p: theme.Palette, cols: kubai.Colors, depth: f32, ultra: f32) [3]Color {
    const anchor = theme.hex(if (p.dark) 0x0e131d else 0x18202d);
    const base_s = mix(anchor, cols.primary, 0.34);
    const base_m = mix(cols.primary, anchor, 0.26);
    const base_e = mix(cols.primary, cols.secondary, 0.48);
    const slate = if (p.dark) mix(theme.hex(0x252c3d), base_m, 0.48) else mix(p.text_subtle, base_m, 0.46);
    const charge = 0.28 + depth * 0.72;
    return .{
        mix(mix(slate, base_s, charge), mix(anchor, cols.primary, 0.48), ultra),
        mix(mix(slate, base_m, charge), mix(cols.primary, cols.secondary, 0.42), ultra),
        mix(mix(slate, base_e, 0.45 + depth * 0.55), mix(cols.secondary, cols.primary, 0.18), ultra),
    };
}

fn gradient(c: *C, r: Rect, radius: f32, colors: [3]Color, mid: f32, opacity: f32, oklab: bool) !void {
    const q = c.pixels(r);
    const axis = draw.Vec4{ q[0], q[1], q[0] + q[2], q[1] };
    const stops = [_]draw.Stop{ .{ .at = 0, .color = fade(colors[0], opacity) }, .{ .at = mid, .color = fade(colors[1], opacity) }, .{ .at = 1, .color = fade(colors[2], opacity) } };
    if (oklab) try c.scene.linearOklab(q, radius * c.scale, axis, &stops) else try c.scene.gradient(q, radius * c.scale, false, axis, &stops);
}

fn brand(c: *C, slug: []const u8, x: f32, y: f32, size: f32, ink: Color, degrees: f32) !void {
    try c.brandSlug(slug, rect(x - size / 2, y - size / 2, size, size), ink);
    if (degrees == 0) return;
    const cs = @cos(degrees * (std.math.pi / 180.0));
    const sn = @sin(degrees * (std.math.pi / 180.0));
    const px = x * c.scale;
    const py = y * c.scale;
    c.scene.transformLast(.{ cs, -sn, px - cs * px + sn * py }, .{ sn, cs, py - sn * px - cs * py });
}
fn promptLine(c: *C, x: f32, y: f32, rise: f32, ink: Color) !void {
    const len = @sqrt(3 * 3 + rise * rise);
    const width = 1.4 * c.scale;
    try c.scene.box(.{ -width / 2, -width / 2, len * c.scale + width, width }, width / 2, ink);
    c.scene.transformLast(.{ 3 / len, -rise / len, x * c.scale }, .{ rise / len, 3 / len, y * c.scale });
}
fn cadence(c: *C, track: Rect, fill: Rect, cx: f32, thumb: f32, depth: f32, ultra: f32, rt: Vendor, secondary: Color, phase: f32, active: bool, opacity: f32) !void {
    const clip = if (ultra > 0.5) track else fill;
    if (clip.w <= track.h + 2) return;
    const edge = if (ultra > 0.5) track.right() - 2 else cx - thumb / 2 - 2;
    const anchor = unit((edge - (track.x + 22)) / 16);
    const start = track.x + 6 + anchor * 15;
    const light = mix(secondary, white, 0.72);
    const cy = track.y + track.h / 2;
    const ax = track.x + 10.5;
    try c.scene.pushClip(c.pixels(clip), track.h * c.scale / 2);
    defer c.scene.popClip() catch unreachable;
    if (anchor > 0.05) {
        const a = anchor * opacity;
        if (rt == .codex) {
            const ink = alpha(light, a * (0.72 + 0.24 * depth));
            try promptLine(c, ax - 3.5, cy - 2.8, 2.8, ink);
            try promptLine(c, ax - 3.5, cy + 2.8, -2.8, ink);
            const pulse: f32 = if (active) 0.65 + 0.35 * @sin(phase * 6) else 0.85;
            try c.box(rect(ax + 0.8, cy + 2, 3.6, 1.25), 0.5, alpha(white, a * (0.72 + 0.24 * depth) * pulse));
        } else {
            const slug = if (rt == .agy) "antigravity" else @tagName(rt);
            const base: f32 = switch (rt) {
                .claude => 0.48,
                .agy => 0.52,
                else => 0.56,
            };
            const dy: f32 = if (rt == .agy and active) @sin(phase * 4) * 0.65 else 0;
            try brand(c, slug, ax, cy + dy, 8.5, alpha(light, a * (base + 0.30 * depth)), if (rt == .claude and active) phase * 32 else 0);
        }
    }
    const span = edge - start;
    if (span <= 12) return;
    const sweep = @mod(phase * 0.55, 1);
    const width = @max(28, span * 0.42);
    const band_x = start - width * 0.35 + sweep * (span + width * 0.70);
    const strength = (0.14 + 0.14 * depth + 0.10 * ultra) * @as(f32, if (active) 1 else 0.55);
    try gradient(c, rect(band_x, track.y, width, track.h), 0, .{ alpha(light, 0), alpha(light, strength), alpha(light, 0) }, 0.5, opacity, false);
    const count: usize = @intFromFloat(@min(24, @floor(span / 7.5)));
    for (0..count) |i| {
        const x = start + 4 + num(i) * 7.5;
        if (x > edge - 5) break;
        const u = num(i) / @max(1, num(count) - 1);
        const crest = unit(1 - @abs(u - sweep) * 3.2);
        const h = 3.2 + depth * 2.6 + crest * (1.8 + ultra * 1.4);
        const a = (0.14 + 0.24 * depth + 0.34 * crest) * @min(unit((x - start) / 10), unit((edge - x) / 10));
        try c.box(rect(x - 0.75, cy - h / 2, 1.5, h), 0.75, alpha(light, a * opacity));
    }
}

pub fn tactileEffortSlider(c: *C, id: u64, r: Rect, opts: EffortSliderOptions) !EffortSliderResult {
    return slider(c, id, r, opts, &.{});
}
fn tickId(id: u64, i: usize) u64 {
    return ui.childId(id, i);
}
fn stepLabel(levels: []const []const u8, labels: []const []const u8, i: usize) []const u8 {
    return if (i < labels.len) labels[i] else if (i < levels.len) levels[i] else "";
}

/// Center labels on the detents. Share crowded gaps proportionally so a long
/// translation can use the spare space beside a shorter neighbor.
fn tickRects(c: *C, row: Rect, inset: f32, levels: []const []const u8, labels: []const []const u8, px: f32, padding: f32, min_width: f32) ![]Rect {
    if (levels.len == 0 or row.isEmpty()) return &.{};
    const tiles = try c.temp().alloc(Rect, levels.len);
    const pad = @min(inset, row.w / 2);
    const step = (row.w - 2 * pad) / num(@max(1, levels.len - 1));
    for (tiles, 0..) |*tile, i| {
        const tx = if (levels.len == 1) row.x + row.w / 2 else row.x + pad + step * num(i);
        const m = try c.text.measure(stepLabel(levels, labels, i), .{ .px = px * c.scale, .weight = .medium }, 0);
        const width = @min(row.w, @max(min_width, @ceil(m.width / c.scale) + 2 * padding));
        tile.* = rect(std.math.clamp(tx - width / 2, row.x, row.right() - width), row.y, width, row.h);
    }
    for (tiles[1..], 1..) |*next, i| {
        const prev = &tiles[i - 1];
        if (prev.right() <= next.x) continue;
        const tx = row.x + pad + num(i) * step;
        const prev_tx = tx - step;
        const prev_extent = prev.right() - prev_tx;
        const next_extent = tx - next.x;
        const split = prev_tx + step * prev_extent / @max(1, prev_extent + next_extent);
        prev.w = @max(0, split - prev.x);
        if (i > 1) {
            prev.w = 2 * @max(0, @min(prev_tx - prev.x, split - prev_tx));
            prev.x = prev_tx - prev.w / 2;
        }
        const end = next.right();
        next.x = split;
        next.w = @max(0, end - split);
        if (i + 1 < tiles.len) {
            next.w = 2 * @max(0, @min(tx - split, end - tx));
            next.x = tx - next.w / 2;
        }
    }
    return tiles;
}

fn naturalTicks(c: *C, row: Rect, levels: []const []const u8, labels: []const []const u8) ![]Rect {
    const tiles = try c.temp().alloc(Rect, levels.len);
    var total: f32 = 0;
    for (tiles, 0..) |*tile, i| {
        const m = try c.text.measure(stepLabel(levels, labels, i), .{ .px = 11 * c.scale, .weight = numericWeight(480) }, 0);
        tile.* = rect(0, row.y, @ceil(m.width / c.scale) + 8, row.h);
        total += tile.w;
    }
    const shrink = @min(1, row.w / total);
    const gap = @max(0, row.w - total) / num(tiles.len - 1);
    var x = row.x;
    for (tiles) |*tile| {
        tile.x = x;
        tile.w *= shrink;
        x = tile.right() + gap;
    }
    return tiles;
}

const SliderInput = struct { index: usize, raw: f32, hit: ui.Interaction };

fn sliderInput(c: *C, id: u64, r: Rect, o: EffortSliderOptions, ticks: []const Rect, min_x: f32, span: f32, s: *EffortSliderState) !SliderInput {
    const last = o.levels.len - 1;
    const hit = try c.control(id, r, !o.disabled and last != 0);
    for (ticks, 0..) |tile, i| try c.region(tickId(id, i), tile, !o.disabled, if (o.disabled) .forbidden else .pointer);
    var index = @min(last, o.current_index);
    const now = c.now;
    if (!o.disabled) for (c.events.items) |ev| {
        if (ev.target != id) {
            if (ev.clicked or (ev.input == .key and (ev.input.key.code == .enter or ev.input.key.code == .space))) {
                for (0..ticks.len) |i| if (ev.target == tickId(id, i)) {
                    index = i;
                    _ = c.layout.setFocus(id);
                    break;
                };
            }
            continue;
        }
        switch (ev.input) {
            .down, .move, .up => |at| {
                if (ev.input == .move and !ev.dragging) continue;
                index = @intFromFloat(@round(unit((at.x - min_x) / span) * num(last)));
                if (ev.input == .move and s.last_x != null and now > s.last_move)
                    s.drag_stretch = @min(0.14, @abs(at.x - s.last_x.?) / @as(f32, @floatCast(now - s.last_move)) / 2400);
                s.last_x = at.x;
                s.last_move = now;
            },
            .key => |key| {
                if (key.mods.alt or key.mods.shift or key.mods.ctrl or key.mods.super) continue;
                index = switch (key.code) {
                    .left, .down, .page_down => index -| 1,
                    .right, .up, .page_up => @min(last, index + 1),
                    .home => 0,
                    .end => last,
                    else => index,
                };
            },
            else => {},
        }
    };
    if (!hit.pressed) {
        s.last_x = null;
        s.drag_stretch = 0;
    }
    return .{ .index = index, .raw = if (s.last_x) |x| unit((x - min_x) / span) * num(last) else num(index), .hit = hit };
}

fn slider(c: *C, id: u64, r: Rect, o: EffortSliderOptions, ticks: []const Rect) !EffortSliderResult {
    const last = o.levels.len -| 1;
    const initial = @min(last, o.current_index);
    const height: f32 = if (o.compact) 18 else 20;
    const thumb = height - 4;
    if (last == 0 or r.w <= height + 6 or r.isEmpty()) return .{ .index = initial, .changed = false };
    const track = rect(r.x + 1, r.y + (r.h - height) / 2, r.w - 2, height);
    const min_x = track.x + height / 2;
    const span = track.w - height;
    const s = try stateFor(c, id, o.state);
    const input = try sliderInput(c, id, r, o, ticks, min_x, span, s);
    const index = input.index;
    const interaction = input.hit;
    const rt = vendor(o.runtime);
    const first = !s.initialized;
    const now = if (c.layer.motion_layer == .workbench) c.workbench_time else c.now;
    if (o.disabled or c.scheduler.reduce_motion) {
        s.switch_at = -2;
        s.burst_until = -1;
    } else if (!first and (s.index != index or s.last_vendor != rt)) {
        s.switch_at = now;
        s.burst_until = now + @as(f64, if (s.index != index) 1.8 else 0.64);
    }
    s.index = index;
    s.last_vendor = rt;
    s.initialized = true;
    const raw = input.raw;
    const delta = raw - @round(raw);
    const magnetic = @round(raw) + delta * (0.62 + 0.38 * 4 * delta * delta);
    const snapped = first or o.disabled;
    const pos = unit(advanceSpring(c, &s.position, magnetic / num(last), snapped));
    const ultra_stop = std.mem.eql(u8, o.levels[last], "ultra");
    const target_ultra = if (!ultra_stop) 0 else if (interaction.pressed) unit((raw - (num(last) - 0.72)) / 0.64) else flag(index == last);
    const ultra = tween(c, &s.ultra, target_ultra, 0.25, snapped);
    const hover = tween(c, &s.hover, flag(interaction.hovered or interaction.pressed), 0.18, snapped);
    const press = advanceSpring(c, &s.press, flag(interaction.pressed), snapped);
    const stretch = tween(c, &s.stretch, s.drag_stretch, 0.14, snapped);
    const moving = !o.disabled and !c.paused() and (s.position.active or s.press.active or s.hover.active or s.ultra.active or s.stretch.active);
    const depth = @max(pos, ultra);
    const rate = 0.24 + 0.18 * depth + 0.14 * ultra;
    var phase: f32 = 0.42;
    if (moving) {
        const dt = @min(c.dt, 0.05);
        s.wave_rate += (rate - s.wave_rate) * @min(1, dt * 7.5);
        s.wave_phase = @mod(s.wave_phase + dt * s.wave_rate, 1000);
        phase = @floatCast(s.wave_phase);
    } else s.wave_rate = rate;
    const p = c.palette;
    const cols = kubai.resolveThemeColors(p, .thinking);
    const ramp = activeDeepColors(p, cols, pos, ultra);
    const cx = min_x + span * pos;
    const cy = track.y + height / 2;
    const fill = rect(track.x, track.y, cx + height / 2 - track.x, height);
    const opacity: f32 = if (o.disabled) 0.55 else 1;
    const bg = if (p.dark) mix(p.surface, p.border, 0.28) else theme.mixSurface(p.surface_hover, p.border, 0.35);
    try c.box(track, height / 2, fade(bg, opacity));
    if (ultra > 0.01 and ultra < 0.99) {
        try gradient(c, fill, height / 2, ramp, 0.52, opacity, true);
        try gradient(c, track, height / 2, ramp, 0.50, opacity * ultra, true);
    } else try gradient(c, if (ultra > 0.5) track else fill, height / 2, ramp, 0.52, opacity, true);
    if (ultra <= 0.5) for (0..o.levels.len) |i| {
        const x = min_x + span * num(i) / num(last);
        if (x > cx + height / 2 + 2) try c.box(rect(x - 1.7, cy - 1.7, 3.4, 3.4), 1.7, alpha(p.text_subtle, 0.55 * opacity));
    };
    try cadence(c, track, fill, cx, thumb, depth, ultra, rt, cols.secondary, phase, moving, opacity);
    const elapsed = now - s.switch_at;
    const pulse: f32 = if (moving and elapsed >= 0 and elapsed < 0.34) @floatCast(@sin(elapsed / 0.34 * std.math.pi) * 0.10) else 0;
    const base = thumb * (1 + 0.03 * hover + 0.06 * press + pulse);
    const width = base * (1.42 + stretch * 0.3 + press * 0.36);
    const h = base * (1 + press * 0.2 - stretch * 0.10);
    const cap = centered(cx, cy, width, h);
    const lift = @max(press, stretch);
    const dx_ptr = c.pointer.x - cx;
    const dy_ptr = c.pointer.y - cy;
    const dl_ptr = @sqrt(dx_ptr * dx_ptr + dy_ptr * dy_ptr);
    const has_ptr = (interaction.hovered or interaction.pressed) and c.pointer.x >= 0 and dl_ptr > 1;
    const ef_light = try @import("liquid.zig").surfaceLight(c, ui.childId(id, 0xef01), cap, interaction.down, interaction.pressed, if (c.pointer.x >= 0) c.pointer else .{ .x = cx, .y = cy }, false);
    try @import("glass.zig").paintGlassThumb(c, cap, ramp[1], lift, 2 * pos - 1, opacity);
    try c.refraction.rail(c, cap, lift, opacity, .{
        .area = track,
        .fill = fill,
        .idle = bg,
        .active = ramp[1],
        .refract_ratio = 37.0 / 120.0,
        .frost_at_rest = 1.0,
        .cursor_dir = if (has_ptr) .{ dx_ptr / dl_ptr, dy_ptr / dl_ptr } else .{ 0.707, -0.707 },
        .cursor_mix = if (has_ptr) 0.85 else 0,
        .light = ef_light,
    });
    const emblem = thumb * 0.64 * (0.82 + 0.24 * pos + 0.06 * ultra + pulse * 0.9);
    const slug = switch (rt) {
        .codex => "openai",
        .agy => "gemini",
        else => @tagName(rt),
    };
    const rot: f32 = switch (rt) {
        .codex => pos * 180 + ultra * 60 + pulse * 45,
        .claude => pos * 60 + pulse * 30,
        else => 0,
    };
    try brand(c, slug, cx, cy, emblem, alpha(mix(ramp[1], ramp[2], 0.45), (0.76 + 0.24 * pos) * opacity), rot);
    if (interaction.focused and c.focus_visible) try c.border(track, height / 2, @splat(0), p.focus, 1);
    return .{ .index = index, .changed = index != initial };
}

pub fn effortControlHeight(show_desc: bool) f32 {
    return if (show_desc) 108 else 84;
}

// Persistent is an opt-in mode, not a detent beyond Ultra. Keep the original
// track geometry and keyboard range, and restore the last regular stop on exit.
pub fn modeHeight(levels: []const []const u8) f32 {
    return if (levels.len > 1 and std.mem.eql(u8, levels[levels.len - 1], "persistent")) 34 else 0;
}

// Keep this mode recognisable across presets and distinct from the regular
// effort gradient. The white thumb needs a saturated track even in dark mode.
const persistent_fill = [3]Color{ theme.hex(0x4868E6), theme.hex(0x8950E4), theme.hex(0xCE4CA8) };

pub fn persistentInk(p: theme.Palette) Color {
    if (theme.system_high_contrast) return p.text;
    return theme.hex(if (p.dark) 0xDEC9FF else 0x5E30A4);
}

const Mode = struct {
    count: usize,
    index: usize,
    active: bool = false,
    toggled: bool = false,

    fn finish(self: Mode, regular: EffortSliderResult) EffortSliderResult {
        if (self.active) return .{ .index = self.count, .changed = self.toggled };
        return .{ .index = regular.index, .changed = self.toggled or regular.changed };
    }
};

fn modeControl(c: *C, id: u64, area: Rect, o: anytype, fallback: usize) !Mode {
    if (modeHeight(o.levels) == 0) return .{ .count = o.levels.len, .index = o.current_index };
    const n = o.levels.len - 1;
    const s = try stateFor(c, id, o.state);
    const selected = o.current_index == n;
    const prior = if (s.initialized and s.index < n) s.index else @min(fallback, n - 1);
    const p = c.palette;
    const key = ui.childId(id, 0x70657273);
    const hit = try c.control(key, area, !o.disabled);
    const active = selected != hit.clicked;
    const t = std.math.clamp(try c.springWith(key, 0.2, 0.12, 0.0005, flag(active)), 0, 1);
    const ink = mix(p.text_muted, persistentInk(p), t);
    // The entire row is clickable, but only the switch and its label carry color.
    try c.divider(rect(area.x, area.y, area.w, 1));
    try c.icon(.infinity, rect(area.x + 2, area.y + (area.h - 16) * 0.5, 16, 16), ink);
    try c.labelWeight(rect(area.x + 24, area.y, @max(0, area.w - 64), area.h), o.mode_label, 12, .medium, ink, false);
    const track = rect(area.right() - 33, area.y + area.h / 2 - 9, 32, 18);
    const off = alpha(p.text_muted, 0.28);
    if (t == 0 or theme.system_high_contrast) {
        try c.box(track, 9, mix(off, p.text, t));
    } else {
        var fill = persistent_fill;
        for (&fill) |*stop| stop.* = mix(off, stop.*, t);
        try gradient(c, track, 9, fill, 0.36, 1, true);
    }
    const thumb = if (theme.system_high_contrast) mix(white, p.canvas, t) else white;
    try c.box(rect(track.x + 2.5 + 14 * t, track.y + 2.5, 13, 13), 6.5, thumb);
    if (hit.focused and c.focus_visible) try c.border(area, 7, @splat(0), p.focus, 1);
    return .{ .count = n, .index = if (selected) prior else o.current_index, .active = active, .toggled = hit.clicked };
}

fn label(o: EffortControlOptions, i: usize) []const u8 {
    return stepLabel(o.levels, o.labels, i);
}
pub fn effortSliderControl(c: *C, id: u64, r: Rect, o: EffortControlOptions) !EffortSliderResult {
    const track = rect(r.x, r.y + 28, r.w, if (o.compact) 26 else 28);
    const row = rect(r.x, track.bottom() + 8, r.w, 20);
    const toggle = rect(r.x, row.bottom() + 4, r.w, modeHeight(o.levels));
    const mode = try modeControl(c, id, toggle, o, 0);
    const levels = o.levels[0..mode.count];
    const ticks = if (levels.len >= 2) try naturalTicks(c, row, levels, o.labels) else &.{};
    const result = mode.finish(try slider(c, id, track, .{ .levels = levels, .labels = o.labels, .runtime = o.runtime, .current_index = mode.index, .state = o.state, .disabled = o.disabled or mode.active, .compact = o.compact }, ticks));
    const i = result.index;
    const level = if (i < o.levels.len) o.levels[i] else "";
    const p = c.palette;
    const ink = if (mode.active)
        persistentInk(p)
    else if (std.mem.eql(u8, level, "ultra"))
        theme.hex(if (p.dark) 0xf472b6 else 0xbe185d)
    else if (level.len == 0 or std.mem.eql(u8, level, "default"))
        p.text_muted
    else
        p.accent;
    try kubai.paintIcon(c, .brain, rect(r.x, r.y + 3, 14, 14), 0, .{ .primary = ink, .secondary = ink, .tint = alpha(ink, 0.13) }, 1, false);
    const badge_label = label(o, i);
    const metrics = try c.text.measure(badge_label, .{ .px = 11 * c.scale, .weight = .medium }, 0);
    const bw = @min(r.w / 2, metrics.width / c.scale + 16);
    try c.labelWeight(rect(r.x + 20, r.y, r.w - 26 - bw, 20), o.title, 12.5, .medium, p.text, false);
    if (badge_label.len > 0) {
        const badge = rect(r.right() - bw, r.y, bw, 20);
        try c.border(badge, 10, alpha(ink, 0.14), alpha(ink, 0.35), 1);
        try c.labelWeight(badge, badge_label, 11, .medium, ink, true);
    }
    for (ticks, 0..) |tile, j| {
        const tick = tickId(id, j);
        if (c.hovered == tick and !o.disabled and !mode.active) try c.box(tile, 5, p.surface_hover);
        if (c.layout.focused == tick and c.focus_visible) try c.border(tile, 5, @splat(0), p.focus, 1);
        try c.labelWeight(tile.inset(.symmetric(@min(4, tile.w / 2), 2)), label(o, j), 11, numericWeight(480), if (j == i) ink else p.text_subtle, true);
    }
    if (o.show_desc) {
        const top = toggle.bottom() + 4;
        try drawEffortDescription(c, rect(r.x, top, r.w, r.bottom() - top), if (i < o.descriptions.len) o.descriptions[i] else o.description);
    }
    return result;
}

pub fn drawEffortDescription(c: *C, r: Rect, description: []const u8) !void {
    if (r.isEmpty() or description.len == 0) return;
    var lines = try c.text.layoutLines(c.temp(), description, .{ .px = 11 * c.scale }, r.w * c.scale, .word, false);
    defer lines.deinit();
    if (lines.metrics.height > r.h * c.scale) return c.label(r, description, 11, c.palette.text_muted, false);
    try lines.emitGlyphs(c.scene, r.x * c.scale, r.y * c.scale + @max(0, (16 * c.scale - lines.line_height) / 2), c.palette.text_muted);
}

pub const FlowCapsuleOptions = struct {
    levels: []const []const u8,
    labels: []const []const u8 = &.{},
    runtime: []const u8,
    current_index: usize = 0,
    default_index: ?usize = null,
    default_label: []const u8 = "Effort default",
    mode_label: []const u8 = "Persistent mode",
    compact: bool = false,
    disabled: bool = false,
    state: ?*EffortSliderState = null,
};

pub fn flowCapsuleHeight(compact: bool) f32 {
    return if (compact) 26 + 2 + 20 else 34 + 2 + 24;
}

const ultra_transition = 0.24;

pub fn flowLevelInk(p: theme.Palette, is_ultra: bool) Color {
    if (theme.system_high_contrast) return p.text;
    // Keep the small secondary-accent label readable on translucent glass.
    return if (is_ultra) mix(p.accent2, p.text, 0.10) else p.accent;
}

// The composer gauge is a miniature version of the quick-config track.
const FlowColors = struct {
    track: Color,
    rim: Color,
    accent: Color,
    fill: [3]Color,

    fn init(p: theme.Palette, ultra: f32) FlowColors {
        const graphite = p.preset == .graphite;
        const from = if (graphite) theme.hex(if (p.dark) 0x6c7382 else 0x252830) else p.send_grad[0];
        const to = if (graphite) theme.hex(if (p.dark) 0xcfd5e0 else 0x5b6372) else p.send_grad[1];
        const recessed = if (p.dark) white else if (p.preset == .spring_missive) theme.hex(0x242a35) else theme.hex(0x221a52);
        return .{
            .track = alpha(recessed, if (p.dark) 0.095 else if (p.preset == .spring_missive) 0.085 else 0.075),
            .rim = alpha(recessed, if (p.dark) 0.12 else 0.10),
            .accent = if (graphite) theme.hex(if (p.dark) 0xd8dce4 else 0x23262d) else p.accent,
            .fill = .{
                mix(from, p.ultra_grad[0], ultra),
                mix(mix(from, to, 0.5), p.ultra_grad[1], ultra),
                mix(to, p.ultra_grad[2], ultra),
            },
        };
    }

    fn paintFill(colors: FlowColors, c: *C, fill: Rect) !void {
        try gradient(c, fill, fill.h / 2, colors.fill, 0.52, 1, true);
    }
};

pub fn paintFlowGauge(c: *C, id: u64, track: Rect, ratio: f32, is_ultra: bool) !void {
    const progress = try c.springWith(id, 0.26, 0.0, 0.002, ratio);
    const ultra = try c.tweenInteractive(id, flag(is_ultra), ultra_transition, .disclosureOpen);
    const colors = FlowColors.init(c.palette, ultra);
    try c.box(track, track.h / 2, colors.track);
    var fill = track;
    fill.w *= std.math.clamp(progress, 0.25, 1);
    try colors.paintFill(c, fill);
}

fn centered(cx: f32, cy: f32, width: f32, height: f32) Rect {
    return rect(cx - width / 2, cy - height / 2, width, height);
}

fn shadow(c: *C, bounds: Rect, dy: f32, blur: f32, ink: Color) !void {
    var offset = bounds;
    offset.y += dy;
    try c.scene.shadow(c.pixels(offset), bounds.h * c.scale / 2, ink, blur * 0.5 * c.scale, c.pixels(bounds), false);
}

fn flowPulse(c: *C, state: *EffortSliderState, active: bool) !f32 {
    if (!active or c.paused()) {
        state.pulse_start = null;
        return 0;
    }
    const start = state.pulse_start orelse c.now;
    state.pulse_start = start;
    const sample = @floor((c.now - start) * 24);
    c.scheduleWake(@max(0.001, start + (sample + 1) / 24 - c.now));
    return @floatCast(0.5 - 0.5 * @cos(sample / 24 * (2 * std.math.pi / 1.6)));
}

pub fn flowCapsuleSlider(c: *C, id: u64, r: Rect, opts: FlowCapsuleOptions) !EffortSliderResult {
    const h = modeHeight(opts.levels);
    if (h == 0) return flowTrack(c, id, r, opts);
    const mode = try modeControl(c, id, rect(r.x, r.bottom() - h, r.w, h), opts, opts.default_index orelse 0);
    var regular = opts;
    regular.levels = opts.levels[0..mode.count];
    regular.current_index = mode.index;
    regular.disabled = opts.disabled or mode.active;
    const first = c.scene.items.items.len;
    const clip = c.scene.clips.items.len;
    const result = try flowTrack(c, id, rect(r.x, r.y, r.w, @max(0, r.h - h)), regular);
    if (mode.active) c.scene.applyPoseAndOpacity(first, clip, 0, 0, 1, 1, 0, 0, 0.55);
    return mode.finish(result);
}

fn flowTrack(c: *C, id: u64, r: Rect, opts: FlowCapsuleOptions) !EffortSliderResult {
    const p = c.palette;
    const spec = @import("rich").ai_logo.agentSpec(opts.runtime, p.dark);
    const agent = theme.hex(spec.accent);
    const agent_fill = theme.hex(spec.accent2);
    const compact = opts.compact;
    const count = opts.levels.len;
    const initial = @min(opts.current_index, count -| 1);
    const unchanged = EffortSliderResult{ .index = initial, .changed = false };
    if (r.isEmpty() or r.intersect(c.layer.clip).isEmpty()) return unchanged;
    if (count == 0) {
        const h = @min(r.h, @as(f32, if (compact) 24 else 28));
        const pill = rect(r.x, r.y + (r.h - h) / 2, r.w, h);
        try c.border(pill, h / 2, alpha(agent_fill, if (p.dark) 0.12 else 0.08), alpha(agent_fill, if (p.dark) 0.28 else 0.22), 1);
        const m = try c.text.measure(opts.default_label, .{ .px = 12 * c.scale, .weight = .medium }, 0);
        const width = @min(r.w, @ceil(m.width / c.scale) + 12);
        const x = r.x + (r.w - width) / 2;
        try c.box(rect(x, pill.y + h / 2 - 3, 6, 6), 3, agent);
        try c.labelWeight(rect(x + 12, pill.y, width - 12, h), opts.default_label, 12, .medium, agent, false);
        return unchanged;
    }

    const rail = rect(r.x, r.y, r.w, if (compact) 26 else 34);
    const h: f32 = if (compact) 16 else 20;
    if (r.w <= h + 4) return unchanged;
    const rad = h / 2;
    const thumb: f32 = if (compact) 11 else 14;
    const cy = rail.y + rail.h / 2;
    const track = rect(r.x, cy - rad, r.w, h);
    const min_x = r.x + rad;
    const span = r.w - h;
    const row_h: f32 = if (compact) 20 else 24;
    const chip_h: f32 = if (compact) 18 else 20;
    const row = rect(r.x, rail.bottom() + 2 + (row_h - chip_h) / 2, r.w, chip_h);
    const font: f32 = if (count >= 6) (if (compact) @as(f32, 10) else 10.5) else if (compact) 11 else 11.5;
    const pad: f32 = if (count >= 6) (if (compact) @as(f32, 3.5) else 4) else if (compact) 5 else if (count == 5) 5.5 else 6.5;
    const ticks = try tickRects(c, row, rad, opts.levels, opts.labels, font, pad, 0);
    if (ticks.len > 1) {
        ticks[0].x = row.x;
        ticks[ticks.len - 1].x = row.right() - ticks[ticks.len - 1].w;
    }
    const s = try stateFor(c, id, opts.state);
    const input = try sliderInput(c, id, rail, .{ .levels = opts.levels, .runtime = opts.runtime, .current_index = initial, .disabled = opts.disabled }, ticks, min_x, span, s);
    const index = input.index;
    const is_ultra = std.mem.eql(u8, opts.levels[index], "ultra");
    const snap = !s.initialized or opts.disabled;
    const dragging = input.hit.pressed;
    const target = if (count == 1) 1 else input.raw / num(count - 1);
    const pos = unit(advanceSpring(c, &s.position, target, snap));
    const stretch = std.math.clamp(advanceSpring(c, &s.press, flag(dragging), snap), 0, 1.25);
    const hover = tween(c, &s.hover, flag(input.hit.hovered or dragging), 0.15, snap);
    const ultra = tween(c, &s.ultra, flag(is_ultra), ultra_transition, snap);
    const pulse = try flowPulse(c, s, is_ultra and !opts.disabled and (s.position.active or s.press.active or s.hover.active or s.ultra.active));
    s.initialized = true;
    s.index = index;

    const cx = min_x + span * pos;
    const fill = rect(track.x, track.y, cx + rad - track.x, h);
    const colors = FlowColors.init(p, ultra);
    try c.border(track, rad, colors.track, colors.rim, 1);
    if (!opts.disabled and (ultra > 0.3 or dragging))
        try shadow(c, fill, 0, 6, if (ultra > 0.3) alpha(p.ultra_grad[1], 0.30 + 0.10 * pulse) else alpha(colors.accent, 0.22));
    try colors.paintFill(c, fill);
    const hi_inset = @min(fill.w * 0.5, @max(@as(f32, 1), rad * 0.65));
    if (fill.w > hi_inset * 2 + 0.5) {
        try c.box(rect(fill.x + hi_inset, fill.y + 0.5, fill.w - hi_inset * 2, 1.2), 0.6, alpha(white, 0.24));
    }
    for (0..count) |i| {
        const tx = if (count == 1) cx else min_x + span * num(i) / num(count - 1);
        if (@abs(tx - cx) < thumb * 0.65) continue;
        const is_default = tx > cx and opts.default_index == i;
        const radius: f32 = if (tx < cx) (if (compact) @as(f32, 1.35) else 1.6) else if (is_default) (if (compact) @as(f32, 2.6) else 3.2) else if (compact) 1.45 else 1.75;
        const dot = centered(tx, cy, 2 * radius, 2 * radius);
        if (is_default) {
            try c.border(dot, radius, alpha(p.panel_opaque, 0.85), alpha(colors.accent, 0.75), 1.35);
        } else try c.box(dot, radius, if (tx < cx) alpha(white, 0.72) else if (p.dark) alpha(white, 0.25) else alpha(theme.hex(0x0f172a), 0.22));
    }
    const tw = thumb * (1.45 + stretch * 0.55);
    const th = thumb * (1 + stretch * 0.29);
    const inset = @min(track.w / 2, @max(1.5, (h - th) / 2) + tw / 2);
    const kx = std.math.clamp(cx, track.x + inset, track.right() - inset);
    const cap = centered(kx, cy, tw, th);
    if (hover > 0.01) try c.box(cap.outset(.all(1.5 * hover)), th / 2 + 1.5 * hover, alpha(white, 0.28 * hover));
    const dx_ptr = c.pointer.x - kx;
    const dy_ptr = c.pointer.y - cy;
    const dl_ptr = @sqrt(dx_ptr * dx_ptr + dy_ptr * dy_ptr);
    const has_ptr = (input.hit.hovered or dragging) and c.pointer.x >= 0 and dl_ptr > 1;
    const fl_light = try @import("liquid.zig").surfaceLight(c, ui.childId(id, 0xef02), cap, input.hit.down, dragging, if (c.pointer.x >= 0) c.pointer else .{ .x = kx, .y = cy }, false);
    try @import("glass.zig").paintGlassThumb(c, cap, agent_fill, if (dragging) 1 else @max(stretch, 0.28 * hover), (kx - track.x) * 2 / @max(1, track.w) - 1, 1);
    try c.refraction.rail(c, cap, stretch, 1, .{
        .area = track,
        .fill = fill,
        .idle = colors.track,
        .active = colors.fill[2],
        .refract_ratio = 37.0 / 120.0,
        .frost_at_rest = 1.0,
        .cursor_dir = if (has_ptr) .{ dx_ptr / dl_ptr, dy_ptr / dl_ptr } else .{ 0.707, -0.707 },
        .cursor_mix = if (has_ptr) 0.85 else 0,
        .light = fl_light,
    });
    const pip: f32 = if (compact) 3.2 else 4.2;
    const pw = pip + stretch * @as(f32, if (compact) 2 else 2.8);
    const ph = pip - stretch * @as(f32, if (compact) 0.6 else 0.8);
    try c.box(centered(kx, cy, pw, ph), ph / 2, if (ultra > 0.3) p.ultra_grad[1] else p.accent);
    if (input.hit.focused and c.focus_visible) try c.border(track, rad, @splat(0), p.focus, 1);
    if (dragging) {
        // Composite the floating pill above neighboring labels while respecting
        // the viewport of a scrolling settings sheet or card.
        const clip = c.layer.clip;
        try c.pushOverlay(null, false);
        defer c.popOverlay();
        try c.scene.pushClip(c.pixels(clip), 0);
        defer c.scene.popClip() catch unreachable;
        const name = stepLabel(opts.levels, opts.labels, index);
        const m = try c.text.measure(name, .{ .px = 11 * c.scale, .weight = .medium }, 0);
        const width = @min(r.w, @max(36, @ceil(m.width / c.scale) + 14));
        const tip = rect(std.math.clamp(kx - width / 2, r.x, r.right() - width), track.y - 23, width, 19);
        try shadow(c, tip, 2, 8, theme.rgba(0, 0, 0, 0.24));
        try c.box(tip, 9.5, if (is_ultra) p.accent2_fill else agent_fill);
        try c.labelWeight(tip, name, 11, .medium, white, true);
    }
    for (ticks, 0..) |tile, i| {
        const tick = tickId(id, i);
        const ink = if (is_ultra) p.accent2 else agent;
        const over = !opts.disabled and c.hovered == tick;
        const selected = index == i and !opts.disabled;
        if (selected) {
            try @import("glass.zig").paintGlassRowHighlight(c, tile, chip_h / 2, 1, 1);
        } else if (over) try c.box(tile, chip_h / 2, p.surface_hover);
        if (c.focus_visible and c.layout.focused == tick) try c.border(tile, chip_h / 2, @splat(0), p.focus, 1);
        try c.labelWeight(tile, stepLabel(opts.levels, opts.labels, i), font, numericWeight(480), if (selected) ink else if (over) p.text else p.text_muted, true);
    }
    return .{ .index = index, .changed = index != initial };
}

test "persistent mode keeps the whole row clear over hover and press" {
    const t = std.testing;
    const c = try C.init(t.allocator, null);
    defer c.deinit();
    c.scheduler.reduce_motion = true;
    const area = rect(10, 10, 260, 34);
    const key = ui.childId(42, 0x70657273);
    for ([_]usize{ 1, 2 }) |index| {
        const opts = EffortControlOptions{ .levels = &.{ "low", "high", "persistent" }, .runtime = "codex", .current_index = index };
        for ([_]bool{ false, true }) |pressed| {
            try c.beginFrame(300, 60, 1, c.now + 0.1);
            c.hovered = key;
            c.pressed = if (pressed) key else null;
            _ = try modeControl(c, 42, area, opts, 0);
            for (c.scene.items.items) |item| {
                // Only the hairline divider may span the row.
                try t.expect(item.i.rect[2] < area.w - 1 or item.i.rect[3] <= 1);
            }
            _ = try c.finishFrame(false);
        }
    }
}

test "persistent mode keeps its own colors, readable ink and a high contrast fallback" {
    const t = std.testing;
    const prior = theme.system_high_contrast;
    defer theme.system_high_contrast = prior;
    theme.system_high_contrast = false;
    const c = try C.init(t.allocator, null);
    defer c.deinit();
    c.scheduler.reduce_motion = true;
    const area = rect(10, 10, 260, 34);
    var opts = EffortControlOptions{ .levels = &.{ "low", "high", "persistent" }, .runtime = "codex", .current_index = 2 };
    for (std.enums.values(theme.Preset)) |preset| {
        for ([_]bool{ false, true }) |dark| {
            const p = theme.palette(preset, dark);
            c.palette = p;
            try c.beginFrame(300, 60, 1, c.now + 0.1);
            _ = try modeControl(c, 42, area, opts, 0);
            const stops = for (c.scene.items.items) |item| {
                if (item.i.rect[3] == 18 and item.stops_len == 3) break c.scene.stops.items[item.stops_start..][0..3];
            } else return error.MissingPersistentGradient;
            for (stops, persistent_fill) |stop, fill| {
                try t.expectEqual(fill, stop.color);
                try t.expect(theme.contrastRatio(white, fill) >= 3);
            }
            try t.expectEqual(@as(usize, 3), c.scene.stops.items.len);
            try t.expect(theme.contrastRatio(persistentInk(p), p.panel_opaque) >= 4.5);
            _ = try c.finishFrame(false);
        }
    }
    for ([_]bool{ true, false }) |high| {
        theme.system_high_contrast = high;
        opts.current_index = if (high) 2 else 1;
        c.palette = theme.palette(.nebula, true);
        try c.beginFrame(300, 60, 1, c.now + 0.1);
        _ = try modeControl(c, 42, area, opts, 0);
        try t.expectEqual(0, c.scene.stops.items.len);
        const items = c.scene.items.items;
        try t.expectEqual(if (high) c.palette.text else alpha(c.palette.text_muted, 0.28), items[items.len - 2].i.color);
        try t.expectEqual(if (high) c.palette.canvas else white, items[items.len - 1].i.color);
        _ = try c.finishFrame(false);
    }
}

test "persistent requires a separate click, restores the previous stop and settles" {
    const Fixture = struct {
        index: usize = 1,
        capsule: bool,
        fn view(c: *C, _: Rect) !void {
            const f: *@This() = @ptrCast(@alignCast(c.user_data.?));
            const levels = &.{ "low", "medium", "high", "xhigh", "max", "ultra", "persistent" };
            const labels = &.{ "低", "中", "高", "极高", "最大", "极致", "持续" };
            const result = if (f.capsule)
                try flowCapsuleSlider(c, 42, rect(10, 10, 270, flowCapsuleHeight(false) + modeHeight(levels)), .{ .runtime = "codex", .levels = levels, .labels = labels, .current_index = f.index })
            else
                try effortSliderControl(c, 42, rect(10, 10, 270, effortControlHeight(true) + modeHeight(levels)), .{ .runtime = "codex", .levels = levels, .labels = labels, .current_index = f.index });
            if (result.changed) f.index = result.index;
        }
    };
    for ([_]bool{ false, true }) |capsule| {
        const t = try @import("tester.zig").Tester.init(std.testing.allocator, 320, 180, false);
        defer t.deinit();
        var f = Fixture{ .capsule = capsule };
        t.setView(Fixture.view, &f);
        try t.frame();
        try t.click(275, if (capsule) 25 else 50);
        try t.advance(16);
        try std.testing.expectEqual(@as(usize, 5), f.index);
        const y: f32 = if (capsule) 87 else 115;
        try t.click(265, y);
        try t.advance(16);
        try std.testing.expectEqual(@as(usize, 6), f.index);
        for (0..75) |_| try t.advance(16);
        try std.testing.expect(!t.frameRequested() and t.ctx.next_wake_at == 0);
        try t.click(45, y);
        try t.advance(16);
        try std.testing.expectEqual(@as(usize, 5), f.index);
    }
}

test "stationary hovered and pressed effort controls settle with no pending frames or timers" {
    const Fixture = struct {
        state: EffortSliderState = .{},
        capsule: bool,
        fn view(c: *C, _: Rect) !void {
            const f: *@This() = @ptrCast(@alignCast(c.user_data.?));
            const levels = &.{ "low", "medium", "ultra" };
            if (f.capsule) {
                _ = try flowCapsuleSlider(c, 42, rect(10, 10, 260, 68), .{ .runtime = "codex", .levels = levels, .current_index = 2, .state = &f.state });
            } else {
                _ = try tactileEffortSlider(c, 42, rect(10, 10, 260, 34), .{ .runtime = "codex", .levels = levels, .current_index = 2, .state = &f.state });
            }
        }
    };
    for ([_]bool{ false, true }) |capsule| {
        const t = try @import("tester.zig").Tester.init(std.testing.allocator, 320, 120, false);
        defer t.deinit();
        var f = Fixture{ .capsule = capsule };
        t.setView(Fixture.view, &f);
        try t.frame();
        try t.moveMouse(100, 22);
        for (0..30) |_| try t.advance(16);
        try std.testing.expect(!t.frameRequested() and t.ctx.next_wake_at == 0);
        try t.mouseDown(240, 22);
        try t.advance(16);
        try std.testing.expect(f.state.position.active);
        for (0..100) |_| try t.advance(16);
        try std.testing.expect(!t.frameRequested() and t.ctx.next_wake_at == 0);
    }
}
