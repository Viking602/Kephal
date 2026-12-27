//! Native handoff overlay. The browser surface never moves during a transfer.
//! The return animation starts when the desktop receives the new ownership state.
const std = @import("std");
const ui = @import("ui");
const w = ui.widgets;
const C = w.UiContext;
const Rect = w.Rect;
const rect = w.rect;
const geom = @import("core").geometry;
const protocol = @import("app").protocol;
const Record = @import("rich").browser_shm.BrowserTabRecord;
const ws = @import("mod.zig");
const tr = ws.tr;
const theme = ui.theme;
const num = ui.scene.number;
const Str = []const u8;
const Uv = ui.scene.Rect;
const tau: f32 = 2 * std.math.pi;
const margin: f32 = 24;
const enter_s = 0.22;
const wave_s = 0.82;
const receipt_s = 2.4;
const fade_s = 0.18;

fn ease(t: f32) f32 {
    const u = 1 - std.math.clamp(t, 0, 1);
    return 1 - u * u * u;
}

fn same(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}

pub fn innerFrame(pane: Rect) Rect {
    return pane.inset(.{ .left = 4, .right = 4, .top = 1, .bottom = 6 });
}

// Small immutable R8 masks in the existing icon atlas. Move the sampling
// window along each edge, never upload a frame-sized texture or read the page.
const Masks = struct {
    const period = 128;
    const length = 2 * period + 1;
    const depth = 32;
    const wave_h = 96;
    edges: [4]Uv,
    crests: [2]Uv,
    pointer: Uv,

    // A filled, upright pointer remains legible over light or dark pages.
    const pointer_svg =
        \\<svg viewBox="0 0 24 24" xmlns="http://www.w3.org/2000/svg">
        \\  <path d="M11.2 11.8 Q11 10.3 12.3 11 L20 15.9 Q21.1 16.7 19.7 17.1 L16 17.7 L13.3 20.7 Q12.3 21.7 12.2 20.2 Z" fill="white"/>
        \\  <path d="M11.5 2.4 V4.5 M4.7 4.8 L6.2 6.3 M2 11 H4.2 M4.7 17 L6.2 15.5 M18.4 4.8 L16.9 6.3 M20.7 11 H18.5"
        \\        fill="none" stroke="white" stroke-width="2" stroke-linecap="round"/>
        \\</svg>
    ;

    fn init(c: *C) !Masks {
        var result: Masks = undefined;
        const pointer = try @import("rich").svg.rasterizeAlphaMask(c.temp(), pointer_svg, 48, 48);
        result.pointer = try c.text.cacheMask(48, pointer);
        const pixels = try c.temp().alloc(u8, length * depth);
        for (&result.edges, 0..) |*uv, side| {
            const horizontal = side % 2 == 0;
            for (0..length) |i| {
                const t = tau * num(i) / period;
                const glow = 0.55 + 0.39 * @cos(t) + 0.06 * @cos(2 * t + 0.4);
                for (0..depth) |j| {
                    const d = num(j) / (depth - 1);
                    const falloff = @exp(-7.5 * d * d);
                    // UV coordinates remain increasing on all four sides.
                    const along = if (side >= 2) length - 1 - i else i;
                    const across = if (side == 1 or side == 2) depth - 1 - j else j;
                    const index = if (horizontal) across * length + along else along * depth + across;
                    pixels[index] = @intFromFloat(255 * glow * falloff);
                }
            }
            uv.* = try c.text.cacheMaskRect(if (horizontal) length else depth, if (horizontal) depth else length, pixels[0 .. depth * length]);
        }
        // Twin crests share the same falloff as the rim. Each one is only
        // depth texels across and fully transparent at either end.
        for (&result.crests, 0..) |*uv, side| {
            for (0..wave_h) |j| {
                const v = num(j) / (wave_h - 1) - 0.34;
                const peak = @exp(-88 * v * v);
                const wake = @exp(-23 * (v - 0.12) * (v - 0.12));
                for (0..depth) |i| {
                    const x = num(i) / (depth - 1);
                    const d = x - 0.12 * peak;
                    const ink = (0.72 * peak + 0.28 * wake) * @exp(-9 * d * d);
                    pixels[j * depth + (if (side == 0) i else depth - 1 - i)] = @intFromFloat(255 * ink);
                }
            }
            uv.* = try c.text.cacheMaskRect(depth, wave_h, pixels[0 .. depth * wave_h]);
        }
        return result;
    }

    fn rim(self: *const Masks, c: *C, r: Rect, span: f32, phase: f32, alpha: f32) !void {
        const extent = @min(span, @min(r.w, r.h) * 0.44);
        const strips = [_]Rect{
            rect(r.x, r.y, r.w, extent),
            rect(r.right() - extent, r.y, extent, r.h),
            rect(r.x, r.bottom() - extent, r.w, extent),
            rect(r.x, r.y, extent, r.h),
        };
        const amount = theme.withAlpha(theme.hex(0x0986ff), alpha);
        var travel: f32 = -phase;
        for (strips, self.edges, 0..) |strip, mask, i| {
            const axis = i % 2;
            const len = (if (axis == 0) r.w else r.h) / (r.w + r.h);
            var uv = mask;
            // Sample inside the first and last texel, away from other glyphs.
            uv[0] += 0.5;
            uv[1] += 0.5;
            uv[2] -= 0.5;
            uv[3] -= 0.5;
            const offset = @mod(if (i < 2) travel else -travel - len, 1.0);
            uv[axis] += offset * period;
            uv[axis + 2] = uv[axis] + len * period;
            try c.scene.maskQuad(c.pixels(strip), uv, amount);
            travel += len;
        }
    }

    fn sweep(self: *const Masks, c: *C, r: Rect, span: f32, t: f32) !void {
        // The return glint climbs the two inner edges. Keep the tab strip
        // and the middle of the page untouched even during the transition.
        const band = @min(260, r.h * 0.42);
        const y = r.bottom() - (r.h + band) * (t * t * (3 - 2 * t));
        const fade = ease(t * 5) * ease((1 - t) * 5);
        for (self.crests, 0..) |crest, side| {
            const x = if (side == 0) r.x else r.right() - span;
            const q = rect(x, y, span, band);
            try c.scene.maskQuad(c.pixels(q), crest, theme.rgba(80, 230, 255, fade * 0.94));
        }
    }
};

const Position = struct {
    x: f32 = 0.5,
    y: f32 = 1,

    fn place(pos: Position, area: Rect, width: f32, height: f32) Rect {
        const horiz = @max(0, area.w - width);
        const vert = @max(0, area.h - height);
        const pad_x = @min(12, horiz / 2);
        const pad_y = @min(margin, vert / 2);
        return rect(@round(area.x + pad_x + (horiz - 2 * pad_x) * pos.x), @round(area.y + pad_y + (vert - 2 * pad_y) * pos.y), width, height);
    }

    fn drag(pos: *Position, area: Rect, bar: Rect, p: geom.Vec2, grab: geom.Vec2) void {
        const dx = area.w - bar.w - 24;
        const dy = area.h - bar.h - 2 * margin;
        if (dx > 0) pos.x = std.math.clamp((p.x - grab.x - area.x - 12) / dx, 0, 1);
        if (dy > 0) pos.y = std.math.clamp((p.y - grab.y - area.y - margin) / dy, 0, 1);
    }
};

fn hasRun(runs: []const protocol.Run, owner: Str, id: Str) bool {
    if (owner.len == 0 or id.len == 0) return false;
    for (runs) |run| {
        if (same(run.ID, id) and same(run.ThreadID, owner))
            return same(run.State, "running") or same(run.State, "dispatching");
    }
    return false;
}

const Layout = struct {
    bar: Rect,
    title: Rect,
    primary: Rect,
    stop: Rect,
    icon: bool,

    fn init(area: Rect, pos: Position, title_width: f32, human: bool, stop: bool, zh: bool) Layout {
        const max_w = @max(0, area.w - @min(24, area.w * 0.07));
        const button_w: f32 = if (human) (if (zh) 101 else 118) else (if (zh) 46 else 80);
        const stop_w: f32 = if (stop) (if (zh) 72 else 81) else 0;
        const buttons = button_w + (if (stop) stop_w + 6 else 0);
        const min_label: f32 = if (zh) 96 else 118;
        const label = std.math.clamp(title_width, min_label, 215);
        const wrap = max_w < 46 + min_label + 16 + buttons;
        const icon = wrap or max_w >= 64 + min_label + 26 + buttons;
        const start: f32 = if (icon) 64 else 25;
        const width = @min(max_w, start + label + 18 + buttons + 10);
        const height: f32 = if (wrap) 105 else 63;
        const bar = pos.place(area, width, height);
        const group_w = if (wrap) width - 20 else buttons;
        const button_x = bar.right() - group_w - 10;
        const button_y = if (wrap) bar.bottom() - 44 else bar.y + 14;
        // Both modes keep the full stop label with 10 DIP of horizontal
        // padding. Only scale the group on exceptionally narrow views.
        const second = if (stop and group_w < buttons) stop_w * group_w / buttons else stop_w;
        return .{
            .bar = bar,
            .title = rect(bar.x + start, bar.y + 8, @max(0, (if (wrap) width - 12 else button_x - bar.x - 12) - start), 45),
            .primary = rect(button_x, button_y, group_w - second - (if (stop) @as(f32, 6) else 0), 35),
            .stop = rect(bar.right() - 10 - second, button_y, second, 35),
            .icon = icon,
        };
    }
};

pub const State = struct {
    masks: ?Masks = null,
    key: ?u64 = null,
    human: bool = false,
    since: f64 = 0,
    phase_at: f64 = 0,
    position: Position = .{},
    grab: ?geom.Vec2 = null,
    pinned: bool = false,
    solid: bool = false,
    sent_until: f64 = 0,
    // Multiple tabs in the task share the dock. Never hit a control that
    // was published for another tab, document or ownership epoch.
    target: u64 = 0,
    arm_at: f64 = 0,
    frame: u64 = 0,

    pub fn reset(self: *State) void {
        self.* = .{ .masks = self.masks };
    }

    fn drag(self: *State, c: *C, key: u64, area: Rect, box: Rect) void {
        for (c.events.items) |e| {
            if (e.target != key) continue;
            switch (e.input) {
                .down => |p| self.grab = .{ .x = p.x - box.x, .y = p.y - box.y },
                .move, .up => |p| if (self.grab) |offset| {
                    self.position.drag(area, box, p, offset);
                },
                else => {},
            }
        }
        if (c.pressed != key) self.grab = null;
    }

    fn effects(self: *State, c: *C, bounds: Rect, elapsed: f32, opacity: f32) !void {
        if (self.solid) {
            try c.border(bounds, 11, @splat(0), theme.withAlpha(theme.hex(0x248aff), opacity), if (theme.system_high_contrast) 3 else 2);
            return;
        }
        if (self.masks == null) self.masks = try Masks.init(c);
        const still = c.paused() or c.instant_transition;
        const phase: f32 = if (still or c.settled_run) 0 else @floatCast(@mod((c.now - self.phase_at) / 7.2, 1.0));
        const ramp = if (self.human) 0 else if (still) @as(f32, 1) else ease(elapsed / wave_s);
        // Four bounded strips. No full-pane dimming or color wash.
        const size = @min(21 + 14 * ramp, @min(bounds.w, bounds.h) * 0.08);
        try self.masks.?.rim(c, bounds, size, phase, opacity * (0.75 + ramp * 0.13));
        if (!still and !self.human and elapsed < wave_s) {
            try self.masks.?.sweep(c, bounds, size, elapsed / wave_s);
            c.requestFrameRate(.init(30, 60, 60));
        } else if (!still and !c.settled_run) c.animateSubtle();
    }

    pub fn paint(self: *State, c: *C, bounds: Rect, area: Rect, lang: ws.Language, tab: Record, runs: []const protocol.Run, threads: []const protocol.Thread, sink: ws.ActionSink) !void {
        if (area.w < 112 or area.h < 64 or (tab.handoff == null and tab.agent_control == null)) {
            self.reset();
            return;
        }
        const human = tab.handoff != null;
        const id = if (tab.handoff) |h| h.id else tab.agent_control.?.id;
        const run_id = if (tab.handoff) |h| h.run_id else tab.agent_control.?.run_id;
        const live = hasRun(runs, tab.thread_id, run_id);
        const key = std.hash.Wyhash.hash(std.hash.Wyhash.hash(0, tab.thread_id), id);
        const returned = self.key == key and self.human and !human;
        // An old receipt is useful to a reconnecting MCP client, but should
        // never re-open an ended run's overlay after a session switch.
        if (!human and !live and (run_id.len > 0 or self.key != key)) return self.reset();
        if (self.key != key or returned) {
            const keep_pos = returned or (human and tab.handoff.?.taken_over);
            if (!keep_pos) self.position = .{};
            self.key = key;
            self.human = human;
            self.since = c.now;
            self.grab = null;
            self.pinned = false;
            self.sent_until = 0;
            self.solid = theme.system_high_contrast or w.systemReducesTransparency() or c.palette.glass_level <= 0.005;
            if (!returned) self.phase_at = c.now;
        }
        const elapsed: f32 = @floatCast(@max(0, c.now - self.since));
        const transient = !human and !live;
        const still = c.paused() or c.instant_transition;
        if (transient and elapsed >= receipt_s) return self.reset();
        var opacity: f32 = 1;
        if (transient) {
            if (elapsed < receipt_s - fade_s) c.scheduleRefresh(receipt_s - fade_s - elapsed) else {
                opacity = if (still) 1 else ease((receipt_s - elapsed) / fade_s);
                c.scheduleRefresh(receipt_s - elapsed);
                if (!still) c.animate();
            }
        }
        const target = w.childId(w.childId(w.childId(key, tab.snapshot.tab_id), tab.snapshot.document), @intFromBool(human));
        if (target != self.target or c.serial > self.frame +| 1) {
            self.target = target;
            self.arm_at = c.now + 0.5;
            self.grab = null;
        }
        self.frame = c.serial;
        const ready_at = @max(self.arm_at, self.sent_until);
        const enabled = c.now >= ready_at;
        if (!enabled) c.scheduleRefresh(ready_at - c.now);

        const title = for (threads) |thread| {
            if (same(thread.ID, tab.thread_id) and thread.Title.len > 0) break thread.Title;
        } else tr(lang, "Browser task", "浏览器任务");
        const zh = lang == .zh_CN;
        const status = if (human) tr(lang, "You're in control", "你正在控制") else if (live) tr(lang, "Agent in control", "Agent 正在控制") else tr(lang, "Returned to agent", "已交还给 Agent");
        const title_width = (try c.text.measure(title, .{ .px = 16 * c.scale, .weight = .medium }, 0)).width / c.scale;
        const status_width = (try c.text.measure(status, .{ .px = 13.5 * c.scale, .weight = .semibold }, 0)).width / c.scale;
        const text_w = @ceil(@max(title_width, status_width));
        const grip = w.childId(key, 1);
        const can_stop = live or (human and run_id.len == 0);
        var layout = Layout.init(area, self.position, text_w, human, can_stop, zh);
        self.drag(c, grip, area, layout.bar);
        layout = Layout.init(area, self.position, text_w, human, can_stop, zh);

        // The rim is decorative. Only the dock and its expanded instruction
        // participate in hit testing, so native page widgets remain usable.
        const open = if (!still and human) ease(elapsed / enter_s) else @as(f32, 1);
        if (open < 1) c.animate();
        try self.effects(c, bounds, elapsed, opacity * open);
        const first = c.scene.items.items.len;
        const clip = c.scene.clips.items.len;
        const bar = layout.bar;
        const q = c.pixels(bar);
        const radius: f32 = 20;
        const tint = if (human) theme.rgb(22, 23, 25) else theme.rgb(14, 24, 36);
        const solid_hud = self.solid or c.palette.glass_level <= 0.005 or theme.system_high_contrast;
        if (!self.solid) {
            try c.scene.shadow(c.pixels(rect(bar.x, bar.y + 11, bar.w, bar.h)), radius * c.scale, theme.rgba(0, 0, 0, 0.28), 23 * c.scale, q, false);
            try c.scene.shadow(q, radius * c.scale, theme.rgba(0, 0, 0, 0.13), 4 * c.scale, q, false);
        }
        if (solid_hud) {
            try c.border(bar, radius, theme.withAlpha(tint, 1), theme.rgba(255, 255, 255, if (theme.system_high_contrast) 0.95 else 0.16), 1);
        } else {
            var dark_pal = c.palette;
            dark_pal.dark = true;
            const fill = theme.withAlpha(tint, theme.glassTint(if (human) 0.58 else 0.66, c.palette.glass_level));
            var lens = theme.regularGlass(dark_pal, @min(q[2], q[3]), c.scale, fill, 0.50, @splat(0));
            const raw_blur = theme.glassBlur(9.0, c.palette.glass_level) * c.scale;
            lens.blur = if (raw_blur <= 0.35 * c.scale) 0 else if (c.palette.glass_level <= 0.75) @max(@as(f32, 8.0), raw_blur) else raw_blur;
            ui.glass.shapeLens(&lens, radius, c.scale, 1.72);
            try c.scene.backdropGlassLens(q, radius * c.scale, lens);
            try ui.glass.paintDarkFrostedLiquidRim(c, bar, radius, true);
        }
        const old_wheel = c.layer.wheel;
        c.layer.wheel = null;
        defer c.layer.wheel = old_wheel;
        try c.region(grip, bar, false, if (self.grab != null) .grabbing else .grab);
        for (0..2) |i| try c.box(rect(bar.x + 8 + num(i) * 4, bar.y + 26, 2, 11), 1, theme.rgba(255, 255, 255, if (c.hovered == grip) 0.85 else 0.36));
        if (layout.icon) {
            const icon = rect(bar.x + 26, bar.y + 20, 24, 24);
            if (self.masks) |masks| {
                try c.scene.maskQuad(c.pixels(icon), masks.pointer, @splat(1));
            } else try c.icon(.mouse_pointer_click, icon, @splat(1));
        }
        const label = layout.title;
        try c.labelWeight(rect(label.x, label.y, label.w, 21), title, 16, .medium, @splat(1), false);
        try c.labelWeight(rect(label.x, label.y + 23, label.w, 20), status, 13.5, .semibold, if (theme.system_high_contrast) theme.hex(0xccedff) else theme.hex(0x79bdff), false);
        const action_label = if (human) tr(lang, "Return to agent", "交还给 Agent") else tr(lang, "Take over", "接管");
        const primary = try action(c, w.childId(target, 2), layout.primary, action_label, enabled, false);
        const end_key = w.childId(target, 3);
        const stop = can_stop and try action(c, end_key, layout.stop, tr(lang, "End task", "终止任务"), enabled, true);
        if (can_stop and enabled and c.hovered == w.childId(end_key, 1))
            try w.tooltip(c, layout.stop, tr(lang, "Stop browser actions and keep the conversation running", "仅停止浏览器操作，Agent 会话继续"));
        if (primary or stop) {
            self.sent_until = c.now + 0.75;
            const transfer = protocol.BrowserReturnControl{ .thread_id = tab.thread_id, .tab_id = tab.snapshot.tab_id, .handoff_id = id };
            if (stop) {
                sink.emit(.{ .browser_stop_task = transfer });
            } else if (human) {
                sink.emit(.{ .browser_return_control = transfer });
            } else {
                sink.emit(.{ .browser_take_control = transfer });
            }
            c.requestFrame();
        }
        if (tab.handoff) |h| {
            const instruction = if (h.reason.len > 0) h.reason else if (h.taken_over)
                tr(lang, "Return control when you're ready.", "处理完毕后，点击「交还给 Agent」。")
            else
                tr(lang, "You still control this restored tab.", "恢复的标签页仍由你控制。");
            try self.reason(c, area, layout, key, instruction, elapsed);
        } else if (title_width > label.w and c.hovered == grip) try w.tooltip(c, label, title);
        if (open < 1 or opacity < 1) {
            const vis = std.math.clamp(open * opacity, 0, 1);
            if (c.scheduler.reduce_motion) {
                c.scene.applyPoseAndOpacity(first, clip, 0, 0, 1, 1, 0, 0, vis);
            } else {
                const sc: f32 = 0.90 + 0.10 * vis;
                const dy: f32 = (1 - vis) * 5.0 * c.scale;
                c.scene.applyPoseAndOpacity(first, clip, 0, dy, sc, sc, (layout.bar.x + layout.bar.w * 0.5) * c.scale, layout.bar.bottom() * c.scale, vis);
            }
        }
    }

    fn reason(self: *State, c: *C, area: Rect, layout: Layout, key: u64, instruction: Str, elapsed: f32) !void {
        const show = try c.control(w.childId(key, 4), layout.title, true);
        if (show.clicked) self.pinned = !self.pinned;
        if (show.focused and c.focus_visible)
            try c.border(layout.title, 6, @splat(0), theme.hex(0x9fd4ff), 1);
        const preview_s: f32 = 4;
        const reveal = show.hovered or self.pinned or (show.focused and c.focus_visible);
        if (elapsed < preview_s) c.scheduleRefresh(preview_s - elapsed);
        if (!reveal and (elapsed >= preview_s or self.grab != null)) return;
        const bar = layout.bar;
        const width = @min(386, area.w - 16);
        const col = width - 26;
        var lines = try c.text.wrapLines(c.temp(), instruction, .{ .px = 13 * c.scale }, col * c.scale, .word, false);
        defer lines.deinit();
        const above = bar.y - area.y;
        const below = area.bottom() - bar.bottom();
        const height = @min(@max(above, below) - 14, lines.metrics.height / c.scale + 18);
        if (height < 30) return;
        const box_w = @min(width, @ceil(lines.metrics.width / c.scale) + 26);
        const x = std.math.clamp(bar.x + (bar.w - box_w) / 2, area.x + 8, area.right() - box_w - 8);
        const box = rect(x, if (above >= below) bar.y - height - 8 else bar.bottom() + 8, box_w, height);
        const note = try c.control(w.childId(key, 5), box, true);
        if (note.clicked) self.pinned = false;
        if (self.solid or c.palette.glass_level <= 0.005 or theme.system_high_contrast) {
            const bg = theme.rgba(27, 28, 31, if (self.solid or theme.system_high_contrast) 1 else 0.93);
            try c.border(box, 13, bg, theme.rgba(255, 255, 255, if (theme.system_high_contrast) 0.95 else 0.22), 1);
        } else {
            const bq = c.pixels(box);
            var sh = bq;
            sh[1] += 6 * c.scale;
            try c.scene.shadow(sh, 13 * c.scale, theme.rgba(0, 0, 0, 0.28), 14 * c.scale, bq, false);
            var dark_pal = c.palette;
            dark_pal.dark = true;
            const fill = theme.withAlpha(theme.rgb(27, 28, 31), theme.glassTint(0.68, c.palette.glass_level));
            var lens = theme.regularGlass(dark_pal, @min(bq[2], bq[3]), c.scale, fill, 0.46, @splat(0));
            const raw_blur = theme.glassBlur(8.0, c.palette.glass_level) * c.scale;
            lens.blur = if (raw_blur <= 0.35 * c.scale) 0 else if (c.palette.glass_level <= 0.75) @max(@as(f32, 8.0), raw_blur) else raw_blur;
            ui.glass.shapeLens(&lens, 13, c.scale, 1.70);
            try c.scene.backdropGlassLens(bq, 13 * c.scale, lens);
            try ui.glass.paintDarkFrostedLiquidRim(c, box, 13, false);
        }
        try c.scene.pushClip(c.pixels(box.inset(.symmetric(6, 4))), 6 * c.scale);
        defer c.scene.popClip() catch unreachable;
        try lines.emitGlyphs(c.scene, (box.x + 13) * c.scale, (box.y + 9) * c.scale, @splat(1));
    }
};

fn action(c: *C, key: u64, box: Rect, title: Str, enabled: bool, destructive: bool) !bool {
    const hit = try c.control(w.childId(key, @intFromBool(enabled)), box, enabled);
    const press = try w.ButtonPress.begin(c, w.childId(key, @intFromBool(enabled)), hit);
    const fg = if (destructive) theme.hex(0xff907a) else theme.hex(0xffffff);
    const base = theme.rgba(0, 0, 0, if (hit.pressed) 0.32 else 0.17);
    const hover = if (destructive) theme.rgba(132, 29, 12, 0.52) else theme.rgba(255, 255, 255, 0.14);
    const outline = if ((hit.focused and c.focus_visible) or theme.system_high_contrast) theme.hex(0xbbdeff) else theme.rgba(0, 0, 0, 0);
    try c.border(box, 11, theme.mix(base, hover, press.hover), outline, 1.5);
    try c.labelWeight(box, title, 13, .medium, theme.withAlpha(fg, if (enabled) 1 else 0.62), true);
    press.apply(c, box);
    return hit.clicked;
}

test "handoff layout gives End task its own full button on both sides of the transfer" {
    const t = std.testing;
    for ([_]bool{ true, false }) |zh| {
        for ([_]bool{ true, false }) |human| {
            for ([_]f32{ 252, 306, 360, 380, 490, 960 }) |width| {
                const page = rect(43, 142, width, 464);
                const layout = Layout.init(page, .{}, 820, human, true, zh);
                try t.expectEqual(@as(f32, if (zh) 72 else 81), layout.stop.w);
                try t.expectEqual(35, layout.stop.h);
                try t.expectEqual(10, layout.bar.right() - layout.stop.right());
                try t.expectApproxEqAbs(@as(f32, 6), layout.stop.x - layout.primary.right(), 0.001);
                try t.expect(layout.primary.w >= (if (zh) @as(f32, 46) else 80));
                try t.expect(layout.primary.y >= layout.title.bottom() or layout.primary.x >= layout.title.right());
                try t.expect(layout.bar.x > page.x and layout.bar.right() < page.right());
                try t.expectEqual(margin, page.bottom() - layout.bar.bottom());
                if (width == 252) try t.expect(layout.primary.y > layout.title.bottom());
            }
        }
    }
    const page = rect(0, 0, 490, 720);
    const human = Layout.init(page, .{}, 112, true, true, true);
    const agent = Layout.init(page, .{}, 112, false, true, true);
    try t.expectEqual(383, human.bar.w);
    try t.expectEqual(328, agent.bar.w);
    try t.expectEqual(101, human.primary.w);
    try t.expectEqual(46, agent.primary.w);
}

test "handoff blue light stays below tabs and outside the page center throughout a return" {
    const t = std.testing;
    const tester = try ui.tester.Tester.init(t.allocator, 490, 932, false);
    defer tester.deinit();
    const View = struct {
        state: State = .{},
        progress: f32 = 0,
        quads: usize = 0,

        fn draw(c: *C, r: Rect) !void {
            const self: *@This() = @ptrCast(@alignCast(c.user_data.?));
            const frame = innerFrame(r.inset(.{ .top = 42 }));
            try t.expect(frame.y >= 42 and frame.x > 0 and frame.bottom() < r.bottom() and frame.right() < r.right());
            const start = c.scene.items.items.len;
            try self.state.effects(c, frame, self.progress * wave_s, 1);
            const items = c.scene.items.items[start..];
            self.quads = items.len;
            for (items) |it| {
                const q = it.i.rect;
                try t.expect(q[2] <= 35 or q[3] <= 35);
                try t.expect(q[0] + q[2] <= frame.x + 35 or q[0] >= frame.right() - 35 or
                    q[1] + q[3] <= frame.y + 35 or q[1] >= frame.bottom() - 35);
            }
        }
    };
    var view = View{};
    tester.setView(View.draw, &view);
    try tester.frame();
    for (1..11) |i| {
        view.progress = num(i) / 10;
        try tester.advance(82);
        try t.expectEqual(@as(usize, if (i == 10) 4 else 6), view.quads);
    }
    tester.ctx.scheduler.reduce_motion = true;
    view.progress = 0.5;
    try tester.advance(16);
    try t.expectEqual(4, view.quads);
    try t.expect(!tester.frameRequested());
}
