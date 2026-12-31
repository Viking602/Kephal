//! Coordinates exposed to views are DIPs. Route native input against the last
//! presented hit tree, then beginFrame, paint the view, and finishFrame.
const std = @import("std");
const core = @import("core");
const draw = @import("scene.zig");
const fonts = @import("text.zig");
const selection_api = core.selection;
const icons = @import("icon_renderer.zig");
pub const theme = @import("theme.zig");
pub const platform = @import("platform");
pub const Rect = core.geometry.Rect;
pub const Point = core.geometry.Vec2;
pub const Color = theme.Color;
pub const FontWeight = fonts.FontWeight;
pub const LabelOptions = struct {
    px: f32 = 14,
    weight: FontWeight = .regular,
    mono: bool = false,
    tnum: bool = false,
    color: ?Color = null,
    align_x: enum { left, center, right } = .left,
    ellipsis: bool = true,
};
pub const View = *const fn (*UiContext, Rect) anyerror!void;
pub fn viewFn(comptime f: anytype) View {
    return struct {
        fn paint(c: *UiContext, r: Rect) anyerror!void {
            return f(c, r);
        }
    }.paint;
}
pub const Key = enum(u32) { backspace = 8, tab = 9, enter = 13, escape = 27, space = 32, page_up = 33, page_down = 34, end = 35, home = 36, left = 37, up = 38, right = 39, down = 40, delete = 46, a = 65, c = 67, v = 86, x = 88, y = 89, z = 90, context_menu = 93, f10 = 121, f12 = 123, _ };
pub const Mods = struct {
    ctrl: bool = false,
    shift: bool = false,
    alt: bool = false,
    super: bool = false,

    /// Primary command modifier: Cmd (`super`) or Ctrl on macOS, Ctrl on Windows/Linux.
    pub fn primary(self: Mods) bool {
        return if (@import("builtin").os.tag == .macos) self.super or self.ctrl else self.ctrl;
    }
};
pub const Input = union(enum) {
    move: Point,
    down: Point,
    up: Point,
    context: Point,
    leave,
    blur,
    scroll: struct { at: Point, dy: f32, source: core.virtual_list.ScrollInput = .wheel },
    end_trackpad: bool,
    key: struct { code: Key, mods: Mods = .{} },
    text: []const u8,
    preedit: struct { bytes: []const u8, caret: usize },
    commit: []const u8,
    cancel_ime,
};
pub const Routed = struct { input: Input, target: ?u64, clicked: bool = false, dragging: bool = false };
pub const Interaction = struct { clicked: bool = false, hovered: bool = false, pressed: bool = false, focused: bool = false, down: bool = false };
pub const Clipboard = struct {
    context: *anyopaque,
    read: *const fn (*anyopaque, std.mem.Allocator) anyerror![]u8,
    write: *const fn (*anyopaque, []const u8) anyerror!void,
};
const Region = struct { hit: core.layout.HitRegion, wheel: ?u64, track_pointer: bool = false, keep_selection: bool = false };
const FocusScope = struct { id: u64, opener: ?u64 };
pub const Layer = struct {
    scene: draw.Scene,
    regions: std.ArrayList(Region) = .empty,
    children: std.ArrayList(*Layer) = .empty,
    parent: ?*Layer = null,
    trap: ?u64 = null,
    initial_focus: ?u64 = null,
    modal: bool = false,
    topmost: bool = false,
    interactive: bool = true,
    keep_selection: bool = false,
    opacity: f32 = 1,
    offset_x: f32 = 0,
    offset_y: f32 = 0,
    scale_x: f32 = 1,
    scale_y: f32 = 1,
    pivot_x: f32 = 0,
    pivot_y: f32 = 0,
    motion_layer: core.motion.Layer = .workbench,
    clip: Rect,
    // A translucent overlay may need more of the layer painted than is interactive.
    hit_clip: ?Rect = null,
    wheel: ?u64 = null,

    pub fn hitClip(l: *const Layer) Rect {
        return if (l.hit_clip) |r| l.clip.intersect(r) else l.clip;
    }
};
pub const RectAnim = struct {
    initialized: bool = false,
    from: Rect = .{},
    to: Rect = .{},
    velocity: Rect = .{},
    rise: f32 = 0,
    rise_v: f32 = 0,
    clear: f32 = 0,
    clear_v: f32 = 0,
    flex_x: f32 = 0,
    flex_vx: f32 = 0,
    flex_y: f32 = 0,
    flex_vy: f32 = 0,
    prev_vx: f32 = 0,
    prev_vy: f32 = 0,
    was_moving: bool = false,
    start: f64 = 0,
    lead_dur: f64 = 0.18,
    alpha: core.motion.Tween = core.motion.Tween.init(0, 0, 0, .easeOut),
    was_active: bool = false,
    last_key: u64 = 0,
};
pub const SmoothScroll = struct {
    target_y: f64 = 0,
    velocity: f64 = 0,
    motion: enum { idle, wheel, touch } = .idle,
    touch_hold: f64 = 0,
    last_now: f64 = 0,
    last_scroll: f32 = 0,
    seen: u64 = 0,
    initialized: bool = false,

    pub const touch_hold_duration: f64 = 0.12;
    const wheel_omega: f64 = 26.0;
    const wheel_kick: f64 = 0.45;

    pub const Options = struct {
        hit_rect: ?Rect = null,
        keyboard_page: ?f32 = null,
        keyboard_line: f32 = 40,
        instant: bool = false,
    };

    pub const StepResult = struct {
        active: bool = false,
        changed: bool = false,
        had_wheel: bool = false,
        had_trackpad: bool = false,
        snapped: f32 = 0,
        scroll_px: i32 = 0,
    };

    pub fn reset(self: *SmoothScroll, val: f32) void {
        self.target_y = val;
        self.velocity = 0;
        self.motion = .idle;
        self.touch_hold = 0;
        self.last_scroll = val;
        self.initialized = true;
    }

    pub fn step(self: *SmoothScroll, c: *UiContext, id: u64, scroll: *f32, max_scroll_opt: ?f32) bool {
        return self.stepOpts(c, id, scroll, max_scroll_opt, .{}).active;
    }

    pub fn stepOpts(self: *SmoothScroll, c: *UiContext, id: u64, scroll: *f32, max_scroll_opt: ?f32, options: Options) StepResult {
        self.seen = c.serial;
        const limit: f64 = if (max_scroll_opt) |m| @max(0, @as(f64, m)) else std.math.inf(f64);
        const prev_scroll = scroll.*;
        if (!self.initialized or @abs(scroll.* - self.last_scroll) > 0.01) {
            self.target_y = @min(limit, @max(0, @as(f64, scroll.*)));
            self.velocity = 0;
            self.motion = .idle;
            self.touch_hold = 0;
            self.initialized = true;
        } else {
            self.target_y = @min(limit, @max(0, self.target_y));
        }
        const prev_now = self.last_now;
        self.last_now = c.now;
        const wall_dt: f64 = if (prev_now > 0 and c.now > prev_now) c.now - prev_now else c.dt;

        var had_wheel = false;
        var had_trackpad = false;
        var trackpad_moved = false;
        var cur: f64 = @min(limit, @max(0, @as(f64, scroll.*)));
        for (c.events.items) |ev| {
            switch (ev.input) {
                .scroll => |sc| {
                    const matched = if (options.hit_rect) |hr| hr.contains(sc.at) else ev.target == id;
                    if (!matched) continue;
                    if (!std.math.isFinite(sc.dy) or sc.dy == 0) continue;
                    const dy: f64 = sc.dy;
                    if (sc.source == .trackpad or c.scheduler.reduce_motion or options.instant) {
                        const before = cur;
                        cur = std.math.clamp(cur + dy, 0, limit);
                        self.target_y = cur;
                        if (sc.source == .trackpad) had_trackpad = true else had_wheel = true;
                        if (!c.scheduler.reduce_motion) {
                            const moved = cur - before;
                            if (@abs(moved) > 0.001) {
                                trackpad_moved = true;
                                self.velocity = moved / @max(0.004, wall_dt);
                                self.motion = .touch;
                                self.touch_hold = touch_hold_duration;
                            }
                        } else {
                            self.velocity = 0;
                            self.motion = .idle;
                            self.touch_hold = 0;
                        }
                    } else {
                        had_wheel = true;
                        const was_wheel = self.motion == .wheel;
                        const base = if (was_wheel) self.target_y else cur;
                        self.target_y = std.math.clamp(base + dy, 0, limit);
                        const diff = self.target_y - cur;
                        if (@abs(diff) < 0.01) {
                            cur = self.target_y;
                            self.velocity = 0;
                            self.motion = .idle;
                        } else {
                            const max_v = wheel_omega * @abs(diff);
                            const min_v = wheel_kick * max_v;
                            const kept = if (was_wheel and diff * self.velocity > 0) @abs(self.velocity) else 0;
                            const mag = std.math.clamp(@max(kept, min_v), 0, max_v);
                            self.velocity = if (diff > 0) mag else -mag;
                            self.motion = .wheel;
                        }
                    }
                },
                .end_trackpad => {
                    if (ev.target == id or (options.hit_rect != null and self.motion == .touch)) {
                        self.touch_hold = 0;
                        if (self.motion == .touch) {
                            self.motion = .idle;
                            self.velocity = 0;
                        }
                    }
                },
                .key => |k| if (options.keyboard_page) |page| if (ev.target == id) {
                    const next_opt: ?f64 = switch (k.code) {
                        .down => cur + options.keyboard_line,
                        .up => cur - options.keyboard_line,
                        .page_down => cur + page,
                        .page_up => cur - page,
                        .home => 0,
                        .end => if (std.math.isFinite(limit)) limit else null,
                        else => null,
                    };
                    if (next_opt) |next| {
                        cur = std.math.clamp(next, 0, limit);
                        self.target_y = cur;
                        self.velocity = 0;
                        self.motion = .idle;
                        self.touch_hold = 0;
                    }
                },
                else => {},
            }
        }

        if (c.scheduler.reduce_motion) {
            if (self.motion == .wheel) cur = std.math.clamp(self.target_y, 0, limit);
            self.motion = .idle;
            self.velocity = 0;
            self.touch_hold = 0;
        } else if (!c.paused()) {
            const step_dt: f64 = if (had_wheel and self.motion == .wheel and c.dt < 0.001)
                0.5 / @as(f64, @floatFromInt(c.refreshRate()))
            else
                c.dt;
            if (self.motion == .wheel and step_dt > 0) {
                const dt = @min(step_dt, 0.1);
                const x0 = cur - self.target_y;
                const exp_val = @exp(-wheel_omega * dt);
                const c1 = x0;
                const c2 = self.velocity + wheel_omega * x0;
                const next_x = (c1 + c2 * dt) * exp_val;
                const next_v = (c2 - wheel_omega * (c1 + c2 * dt)) * exp_val;
                if (@abs(next_x) < 0.15 and @abs(next_v) < 2.0) {
                    cur = self.target_y;
                    self.velocity = 0;
                    self.motion = .idle;
                } else {
                    cur = std.math.clamp(self.target_y + next_x, 0, limit);
                    self.velocity = next_v;
                }
            } else if (self.motion == .touch and step_dt > 0) {
                self.touch_hold = @max(0, self.touch_hold - step_dt);
                if (self.touch_hold <= 0) {
                    self.motion = .idle;
                    self.velocity = 0;
                }
            }
        }

        if (self.motion == .wheel) {
            const vel = @abs(self.velocity);
            const gap = @abs(self.target_y - cur);
            const eff = @max(vel, gap * 10.0);
            c.animateVelocity(if (had_wheel and eff >= 20) @max(eff, 950.0) else eff);
        } else if (trackpad_moved or (self.motion == .touch and self.touch_hold > 0)) {
            c.animateVelocity(@max(@abs(self.velocity), if (trackpad_moved) @as(f64, 950.0) else 240.0));
        }

        cur = std.math.clamp(cur, 0, limit);
        scroll.* = @floatCast(cur);
        self.last_scroll = scroll.*;
        const scale_f64: f64 = @max(1.0, @as(f64, c.scale));
        const scroll_px_f = @round(cur * scale_f64);
        const scroll_px: i32 = @intFromFloat(scroll_px_f);
        const snapped: f32 = @floatCast(scroll_px_f / scale_f64);
        const active = self.motion == .wheel or (self.motion == .touch and self.touch_hold > 0);
        return .{
            .active = active,
            .changed = @abs(scroll.* - prev_scroll) > 0.0001,
            .had_wheel = had_wheel,
            .had_trackpad = had_trackpad,
            .snapped = snapped,
            .scroll_px = scroll_px,
        };
    }
};
pub const Memory = struct {
    seen: u64,
    effort: ?*@import("effort_slider.zig").EffortSliderState = null,
    spring: ?core.motion.Spring = null,
    tween: ?core.motion.Tween = null,
    tween2: ?core.motion.Tween = null,
    rect_anim: ?RectAnim = null,
    index: usize = 0,
    first: usize = 0,
    scroll_x: f32 = 0,
    scalar: f32 = 0,
    stamp: f64 = 0,
    flag: bool = false,
    ctx_menu_open: bool = false,
    ctx_menu_x: f32 = 0,
    ctx_menu_y: f32 = 0,
    ctx_menu_opened_serial: u64 = 0,
    last_click_ms: u64 = 0,
    last_click_x: f32 = 0,
    last_click_y: f32 = 0,
    click_count: u8 = 0,
    caret_blink_origin: ?f64 = null,
    caret_focused: bool = false,
    caret_last: usize = 0,
    scrub_id: u64 = 0,
    scrub_grab_y: f32 = 0,
};
pub fn childId(parent: u64, index: usize) u64 {
    return std.hash.Wyhash.hash(parent, std.mem.asBytes(&index));
}
pub fn rect(x: f32, y: f32, w: f32, h: f32) Rect {
    return .{ .x = x, .y = y, .w = @max(0, w), .h = @max(0, h) };
}
pub const IslandEntry = struct {
    sig: u64 = 0,
    bounds: Rect = .{},
    scene_data: draw.IslandData = .{},
    regions: []Region = &.{},
    mem_ids: []u64 = &.{},
    scroll_ids: []u64 = &.{},
    fx_ids: []u64 = &.{},
    touched_serial: u64 = 0,

    fn deinit(self: *IslandEntry, a: std.mem.Allocator) void {
        self.scene_data.deinit(a);
        if (self.regions.len > 0) a.free(self.regions);
        if (self.mem_ids.len > 0) a.free(self.mem_ids);
        if (self.scroll_ids.len > 0) a.free(self.scroll_ids);
        if (self.fx_ids.len > 0) a.free(self.fx_ids);
        self.* = .{};
    }
};

pub const IslandRecorder = struct {
    active: bool = false,
    id: u64 = 0,
    sig: u64 = 0,
    bounds: Rect = .{},
    first_item: usize = 0,
    first_clip: usize = 0,
    first_stop: usize = 0,
    first_wave: usize = 0,
    outer_clip: usize = 0,
    first_region: usize = 0,
    children_len: usize = 0,
    sel_blocks_len: usize = 0,
    active_before: [2]bool = .{ false, false },
    scroll_before: [2]bool = .{ false, false },
    ambient_before: [2]bool = .{ false, false },
    rate_before: [2]core.motion.FrameRateRange = .{ .idle, .idle },
    wake_before: f64 = 0,
    animation_marks_before: u64 = 0,
    had_scroll_blit: bool = false,
    scroll_base_before: ?usize = null,
    ime_before: ?platform.ImeTarget = null,
};

pub const UiContext = struct {
    a: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    input_arena: std.heap.ArenaAllocator,
    palette: theme.Palette,
    text: fonts.Engine,
    icons: icons.IconAtlas,
    layout: core.layout.Engine,
    scheduler: core.motion.FrameScheduler,
    profiler: core.profiler.Profiler = .{},
    prof_text_shape_hits0: u32 = 0,
    prof_text_shape_misses0: u32 = 0,
    prof_text_layout_hits0: u32 = 0,
    prof_text_layout_misses0: u32 = 0,
    islands: std.AutoHashMapUnmanaged(u64, *IslandEntry) = .empty,
    island_recording: bool = false,
    island_image_pending: bool = false,
    animation_marks: u64 = 0,
    recording_mem_ids: std.ArrayList(u64) = .empty,
    recording_scroll_ids: std.ArrayList(u64) = .empty,
    recording_fx_ids: std.ArrayList(u64) = .empty,
    renderer: ?*draw.gpu.Renderer,
    refraction: @import("refraction.zig").Pass = .{},
    cache: draw.Cache,
    state: std.AutoHashMapUnmanaged(u64, Memory) = .empty,
    smooth_scrolls: std.AutoHashMapUnmanaged(u64, SmoothScroll) = .empty,
    liquid_fx: std.AutoHashMapUnmanaged(u64, @import("liquid.zig").FxSlot) = .empty,
    events: std.ArrayList(Routed) = .empty,
    wheels: std.ArrayList(?u64) = .empty,
    focus_stack: std.ArrayList(FocusScope) = .empty,
    pointer: Point = .{ .x = -1, .y = -1 },
    hovered: ?u64 = null,
    pressed: ?u64 = null,
    /// A focused editor with an open completion menu accepts unmodified Tab.
    completion_editor: ?u64 = null,
    focus_visible: bool = false,
    trackpad: ?u64 = null,
    hover_since: f64 = 0,
    hover_changed: bool = false,
    scene: *draw.Scene = undefined,
    root: *Layer = undefined,
    layer: *Layer = undefined,
    viewport: Rect = .{},
    scale: f32 = 1,
    dt: f64 = 0,
    now: f64 = 0,
    workbench_time: f64 = 0,
    serial: u64 = 0,
    requested: bool = true,
    active: [2]bool = .{ false, false },
    scroll: [2]bool = .{ false, false },
    ambient: [2]bool = .{ false, false },
    settled_run: bool = false,
    rate_demand: [2]core.motion.FrameRateRange = .{ .idle, .idle },
    next_wake_at: f64 = 0,
    pointer_tracks: std.ArrayList(bool) = .empty,
    keep_selections: std.ArrayList(bool) = .empty,
    instant_transition: bool = false,
    is_zh: bool = false,
    shift_down: bool = false,
    mods: Mods = .{},
    foremost_trap: ?*Layer = null,
    has_modal: bool = false,
    prev_has_modal: bool = false,
    caret_screen_rect: ?draw.Rect = null,
    ime_target: ?platform.ImeTarget = null,
    ime_hidden_caret: ?u64 = null,
    preedit_underlines: usize = 0,
    scroll_edge_fade: bool = false,
    wallpaper_visible: bool = false,
    wallpaper: @import("wallpaper.zig").Frame = .{},
    protection: [8]@import("wallpaper.zig").Protection = @splat(.{}),
    modal_dimming: f32 = 0,
    user_data: ?*anyopaque = null,
    clipboard: ?Clipboard = null,
    selection: selection_api.Controller = .{},
    /// Borrowed until finishFrame. Available to hosts without a clipboard adapter.
    copy_request: ?[]const u8 = null,
    window: ?*platform.Window = null,

    pub fn init(a: std.mem.Allocator, renderer: ?*draw.gpu.Renderer) !*UiContext {
        const c = try a.create(UiContext);
        errdefer a.destroy(c);
        const root = try a.create(Layer);
        errdefer a.destroy(root);
        c.* = .{ .a = a, .arena = .init(a), .input_arena = .init(a), .text = try fonts.Engine.init(a), .icons = undefined, .layout = .init(a), .scheduler = .init(a), .palette = theme.palette(.spring_missive, true), .renderer = renderer, .cache = .{ .allocator = a } };
        c.root = root;
        root.* = .{ .scene = draw.Scene.init(a, 0, 0, c.palette.canvas), .clip = .{} };
        c.icons = .init(&c.text);
        return c;
    }
    pub fn deinit(c: *UiContext) void {
        if (c.renderer) |r| {
            c.refraction.reset();
            c.refraction.trim(r);
            for ([2]u64{ c.text.mask.handle, c.text.color.handle }) |handle| if (handle != 0) r.resources.drop(handle) catch {};
        }
        c.selection.deinit(c.a);
        c.icons.deinit();
        c.text.deinit();
        c.cache.deinit();
        c.layout.deinit();
        c.scheduler.deinit();
        var memories = c.state.valueIterator();
        while (memories.next()) |m| if (m.effort) |s| c.a.destroy(s);
        c.state.deinit(c.a);
        c.smooth_scrolls.deinit(c.a);
        c.liquid_fx.deinit(c.a);
        c.clearIslands();
        c.islands.deinit(c.a);
        c.recording_mem_ids.deinit(c.a);
        c.recording_scroll_ids.deinit(c.a);
        c.recording_fx_ids.deinit(c.a);
        c.pointer_tracks.deinit(c.a);
        c.keep_selections.deinit(c.a);
        c.wheels.deinit(c.a);
        c.focus_stack.deinit(c.a);
        c.root.scene.deinit();
        c.a.destroy(c.root);
        c.input_arena.deinit();
        c.arena.deinit();
        c.a.destroy(c);
    }
    pub fn temp(c: *UiContext) std.mem.Allocator {
        return c.arena.allocator();
    }
    pub fn requestFrame(c: *UiContext) void {
        c.requested = true;
    }
    pub fn refreshRate(c: *const UiContext) u32 {
        return @min(if (c.window) |w| @max(w.refreshRate(), 1) else 120, platform.max_frame_hz);
    }
    pub fn animationRateRange(c: *const UiContext) core.motion.FrameRateRange {
        if (!c.scheduler.window_visible) return .idle;
        const max_hz = c.refreshRate();
        var range: core.motion.FrameRateRange = .idle;
        // Cap only the visible background under a modal. Foreground motion
        // retains its own cadence and an idle layer never requests a frame.
        for ([_]core.motion.Layer{ .workbench, .overlay }) |layer| {
            if (!c.scheduler.isVisible(layer)) continue;
            const i = @backingInt(layer);
            var demand = c.rate_demand[i];
            if (c.active[i] or c.scheduler.layerRequested(layer))
                demand = demand.merge(core.motion.FrameRateRange.interactive(max_hz));
            if (c.scroll[i]) {
                const sc = @min(max_hz, platform.scroll_frame_hz);
                demand = demand.merge(core.motion.FrameRateRange.init(@min(sc, 60), sc, sc));
            }
            if (c.ambient[i])
                demand = demand.merge(core.motion.FrameRateRange.ambient(platform.ambient_frame_hz, max_hz));
            if (layer == .workbench and c.has_modal) demand = demand.clamp(30);
            range = range.merge(demand);
        }
        return range.clamp(max_hz);
    }
    pub fn animationRate(c: *const UiContext) u32 {
        return c.animationRateRange().preferred;
    }
    pub fn needsFrame(c: *const UiContext) bool {
        return c.requested or c.animationRate() != 0;
    }
    pub fn requestFrameRate(c: *UiContext, range: core.motion.FrameRateRange) void {
        c.animation_marks +%= 1;
        const slot = &c.rate_demand[@backingInt(c.layer.motion_layer)];
        slot.* = slot.merge(range);
    }
    pub fn animate(c: *UiContext) void {
        c.animation_marks +%= 1;
        c.active[@backingInt(c.layer.motion_layer)] = true;
    }
    /// Request continuous frames scaled dynamically to visual velocity (DIP/s) for ProMotion VRR.
    pub fn animateVelocity(c: *UiContext, speed_dip_per_s: f64) void {
        c.requestFrameRate(core.motion.FrameRateRange.forVelocity(speed_dip_per_s, c.refreshRate()));
    }
    /// Request continuous frames at the scroll inertia cadence (`scroll_frame_hz`, 120 Hz).
    pub fn animateScroll(c: *UiContext) void {
        c.animation_marks +%= 1;
        c.scroll[@backingInt(c.layer.motion_layer)] = true;
    }
    /// Request continuous frames at the lower ambient/streaming cadence (`ambient_frame_hz`)
    /// so text streaming, shimmers, and spinners stay smooth with ~1% GPU usage.
    pub fn animateAmbient(c: *UiContext) void {
        c.animation_marks +%= 1;
        c.ambient[@backingInt(c.layer.motion_layer)] = true;
    }
    /// Request continuous frames at a subtle 24 Hz cadence (evenly dividing 120 Hz ProMotion)
    /// for tiny breathing dots, sidebar spinners, and gentle status shimmers.
    pub fn animateSubtle(c: *UiContext) void {
        _ = c.requestIndicatorFrame();
    }
    /// Return whether the indicator should paint its moving pose. A waiting
    /// run needs only a one-second refresh, independent of keyboard focus.
    pub fn requestIndicatorFrame(c: *UiContext) bool {
        if (c.layer == c.root and c.settled_run) {
            c.scheduleRefresh(1);
            return false;
        }
        if (c.paused()) return false;
        c.requestFrameRate(core.motion.FrameRateRange.subtle(c.refreshRate()));
        return true;
    }
    /// Schedule a single future wake without spinning at monitor refresh rate.
    pub fn scheduleWake(c: *UiContext, delay_sec: f64) void {
        if (c.paused()) return;
        c.scheduleRefresh(delay_sec);
    }
    /// Data refresh deadlines are independent of the Reduce Motion setting.
    pub fn scheduleRefresh(c: *UiContext, delay_sec: f64) void {
        if (!c.scheduler.window_visible or !std.math.isFinite(delay_sec)) return;
        c.animation_marks +%= 1;
        const at = c.now + @max(0.001, delay_sec);
        if (c.next_wake_at == 0 or at < c.next_wake_at) c.next_wake_at = at;
    }
    pub fn paused(c: *UiContext) bool {
        return c.scheduler.isPaused(c.layer.motion_layer);
    }
    pub fn memory(c: *UiContext, id: u64) !*Memory {
        if (c.island_recording) try c.recording_mem_ids.append(c.a, id);
        if (c.state.getPtr(id)) |ptr| {
            ptr.seen = c.serial;
            return ptr;
        }
        const slot = try c.state.getOrPut(c.a, id);
        slot.value_ptr.* = .{ .seen = c.serial };
        return slot.value_ptr;
    }
    pub fn fx(c: *UiContext, id: u64, default: @import("liquid.zig").FxPayload) !*@import("liquid.zig").FxSlot {
        if (c.island_recording) try c.recording_fx_ids.append(c.a, id);
        if (c.liquid_fx.getPtr(id)) |ptr| {
            ptr.seen = c.serial;
            return ptr;
        }
        const slot = try c.liquid_fx.getOrPut(c.a, id);
        slot.value_ptr.* = .{ .seen = c.serial, .last_now = c.now, .payload = default };
        return slot.value_ptr;
    }
    pub fn fxGet(c: *UiContext, id: u64) ?*@import("liquid.zig").FxSlot {
        const ptr = c.liquid_fx.getPtr(id) orelse return null;
        if (c.island_recording) c.recording_fx_ids.append(c.a, id) catch {};
        ptr.seen = c.serial;
        return ptr;
    }
    pub fn removeFx(c: *UiContext, id: u64) void {
        _ = c.liquid_fx.remove(id);
    }
    /// Step a stateful smooth scroll controller stored in `UiContext` by widget `id`.
    /// Drives critically-damped wheel springs, 1:1 trackpad following, and ProMotion VRR cadence,
    /// parking cleanly to 0 Hz at rest or when hitting scroll limits.
    pub fn smoothScroll(c: *UiContext, id: u64, scroll: *f32, max_scroll_opt: ?f32, options: SmoothScroll.Options) !SmoothScroll.StepResult {
        if (c.island_recording) try c.recording_scroll_ids.append(c.a, id);
        const slot = try c.smooth_scrolls.getOrPut(c.a, id);
        if (!slot.found_existing) slot.value_ptr.* = .{};
        return slot.value_ptr.stepOpts(c, id, scroll, max_scroll_opt, options);
    }
    /// Hold smooth ProMotion VRR cadence across discrete or zoom scroll streams
    /// (e.g. terminal scrollback, DAG zoom, lightbox zoom) without spring lag,
    /// parking immediately to 0 Hz on `.end_trackpad` or after `touch_hold_duration`.
    pub fn holdScrollCadence(c: *UiContext, id: u64, moved: bool, had_trackpad: bool, ended: bool) !void {
        if (c.island_recording) try c.recording_scroll_ids.append(c.a, id);
        const slot = try c.smooth_scrolls.getOrPut(c.a, id);
        if (!slot.found_existing) slot.value_ptr.* = .{};
        const s = slot.value_ptr;
        s.seen = c.serial;
        if (ended or c.scheduler.reduce_motion) {
            s.motion = .idle;
            s.touch_hold = 0;
            s.velocity = 0;
            return;
        }
        if (moved) {
            s.motion = .touch;
            s.touch_hold = SmoothScroll.touch_hold_duration;
            c.animateVelocity(if (had_trackpad) 950.0 else 480.0);
        } else if (s.motion == .touch and s.touch_hold > 0) {
            if (!c.paused() and c.dt > 0) {
                s.touch_hold = @max(0, s.touch_hold - c.dt);
            }
            if (s.touch_hold > 0) {
                c.animateVelocity(240.0);
            } else {
                s.motion = .idle;
                s.velocity = 0;
            }
        }
    }
    /// Attach the single-texture ring-buffered GPU scroll cache (`Scene.scroll_blit`)
    /// to an already painted item range `[first_item, end_item)` clipped to `clip_r`.
    /// When `force_base` is true (e.g. Sidebar painted before Chat), takes ownership of `scroll_base`.
    pub fn attachScrollBlit(c: *UiContext, first_item: usize, end_item: usize, clip_r: Rect, scroll_y_px: i32, content_key: u64, force_base: bool) void {
        if (c.scene.scroll_blit != null or c.has_modal or end_item <= first_item) return;
        if (force_base) {
            c.scene.scroll_base = first_item;
        } else {
            if (c.scene.scroll_base == null) c.scene.scroll_base = first_item;
            if (first_item < c.scene.scroll_base.?) return;
        }
        const vis = clip_r.intersect(c.layer.clip);
        if (vis.isEmpty()) return;
        const q = c.pixels(vis);
        const sb_box = draw.Box{
            .left = @intFromFloat(@floor(q[0])),
            .top = @intFromFloat(@floor(q[1])),
            .right = @intFromFloat(@ceil(q[0] + q[2])),
            .bottom = @intFromFloat(@ceil(q[1] + q[3])),
        };
        if (sb_box.empty()) return;
        c.scene.scroll_blit = .{
            .first = first_item,
            .end = end_item,
            .rect = sb_box,
            .scroll_y_px = scroll_y_px,
            .content_key = content_key,
            .clip = c.scene.active_clip,
        };
    }
    /// Report an editable target even while the caret is in the off phase of a blink.
    pub fn setImeCaret(c: *UiContext, id: u64, q: draw.Rect, options: struct { password: bool = false, multiline: bool = false, read_only: bool = false }) void {
        c.caret_screen_rect = q;
        c.ime_target = if (options.read_only) null else .{
            .id = id,
            .caret = .{
                .x = @intFromFloat(q[0]),
                .y = @intFromFloat(q[1]),
                .w = @intFromFloat(@max(1, @ceil(q[2]))),
                .h = @intFromFloat(@max(1, @ceil(q[3]))),
            },
            .password = options.password,
            .multiline = options.multiline,
        };
    }

    /// Native text-caret blink cadence (530 ms visible / 530 ms hidden), matching terminal_view.
    /// Resets immediately to visible on focus gain, caret movement, or active input, and sleeps
    /// at 0 FPS between phase flips via `scheduleWake`.
    pub fn caretBlink(c: *UiContext, id: u64, focused: bool, caret: usize, active: bool, solid: bool) !bool {
        const m = try c.memory(id);
        if (!focused or !c.scheduler.window_focused) {
            m.caret_focused = false;
            m.caret_blink_origin = null;
            return false;
        }
        const reset = !m.caret_focused or active or m.caret_last != caret;
        m.caret_focused = true;
        m.caret_last = caret;
        if (solid or c.scheduler.reduce_motion) {
            m.caret_blink_origin = null;
            return !solid or c.ime_hidden_caret != id;
        }
        if (c.paused()) {
            m.caret_blink_origin = null;
            return false;
        }
        if (reset or m.caret_blink_origin == null or c.now < m.caret_blink_origin.?) {
            m.caret_blink_origin = c.now;
        }
        const period: f64 = 1.060;
        const half: f64 = 0.530;
        const phase = @mod(@max(0, c.now - m.caret_blink_origin.?), period);
        const lit = phase < half;
        c.scheduleWake(if (lit) half - phase else period - phase);
        return lit;
    }
    pub fn spring(c: *UiContext, id: u64, target: f64) !f32 {
        const m = try c.memory(id);
        if (m.spring == null) m.spring = .init(target);
        const s = &m.spring.?;
        const starting = !s.active;
        s.setTarget(target);
        if (c.scheduler.reduce_motion or c.instant_transition) s.snap() else if (!c.paused()) _ = s.step(c.transitionDelta(starting));
        if (s.active) c.animate();
        return @floatCast(s.value);
    }
    pub fn springWith(c: *UiContext, id: u64, duration_s: f64, bounce: f64, precision: f64, target: f64) !f32 {
        return c.springCore(id, duration_s, bounce, precision, target, false);
    }
    /// Spring paced at `ambient_frame_hz` (demand-driven for glides & secondary transitions).
    pub fn springAmbient(c: *UiContext, id: u64, duration_s: f64, bounce: f64, precision: f64, target: f64) !f32 {
        return c.springCore(id, duration_s, bounce, precision, target, true);
    }
    // At zero idle FPS, the first input frame's dt includes time spent at
    // rest. Give new transitions one frame of feedback, while in-flight ones
    // still catch up to elapsed time after a dropped frame.
    fn transitionDelta(c: *const UiContext, starting: bool) f64 {
        return if (starting) @min(c.dt, 1.0 / 60.0) else c.dt;
    }
    fn springCore(c: *UiContext, id: u64, duration_s: f64, bounce: f64, precision: f64, target: f64, ambient_only: bool) !f32 {
        const m = try c.memory(id);
        if (m.spring == null) m.spring = core.motion.Spring.fromDurationBounce(target, duration_s, bounce, precision);
        const s = &m.spring.?;
        const cfg = core.motion.Spring.fromDurationBounce(s.value, duration_s, bounce, precision);
        s.stiffness = cfg.stiffness;
        s.damping = cfg.damping;
        s.epsilon = cfg.epsilon;
        const starting = !s.active;
        s.setTarget(target);
        if (c.scheduler.reduce_motion or c.instant_transition) s.snap() else if (!c.paused()) _ = s.step(c.transitionDelta(starting));
        if (s.active) {
            if (ambient_only) {
                c.animateAmbient();
            } else {
                // Normalized 0..1 springs (small epsilon) represent ~120 DIP visual travel;
                // pixel springs carry DIP/s directly. Boost by remaining distance on frame 0
                // so motion starts immediately at high cadence and ramps smoothly down to settle.
                const unit_scale: f64 = if (s.epsilon <= 0.01) 120.0 else 1.0;
                const speed = @max(@abs(s.velocity), @abs(s.target - s.value) * 6.0) * unit_scale;
                c.animateVelocity(speed);
            }
        }
        return @floatCast(s.value);
    }
    /// Animated scalar tween (snaps under reduce_motion or instant_transition).
    pub fn tween(c: *UiContext, id: u64, target: f64, duration_s: f64, easing: core.motion.Easing) !f32 {
        return c.tweenOpts(id, target, duration_s, easing, false, false);
    }
    /// Interactive scalar tween running at full display cadence (e.g. click-driven disclosures).
    pub fn tweenInteractive(c: *UiContext, id: u64, target: f64, duration_s: f64, easing: core.motion.Easing) !f32 {
        return c.tweenOpts(id, target, duration_s, easing, false, true);
    }
    /// Non-motion opacity/color fade that remains gently animated even under reduce_motion.
    pub fn tweenFade(c: *UiContext, id: u64, target: f64, duration_s: f64, easing: core.motion.Easing) !f32 {
        return c.tweenOpts(id, target, duration_s, easing, true, false);
    }
    fn tweenOpts(c: *UiContext, id: u64, target: f64, duration_s: f64, easing: core.motion.Easing, allow_reduce_motion: bool, interactive: bool) !f32 {
        const m = try c.memory(id);
        if (m.tween == null) {
            m.tween = core.motion.Tween.init(target, target, 0, easing);
        }
        const tw = &m.tween.?;
        // Background fades reflect elapsed time even when a panel is hidden.
        const starting = interactive and !tw.active and tw.to != target;
        if (tw.to != target) {
            const snap_now = c.instant_transition or (c.scheduler.reduce_motion and !allow_reduce_motion);
            if (snap_now) {
                tw.* = core.motion.Tween.init(target, target, 0, easing);
            } else {
                const dur = if (c.scheduler.reduce_motion) @min(duration_s, 0.15) else duration_s;
                tw.retargetProportional(target, dur, 0.05, easing);
            }
        }
        const can_step = if (allow_reduce_motion)
            c.scheduler.isVisible(c.layer.motion_layer)
        else
            !c.paused();
        if (c.instant_transition or (c.scheduler.reduce_motion and !allow_reduce_motion)) {
            tw.snap();
        } else if (can_step) {
            _ = tw.step(c.transitionDelta(starting));
        }
        if (tw.active) {
            if (interactive) c.animate() else c.animateAmbient();
        }
        return @floatCast(tw.value);
    }
    const liquid = @import("liquid.zig");

    pub fn elasticPill(c: *UiContext, id: u64, target: Rect, horizontal: bool, max_squeeze: f32, keyboard: bool) !Rect {
        return (try liquid.travel(c, id, null, target, .{ .horizontal = horizontal, .squeeze = max_squeeze, .keyboard = keyboard })).bounds;
    }

    pub fn elasticPillFor(c: *UiContext, id: u64, key: u64, target: Rect, horizontal: bool, max_squeeze: f32, keyboard: bool) !Rect {
        return (try c.liquidPill(id, key, target, horizontal, max_squeeze, keyboard)).bounds;
    }

    pub fn liquidPill(c: *UiContext, id: u64, key: u64, target: Rect, horizontal: bool, max_squeeze: f32, keyboard: bool) !liquid.Pose {
        return liquid.travel(c, id, key, target, .{ .horizontal = horizontal, .squeeze = max_squeeze, .keyboard = keyboard });
    }

    /// Snappy sliding hover/focus highlight inside menus & pickers (70ms/55ms easeOutCubic + crisp alpha).
    pub fn slidingHighlight(c: *UiContext, id: u64, target: ?Rect, keyboard: bool) !struct { r: Rect, alpha: f32 } {
        const m = try c.memory(id);
        if (m.rect_anim == null) m.rect_anim = .{};
        const a = &m.rect_anim.?;
        const want_active = target != null;
        if (target) |tr| {
            if (!a.initialized or !a.was_active or c.scheduler.reduce_motion or c.instant_transition) {
                const first_init = !a.initialized;
                a.initialized = true;
                a.from = tr;
                a.to = tr;
                a.start = c.now - 10;
                if (first_init) {
                    a.alpha = core.motion.Tween.init(1, 1, 0, .easeOut);
                } else if (!a.was_active and a.alpha.value < 0.45 and !c.instant_transition) {
                    // Jump immediately to 45% opacity on fresh hover entry so feedback feels instantaneous.
                    a.alpha = core.motion.Tween.init(0.45, 1, 0.055, .easeOutCubic);
                }
            } else if (@abs(a.to.x - tr.x) > 0.5 or @abs(a.to.y - tr.y) > 0.5 or @abs(a.to.w - tr.w) > 0.5 or @abs(a.to.h - tr.h) > 0.5) {
                const dur = if (keyboard) @as(f64, 0.055) else 0.070;
                const prev_u = core.motion.Easing.sample(.easeOutCubic, std.math.clamp((c.now - a.start) / @max(0.01, a.lead_dur), 0, 1));
                const f_u: f32 = @floatCast(prev_u);
                a.from = rect(
                    std.math.lerp(a.from.x, a.to.x, f_u),
                    std.math.lerp(a.from.y, a.to.y, f_u),
                    std.math.lerp(a.from.w, a.to.w, f_u),
                    std.math.lerp(a.from.h, a.to.h, f_u),
                );
                a.to = tr;
                // Begin gliding aggressively on the triggering pointer frame (0ms latency) even when dt == 0.
                a.start = c.now - @min(dur * 0.28, 0.018);
                a.lead_dur = dur;
            }
        }
        const want_alpha: f64 = if (want_active) 1 else 0;
        if (a.alpha.to != want_alpha) {
            if (c.instant_transition) {
                a.alpha = core.motion.Tween.init(want_alpha, want_alpha, 0, .easeOut);
            } else {
                const dur: f64 = if (c.scheduler.reduce_motion) 0.10 else if (want_active) 0.055 else 0.065;
                a.alpha.retargetProportional(want_alpha, dur, 0.025, .easeOutCubic);
            }
        }
        if (!c.instant_transition and c.scheduler.isVisible(c.layer.motion_layer)) {
            _ = a.alpha.step(c.dt);
        } else {
            a.alpha.snap();
        }
        a.was_active = want_active;
        const move_p = std.math.clamp((c.now - a.start) / @max(0.01, a.lead_dur), 0, 1);
        const move_u: f32 = @floatCast(core.motion.Easing.sample(.easeOutCubic, move_p));
        const cur_r = if (move_p >= 1 or c.scheduler.reduce_motion or c.instant_transition) a.to else rect(
            std.math.lerp(a.from.x, a.to.x, move_u),
            std.math.lerp(a.from.y, a.to.y, move_u),
            std.math.lerp(a.from.w, a.to.w, move_u),
            std.math.lerp(a.from.h, a.to.h, move_u),
        );
        if ((move_p < 1 and !c.scheduler.reduce_motion and !c.instant_transition and !c.paused()) or a.alpha.active) c.animate();
        return .{ .r = cur_r, .alpha = @floatCast(a.alpha.value) };
    }
    /// Input is routed against the previous frame until composition finishes.
    pub fn hasModal(c: *const UiContext) bool {
        return c.has_modal or c.prev_has_modal;
    }
    pub fn hitIdAt(c: *const UiContext, x: f32, y: f32) ?u64 {
        return if (c.layout.hitTest(x, y)) |h| h.id else null;
    }
    fn hitIdBeneathTrap(c: *const UiContext, x: f32, y: f32, trap_id: u64) ?u64 {
        var trap_start: usize = std.math.maxInt(usize);
        var trap_end: usize = 0;
        for (c.layout.regions.items) |reg| {
            if (reg.id == trap_id) {
                trap_start = reg.document_index;
                trap_end = reg.subtree_end;
                break;
            }
        }
        var i = c.layout.regions.items.len;
        while (i > 0) {
            i -= 1;
            const reg = c.layout.regions.items[i];
            if (!reg.opaque_hit) continue;
            if (reg.document_index >= trap_start and reg.document_index < trap_end) continue;
            const vis = reg.rect.intersect(reg.clip);
            if (!vis.isEmpty() and vis.contains(.{ .x = x, .y = y })) return reg.id;
        }
        return null;
    }
    fn regionKeepsSelection(c: *const UiContext, p: Point) bool {
        const hit = c.layout.hitTest(p.x, p.y) orelse return false;
        return hit.document_index < c.keep_selections.items.len and c.keep_selections.items[hit.document_index];
    }
    fn pointAt(c: *UiContext, p: Point) ?u64 {
        c.pointer = p;
        const hit = c.hitIdAt(p.x, p.y);
        if (hit != c.hovered) c.hover_changed = true;
        c.hovered = hit;
        return hit;
    }
    fn changeFocus(c: *UiContext, id: ?u64) !void {
        const old = c.layout.focused;
        if (id) |i| {
            _ = c.layout.setFocus(i);
        } else if (c.layout.focus_trap == null) c.layout.focused = null;
        if (old != c.layout.focused and old != null) try c.events.append(c.input_arena.allocator(), .{ .input = .cancel_ime, .target = old });
    }
    /// Text payloads are copied before returning to a native event callback.
    pub fn feed(c: *UiContext, event: Input) !void {
        return c.feedTimed(event, @as(u64, @intFromFloat(@max(0, c.now) * 1000)) + 1);
    }
    fn feedTimed(c: *UiContext, event: Input, ms: u64) !void {
        if (event == .move) {
            const at = event.move;
            if (std.meta.eql(c.pointer, at)) return;
            const hit = c.layout.hitTest(at.x, at.y);
            const id = if (hit) |v| v.id else null;
            const tracks = if (hit) |v| v.document_index < c.pointer_tracks.items.len and c.pointer_tracks.items[v.document_index] else false;
            if (c.pointer.x >= 0 and c.pointer.y >= 0 and id == c.hovered and c.pressed == null and !c.selection.state.dragging and !tracks) {
                c.pointer = at;
                return;
            }
        }
        c.requestFrame();
        const a = c.input_arena.allocator();
        var e = Routed{ .input = event, .target = c.layout.focused };
        switch (event) {
            .context => |p| {
                e.target = c.pointAt(p);
                if (!c.has_modal) if (c.layout.focus_trap) |trap_id| if (e.target == trap_id) {
                    try c.events.append(a, .{ .input = event, .target = trap_id });
                    e.target = c.hitIdBeneathTrap(p.x, p.y, trap_id);
                };
            },
            .move => |p| {
                _ = c.pointAt(p);
                if (c.selection.drag(p)) return;
                e.target = c.pressed orelse c.hovered;
                e.dragging = c.pressed != null;
            },
            .down => |p| {
                c.focus_visible = false;
                const keep_sel = c.regionKeepsSelection(p);
                e.target = c.pointAt(p);
                if (c.selection.press(e.target, p, ms, keep_sel)) {
                    c.pressed = null;
                    try c.changeFocus(null);
                    return;
                }
                c.pressed = e.target;
                try c.changeFocus(e.target);
            },
            .up => |p| {
                const under = c.pointAt(p);
                if (c.selection.state.dragging) {
                    c.selection.release(p);
                    return;
                }
                e.target = c.pressed;
                e.clicked = e.target != null and under == e.target;
                c.pressed = null;
            },
            .leave => {
                _ = c.pointAt(.{ .x = -1, .y = -1 });
            },
            .blur => {
                c.selection.state.pointerUp();
                if (c.pressed != null and c.pressed != e.target)
                    try c.events.append(a, .{ .input = .blur, .target = c.pressed });
                c.pressed = null;
                c.hovered = null;
                c.layout.focused = null;
            },
            .scroll => |v| {
                _ = c.pointAt(v.at);
                e.target = null;
                if (c.layout.hitTest(v.at.x, v.at.y)) |h| e.target = c.wheels.items[h.document_index];
                if (v.source == .trackpad) c.trackpad = e.target;
            },
            .end_trackpad => {
                e.target = c.trackpad;
                c.trackpad = null;
            },
            .key => |k| {
                c.focus_visible = true;
                if (k.code == .c and k.mods.primary() and !k.mods.alt and !c.isEditorTarget(e.target)) {
                    if (try c.selectedText(a)) |bytes| {
                        if (c.clipboard) |cb| cb.write(cb.context, bytes) catch {} else if (c.window) |win| win.clipboardWrite(bytes) catch {} else c.copy_request = bytes;
                        return;
                    }
                }
                if (k.code == .tab and (c.completion_editor == null or c.completion_editor != c.layout.focused or k.mods.shift or k.mods.ctrl or k.mods.alt or k.mods.super)) {
                    const old = c.layout.focused;
                    _ = c.layout.focusNext(k.mods.shift);
                    if (old != c.layout.focused) try c.events.append(a, .{ .input = .cancel_ime, .target = old });
                    e.target = c.layout.focused;
                }
            },
            .text => |s| e.input.text = try a.dupe(u8, s),
            .commit => |s| e.input.commit = try a.dupe(u8, s),
            .preedit => |p| e.input.preedit.bytes = try a.dupe(u8, p.bytes),
            .cancel_ime => {},
        }
        if (event == .move and !e.dragging and c.events.items.len > 0) {
            const last = &c.events.items[c.events.items.len - 1];
            if (last.input == .move and !last.dragging and last.target == e.target) {
                last.* = e;
                return;
            }
        }
        try c.events.append(a, e);
    }
    fn logical(c: *UiContext, p: platform.Point) Point {
        return .{ .x = draw.number(p.x) / c.scale, .y = draw.number(p.y) / c.scale };
    }
    pub fn platformEvent(c: *UiContext, event: platform.Event) !void {
        // A click or Tab may already have moved focus in the same Wayland
        // dispatch. The compositor will learn about the new field next frame.
        if (@import("builtin").os.tag == .linux) switch (event) {
            .ime_composition, .ime_commit, .ime_end => {
                if (c.ime_target) |t| {
                    if (t.id != c.layout.focused) return;
                }
                c.ime_hidden_caret = if (event == .ime_composition and event.ime_composition.hide_caret) c.layout.focused else null;
            },
            else => {},
        };
        return switch (event) {
            .pointer_move => |p| c.feed(.{ .move = c.logical(p) }),
            .pointer_down => |p| if (p.button == .left)
                c.feedTimed(.{ .down = c.logical(p.at) }, platform.tickMs()),
            .pointer_up => |p| switch (p.button) {
                .left => c.feed(.{ .up = c.logical(p.at) }),
                .right => c.feed(.{ .context = c.logical(p.at) }),
                else => {},
            },
            .pointer_leave => c.feed(.leave),
            .focus_change => |focused| if (!focused) {
                c.shift_down = false;
                c.mods = .{};
                try c.feed(.blur);
            },
            .scroll => |s| {
                const px_per_unit: f32 = if (s.precise) 40 else 120;
                if (s.dx != 0 or s.dy != 0) try c.feed(.{ .scroll = .{ .at = c.logical(s.at), .dy = -s.dy * px_per_unit, .source = if (s.precise) .trackpad else .wheel } });
                if (s.ended) try c.feed(.{ .end_trackpad = false });
            },
            .key_down => |k| {
                c.shift_down = k.shift;
                c.mods = .{ .ctrl = k.ctrl, .shift = k.shift, .alt = k.alt, .super = k.super };
                return c.feed(.{ .key = .{ .code = @fromBackingInt(@intCast(k.code)), .mods = c.mods } });
            },
            .key_up => |k| {
                c.shift_down = k.shift;
                c.mods = .{ .ctrl = k.ctrl, .shift = k.shift, .alt = k.alt, .super = k.super };
            },
            .ime_composition => |p| c.feed(.{ .preedit = .{ .bytes = p.text, .caret = p.caret } }),
            .ime_end => c.feed(.cancel_ime),
            .ime_commit => |s| c.feed(.{ .commit = s }),
            .text_input => |s| if (s.len != 1 or s[0] >= 32) c.feed(.{ .text = s }),
            else => {},
        };
    }
    /// Safely release frame-arena and input-arena backing memory when the window
    /// goes to the background. Detaches `selection` blocks before freeing `arena`,
    /// and never resets `input_arena` while `events` still references it.
    pub fn releaseFrameArenas(c: *UiContext) void {
        c.selection.detachFrame(c.a) catch c.selection.clear();
        c.copy_request = null;
        c.root.scene.deinit();
        c.root.* = .{ .scene = draw.Scene.init(c.a, 0, 0, c.palette.canvas), .clip = .{} };
        c.layer = c.root;
        c.scene = &c.root.scene;
        _ = c.arena.reset(.free_all);
        if (c.events.items.len == 0) {
            c.events = .empty;
            _ = c.input_arena.reset(.free_all);
        }
    }
    pub inline fn beginLap(c: *const UiContext) i64 {
        return if (c.profiler.enabled) platform.now() else 0;
    }
    pub inline fn endLap(c: *UiContext, phase: core.profiler.Phase, start_tick: i64) void {
        if (!c.profiler.enabled) return;
        c.profiler.addPhaseTicks(phase, platform.now() - start_tick);
    }
    pub fn clearIslands(c: *UiContext) void {
        var it = c.islands.valueIterator();
        while (it.next()) |entry_ptr| {
            entry_ptr.*.deinit(c.a);
            c.a.destroy(entry_ptr.*);
        }
        c.islands.clearRetainingCapacity();
    }
    fn islandFullSig(c: *const UiContext, bounds: Rect, user_sig: u64) u64 {
        var h = std.hash.Wyhash.init(0x151a4d01);
        const font_keys = c.text.fontKeys();
        const clip_key = c.scene.activeClipKey();
        const header = extern struct {
            user_sig: u64,
            clip_key: u64,
            scene_w: u32,
            scene_h: u32,
            bx: f32,
            by: f32,
            bw: f32,
            bh: f32,
            cx: f32,
            cy: f32,
            cw: f32,
            ch: f32,
            scale: f32,
            glass_level: f32,
            f0: u16,
            f1: u16,
            flags: u32,
        }{
            .user_sig = user_sig,
            .clip_key = clip_key,
            .scene_w = c.scene.width,
            .scene_h = c.scene.height,
            .bx = bounds.x,
            .by = bounds.y,
            .bw = bounds.w,
            .bh = bounds.h,
            .cx = c.layer.clip.x,
            .cy = c.layer.clip.y,
            .cw = c.layer.clip.w,
            .ch = c.layer.clip.h,
            .scale = c.scale,
            .glass_level = c.palette.glass_level,
            .f0 = font_keys[0],
            .f1 = font_keys[1],
            .flags = (@as(u32, @intFromBool(c.palette.dark)) << 0) |
                (@as(u32, @backingInt(c.palette.preset)) << 1) |
                (@as(u32, @intFromBool(c.is_zh)) << 8) |
                (@as(u32, @intFromBool(c.scheduler.reduce_motion)) << 9) |
                (@as(u32, @intFromBool(c.focus_visible)) << 10) |
                (@as(u32, @intFromBool(c.scheduler.window_focused)) << 11) |
                (@as(u32, @intFromBool(c.wallpaper_visible)) << 12) |
                (@as(u32, @intFromBool(c.instant_transition)) << 13) |
                (@as(u32, @intFromBool(theme.system_high_contrast)) << 14),
        };
        h.update(std.mem.asBytes(&header));
        if (c.wallpaper_visible) {
            h.update(std.mem.asBytes(&c.wallpaper.revision));
            h.update(std.mem.asBytes(&c.palette.wallpaper_clarity));
        }
        return h.final();
    }
    fn regionListContains(regions: []const Region, target: ?u64) bool {
        const id = target orelse return false;
        for (regions) |reg| if (reg.hit.id == id) return true;
        return false;
    }
    fn eventsTouchIsland(c: *const UiContext, bounds: Rect, regions: []const Region) bool {
        for (c.events.items) |ev| {
            if (regionListContains(regions, ev.target)) return true;
            switch (ev.input) {
                .move => |p| if (bounds.contains(p)) return true,
                .down => |p| if (bounds.contains(p)) return true,
                .up => |p| if (bounds.contains(p)) return true,
                .context => |p| if (bounds.contains(p)) return true,
                .scroll => |sc| if (bounds.contains(sc.at)) return true,
                .leave, .blur => return true,
                else => {},
            }
        }
        return false;
    }
    /// A replay skips the image cache lookup that normally pins a texture
    /// for this frame. Consult this only when eviction is actually needed.
    pub fn islandUsesTexture(c: *const UiContext, handle: u64) bool {
        var it = c.islands.valueIterator();
        while (it.next()) |slot| {
            const entry = slot.*;
            if (entry.touched_serial == c.serial and
                std.mem.indexOfScalar(u64, entry.scene_data.image_handles, handle) != null) return true;
        }
        return false;
    }

    /// Attempt to replay a cached stationary UI island without re-running layout,
    /// text shaping, or per-glyph scene hashing. Returns `true` on cache hit.
    pub fn tryReplayIsland(c: *UiContext, id: u64, bounds: Rect, user_sig: u64) !bool {
        if (c.island_recording or bounds.contains(c.pointer)) return false;
        const entry = c.islands.get(id) orelse return false;
        const full_sig = c.islandFullSig(bounds, user_sig);
        if (entry.sig != full_sig) return false;
        if (regionListContains(entry.regions, c.hovered) or
            regionListContains(entry.regions, c.pressed) or
            regionListContains(entry.regions, c.layout.focused) or
            regionListContains(entry.regions, c.trackpad))
            return false;
        if (c.eventsTouchIsland(bounds, entry.regions)) return false;
        for (entry.scene_data.image_handles) |handle| {
            const renderer = c.renderer orelse return false;
            if (!renderer.resources.textures.contains(handle)) return false;
        }
        try c.scene.replayIsland(c.a, &entry.scene_data);
        if (entry.regions.len > 0) try c.layer.regions.appendSlice(c.temp(), entry.regions);
        for (entry.mem_ids) |mid| if (c.state.getPtr(mid)) |m| {
            m.seen = c.serial;
        };
        for (entry.scroll_ids) |sid| if (c.smooth_scrolls.getPtr(sid)) |s| {
            s.seen = c.serial;
        };
        for (entry.fx_ids) |fid| if (c.liquid_fx.getPtr(fid)) |f| {
            f.seen = c.serial;
        };
        entry.touched_serial = c.serial;
        if (c.profiler.enabled) c.profiler.current_work.island_hits +|= 1;
        return true;
    }
    pub fn beginIslandRecord(c: *UiContext, id: u64, bounds: Rect, user_sig: u64) IslandRecorder {
        if (c.profiler.enabled) c.profiler.current_work.island_misses +|= 1;
        if (c.island_recording or bounds.contains(c.pointer) or c.events.items.len > 0) return .{};
        c.island_recording = true;
        c.island_image_pending = false;
        c.recording_mem_ids.clearRetainingCapacity();
        c.recording_scroll_ids.clearRetainingCapacity();
        c.recording_fx_ids.clearRetainingCapacity();
        return .{
            .active = true,
            .id = id,
            .sig = c.islandFullSig(bounds, user_sig),
            .bounds = bounds,
            .first_item = c.scene.items.items.len,
            .first_clip = c.scene.clips.items.len,
            .first_stop = c.scene.stops.items.len,
            .first_wave = c.scene.waves.items.len,
            .outer_clip = c.scene.active_clip,
            .first_region = c.layer.regions.items.len,
            .children_len = c.layer.children.items.len,
            .sel_blocks_len = c.selection.state.blocks.items.len,
            .active_before = c.active,
            .scroll_before = c.scroll,
            .ambient_before = c.ambient,
            .rate_before = c.rate_demand,
            .wake_before = c.next_wake_at,
            .animation_marks_before = c.animation_marks,
            .had_scroll_blit = c.scene.scroll_blit != null,
            .scroll_base_before = c.scene.scroll_base,
            .ime_before = c.ime_target,
        };
    }
    pub fn finishIslandRecord(c: *UiContext, rec: IslandRecorder) !void {
        if (!rec.active) return;
        c.island_recording = false;
        const dynamic =
            c.island_image_pending or c.animation_marks != rec.animation_marks_before or
            !std.meta.eql(c.active, rec.active_before) or
            !std.meta.eql(c.scroll, rec.scroll_before) or
            !std.meta.eql(c.ambient, rec.ambient_before) or
            !std.meta.eql(c.rate_demand, rec.rate_before) or
            c.next_wake_at != rec.wake_before or
            c.layer.children.items.len != rec.children_len or
            c.selection.state.blocks.items.len != rec.sel_blocks_len or
            (c.scene.scroll_blit != null) != rec.had_scroll_blit or
            c.scene.scroll_base != rec.scroll_base_before or
            !std.meta.eql(c.ime_target, rec.ime_before);
        if (dynamic) return;
        const new_regions = c.layer.regions.items[rec.first_region..];
        if (regionListContains(new_regions, c.hovered) or
            regionListContains(new_regions, c.pressed) or
            regionListContains(new_regions, c.layout.focused) or
            regionListContains(new_regions, c.trackpad))
            return;
        const captured = try c.scene.captureIsland(
            c.a,
            rec.first_item,
            rec.first_clip,
            rec.first_stop,
            rec.first_wave,
            rec.outer_clip,
        ) orelse return;
        const entry = try c.a.create(IslandEntry);
        entry.* = .{
            .sig = rec.sig,
            .bounds = rec.bounds,
            .scene_data = captured,
            .touched_serial = c.serial,
        };
        errdefer {
            entry.deinit(c.a);
            c.a.destroy(entry);
        }
        if (new_regions.len > 0) entry.regions = try c.a.dupe(Region, new_regions);
        if (c.recording_mem_ids.items.len > 0) entry.mem_ids = try c.a.dupe(u64, c.recording_mem_ids.items);
        if (c.recording_scroll_ids.items.len > 0) entry.scroll_ids = try c.a.dupe(u64, c.recording_scroll_ids.items);
        if (c.recording_fx_ids.items.len > 0) entry.fx_ids = try c.a.dupe(u64, c.recording_fx_ids.items);
        const slot = try c.islands.getOrPut(c.a, rec.id);
        if (slot.found_existing) {
            slot.value_ptr.*.deinit(c.a);
            c.a.destroy(slot.value_ptr.*);
        }
        slot.value_ptr.* = entry;
        try c.scene.registerCachedRun(c.a, rec.first_item, c.scene.items.items.len, &entry.scene_data);
    }

    pub fn paintPerfHud(c: *UiContext, viewport: Rect) !void {
        if (!c.profiler.enabled) return;
        const hz: f64 = @floatFromInt(c.refreshRate());
        const budget_us = 1_000_000.0 / @max(30.0, hz);
        const snap = c.profiler.snapshot(budget_us);
        const w_dip: f32 = 282;
        const h_dip: f32 = 234;
        const card = rect(@max(10, viewport.right() - w_dip - 14), viewport.y + 44, w_dip, h_dip);
        const bg = if (c.palette.dark) theme.rgba(14, 17, 24, 0.86) else theme.rgba(250, 251, 254, 0.90);
        const bd = if (c.palette.dark) theme.rgba(255, 255, 255, 0.14) else theme.rgba(15, 23, 42, 0.14);
        try c.border(card, 10, bg, bd, 1);

        const total = snap.phases[@backingInt(core.profiler.Phase.total)];
        const status_col = if (total.p95_us <= 8333.0)
            c.palette.ok_text
        else if (total.p95_us <= 16667.0)
            c.palette.wait_accent
        else
            c.palette.fail_accent;

        var buf: [160]u8 = undefined;
        var y = card.y + 8;
        const x = card.x + 10;
        const iw = card.w - 20;

        const hdr = std.fmt.bufPrint(&buf, "PERF HUD  {d:.0} FPS   GPU {d:.0}us", .{ snap.fps, snap.gpu.p50_us }) catch "PERF HUD";
        try c.labelStyled(rect(x, y, iw, 16), hdr, .{ .px = 11.5, .weight = .semibold, .mono = true, .color = status_col });
        y += 18;

        const cpu_line = std.fmt.bufPrint(&buf, "CPU p50 {d:.2}ms  p95 {d:.2}ms  max {d:.2}ms", .{
            total.p50_us / 1000.0,
            total.p95_us / 1000.0,
            total.max_us / 1000.0,
        }) catch "";
        try c.labelStyled(rect(x, y, iw, 15), cpu_line, .{ .px = 10.5, .mono = true, .color = c.palette.text });
        y += 17;

        try c.box(rect(x, y, iw, 1), 0, bd);
        y += 5;

        const shown_phases = [_]core.profiler.Phase{ .drain, .backdrop, .sidebar, .chat, .workspace, .scene_diff, .scene_compile, .gpu_submit };
        for (shown_phases) |ph| {
            const st = snap.phases[@backingInt(ph)];
            const line = std.fmt.bufPrint(&buf, "{s:<13} p50 {d:5.0}us p95 {d:5.0}us", .{ ph.label(), st.p50_us, st.p95_us }) catch "";
            try c.labelStyled(rect(x, y, iw, 14), line, .{ .px = 10, .mono = true, .color = c.palette.text_muted });
            y += 15;
        }

        y += 3;
        try c.box(rect(x, y, iw, 1), 0, bd);
        y += 5;

        const cache_line1 = std.fmt.bufPrint(&buf, "Cache  shape {d:.0}%  layout {d:.0}%", .{ snap.text_shape_hit_pct, snap.text_layout_hit_pct }) catch "";
        try c.labelStyled(rect(x, y, iw, 14), cache_line1, .{ .px = 10, .mono = true, .color = c.palette.text });
        y += 15;

        const cache_line2 = std.fmt.bufPrint(&buf, "       flow  {d:.0}%  island {d:.0}%", .{ snap.flow_hit_pct, snap.island_hit_pct }) catch "";
        try c.labelStyled(rect(x, y, iw, 14), cache_line2, .{ .px = 10, .mono = true, .color = c.palette.text });
        y += 15;

        const mode_names = [_][]const u8{ "whole", "partial", "miss", "hit", "same" };
        const m_idx = @min(snap.last_work.scene_mode, mode_names.len - 1);
        const scene_line = std.fmt.bufPrint(&buf, "Scene  {d} items  {d} dmg  [{s}]", .{
            snap.last_work.scene_items,
            snap.last_work.scene_damage_rects,
            mode_names[m_idx],
        }) catch "";
        try c.labelStyled(rect(x, y, iw, 14), scene_line, .{ .px = 10, .mono = true, .color = c.palette.text_subtle });
    }

    pub fn beginFrame(c: *UiContext, width: u32, height: u32, scale: f32, now: f64) !void {
        c.modal_dimming = 0;
        if (!(scale > 0) or !std.math.isFinite(scale)) return error.InvalidScale;
        c.cache.tick_fn = if (c.profiler.enabled) &platform.now else null;
        if (c.profiler.enabled) {
            const freq = if (c.window) |win| win.frequency else platform.tickFrequency();
            c.profiler.beginFrame(platform.now(), freq);
            c.prof_text_shape_hits0 = c.text.shape_hits;
            c.prof_text_shape_misses0 = c.text.shape_misses;
            c.prof_text_layout_hits0 = c.text.layout_hits;
            c.prof_text_layout_misses0 = c.text.layout_misses;
        }
        c.island_recording = false;
        try c.selection.beginFrame(c.a);
        _ = c.arena.reset(.{ .retain_with_limit = 512 * 1024 });
        c.dt = @max(0, now - c.now);
        c.now = now;
        if (c.hover_changed) c.hover_since = now;
        c.hover_changed = false;
        if (!c.scheduler.isPaused(.workbench)) c.workbench_time += c.dt;
        c.serial +%= 1;
        c.scale = scale;
        c.viewport = rect(0, 0, draw.number(width) / scale, draw.number(height) / scale);
        c.refraction.reset();
        c.root.scene.reset(width, height, c.palette.canvas);
        c.root.* = .{ .scene = c.root.scene, .clip = c.viewport };
        c.layer = c.root;
        c.scene = &c.root.scene;
        c.requested = false;
        c.active = .{ false, false };
        c.scroll = .{ false, false };
        c.ambient = .{ false, false };
        c.rate_demand = .{ .idle, .idle };
        c.next_wake_at = 0;
        c.completion_editor = null;
        c.prev_has_modal = c.has_modal;
        c.has_modal = false;
        c.foremost_trap = null;
        c.caret_screen_rect = null;
        c.ime_target = null;
        c.preedit_underlines = 0;
    }
    /// Overlays record immediately, so callbacks and labels may borrow caller
    /// stack storage. Their geometry and hits are composited at frame end.
    pub fn pushOverlay(c: *UiContext, trap: ?u64, modal: bool) !void {
        const l = try c.temp().create(Layer);
        l.* = .{ .scene = draw.Scene.init(c.temp(), c.scene.width, c.scene.height, c.palette.canvas), .parent = c.layer, .clip = c.viewport, .trap = trap, .modal = modal, .motion_layer = if (modal) .overlay else c.layer.motion_layer };
        try c.layer.children.append(c.temp(), l);
        c.layer = l;
        c.scene = &l.scene;
        if (modal) c.has_modal = true;
    }
    pub fn popOverlay(c: *UiContext) void {
        c.layer = c.layer.parent.?;
        c.scene = &c.layer.scene;
    }
    fn composite(c: *UiContext, l: *Layer, regions: *std.ArrayList(Region), next_layer_tag: *u16) anyerror!void {
        try c.refraction.resolve(c, &l.scene);
        const start = regions.items.len;
        const layer_tag = next_layer_tag.*;
        next_layer_tag.* +%= 1;
        if (l.modal and l.interactive) c.has_modal = true;
        if (l != c.root) {
            if (!l.modal and l.children.items.len == 0) {
                try c.root.scene.appendSceneWithPose(
                    &l.scene,
                    l.offset_x * c.scale,
                    l.offset_y * c.scale,
                    l.scale_x,
                    l.scale_y,
                    l.pivot_x * c.scale,
                    l.pivot_y * c.scale,
                    l.opacity,
                );
            } else {
                l.scene.applyPoseAndOpacity(
                    0,
                    0,
                    l.offset_x * c.scale,
                    l.offset_y * c.scale,
                    l.scale_x,
                    l.scale_y,
                    l.pivot_x * c.scale,
                    l.pivot_y * c.scale,
                    l.opacity,
                );
                try c.root.scene.appendScene(&l.scene);
            }
        }
        if (l.interactive) {
            if (l.trap != null) c.foremost_trap = l;
            for (l.regions.items) |registered| {
                var h = registered.hit;
                h.layer_tag = layer_tag;
                h.document_index = regions.items.len;
                h.subtree_end = h.document_index + 1;
                try regions.append(c.temp(), .{ .hit = h, .wheel = registered.wheel, .track_pointer = registered.track_pointer, .keep_selection = registered.keep_selection });
            }
        }
        for ([_]bool{ false, true }) |modal| for (l.children.items) |child| {
            if (!child.topmost and child.modal == modal) try c.composite(child, regions, next_layer_tag);
        };
        for (l.children.items) |child| if (child.topmost) try c.composite(child, regions, next_layer_tag);
        if (l.interactive and l.trap != null) {
            if (regions.items.len == start or regions.items[start].hit.id != l.trap) return error.MissingTrapRegion;
            regions.items[start].hit.subtree_end = regions.items.len;
        }
    }
    /// Save each opener independently when a menu is nested inside a dialog.
    fn restoreScopes(c: *UiContext, scopes: []const *Layer) void {
        var common: usize = 0;
        while (common < @min(c.focus_stack.items.len, scopes.len) and c.focus_stack.items[common].id == scopes[common].trap) common += 1;
        while (c.focus_stack.items.len > common) {
            const closed = c.focus_stack.pop().?;
            const parent = c.focus_stack.getLastOrNull();
            c.layout.setFocusTrap(if (parent) |s| s.id else null);
            if (closed.opener) |id| _ = c.layout.setFocus(id);
        }
        for (scopes[common..]) |l| {
            c.focus_stack.appendAssumeCapacity(.{ .id = l.trap.?, .opener = c.layout.focused });
            c.layout.setFocusTrap(l.trap);
        }
        if (c.foremost_trap) |l| if (l.initial_focus) |id| {
            _ = c.layout.setFocus(id);
        };
    }
    pub fn finishFrame(c: *UiContext, present: bool) !draw.Mode {
        return c.finishFrameWithEffect(present, null);
    }
    /// Apply a desktop transition after all overlay layers and text atlases are ready.
    pub fn finishFrameWithEffect(c: *UiContext, present: bool, effect: ?*const fn (*UiContext) anyerror!void) !draw.Mode {
        defer {
            _ = c.input_arena.reset(.{ .retain_with_limit = 64 * 1024 });
            c.events = .empty;
            c.copy_request = null;
        }
        c.has_modal = false;
        var regions: std.ArrayList(Region) = .empty;
        var next_layer_tag: u16 = 0;
        try c.composite(c.root, &regions, &next_layer_tag);
        var scopes: std.ArrayList(*Layer) = .empty;
        var ancestor = c.foremost_trap;
        while (ancestor) |l| : (ancestor = l.parent) {
            if (l.trap != null) try scopes.append(c.temp(), l);
        }
        std.mem.reverse(*Layer, scopes.items);
        try c.focus_stack.ensureTotalCapacity(c.a, scopes.items.len);
        try c.layout.regions.ensureTotalCapacity(c.a, regions.items.len);
        try c.pointer_tracks.ensureTotalCapacity(c.a, regions.items.len);
        try c.keep_selections.ensureTotalCapacity(c.a, regions.items.len);
        try c.wheels.ensureTotalCapacity(c.a, regions.items.len);
        const render_t0 = c.beginLap();
        const mode = if (c.renderer) |r| blk: {
            c.refraction.trim(r);
            try c.text.prepare(r, c.scene);
            if (effect) |apply| try apply(c);
            break :blk try c.scene.render(r, &c.cache, present);
        } else draw.Mode.unchanged;
        if (c.profiler.enabled) {
            if (c.renderer != null) {
                c.profiler.addPhaseTicks(.scene_diff, c.cache.last_diff_ticks);
                c.profiler.addPhaseTicks(.scene_compile, c.cache.last_compile_ticks);
                c.profiler.addPhaseTicks(.gpu_submit, c.cache.last_submit_ticks);
            } else {
                c.endLap(.scene_diff, render_t0);
            }
            c.profiler.current_work.text_shape_hits = c.text.shape_hits -% c.prof_text_shape_hits0;
            c.profiler.current_work.text_shape_misses = c.text.shape_misses -% c.prof_text_shape_misses0;
            c.profiler.current_work.text_layout_hits = c.text.layout_hits -% c.prof_text_layout_hits0;
            c.profiler.current_work.text_layout_misses = c.text.layout_misses -% c.prof_text_layout_misses0;
            c.profiler.current_work.scene_items = @intCast(c.scene.items.items.len);
            c.profiler.current_work.scene_damage_rects = c.cache.last_damage_rects;
            c.profiler.current_work.scene_mode = @intCast(@backingInt(mode));
            const gpu_ns: u64 = if (c.renderer) |r| r.stats.gpu_ns else 0;
            c.profiler.finishFrame(platform.now(), gpu_ns);
        }
        c.layout.regions.clearRetainingCapacity();
        c.pointer_tracks.clearRetainingCapacity();
        c.keep_selections.clearRetainingCapacity();
        c.wheels.clearRetainingCapacity();
        for (regions.items) |v| {
            c.layout.regions.appendAssumeCapacity(v.hit);
            c.wheels.appendAssumeCapacity(v.wheel);
            c.pointer_tracks.appendAssumeCapacity(v.track_pointer);
            c.keep_selections.appendAssumeCapacity(v.keep_selection);
        }
        const old_focus = c.layout.focused;
        c.restoreScopes(scopes.items);
        if (c.layout.focused) |id| if (!c.layout.setFocus(id)) {
            c.layout.focused = null;
        };
        if (c.foremost_trap != null and c.layout.focused == null) _ = c.layout.focusNext(false);
        const old_hover = c.hovered;
        _ = c.pointAt(c.pointer);
        if (old_hover != c.hovered or old_focus != c.layout.focused) c.requestFrame();
        var iter = c.state.iterator();
        while (iter.next()) |entry| if (entry.value_ptr.seen != c.serial) {
            if (entry.value_ptr.effort) |s| c.a.destroy(s);
            _ = c.state.remove(entry.key_ptr.*);
        };
        var siter = c.smooth_scrolls.iterator();
        while (siter.next()) |entry| if (entry.value_ptr.seen != c.serial) {
            _ = c.smooth_scrolls.remove(entry.key_ptr.*);
        };
        var fiter = c.liquid_fx.iterator();
        while (fiter.next()) |entry| if (entry.value_ptr.seen != c.serial) {
            _ = c.liquid_fx.remove(entry.key_ptr.*);
        };
        if (c.ime_target) |t| {
            if (c.layout.focused != t.id) c.ime_target = null;
        }
        if (c.layout.focused != c.ime_hidden_caret) c.ime_hidden_caret = null;
        if (c.window) |w| {
            platform.updateIme(w, c.ime_target);
            const seconds = c.next_wake_at - c.now;
            const cadence = c.animationRate();
            if (seconds > 0 and (cadence == 0 or seconds < 1.0 / @as(f64, @floatFromInt(cadence)))) {
                w.scheduleFrameWake(seconds);
            } else w.cancelWake();
        }
        return mode;
    }
    pub fn paintFrame(c: *UiContext, width: u32, height: u32, scale: f32, now: f64, view: View, present: bool) !draw.Mode {
        errdefer {
            _ = c.input_arena.reset(.{ .retain_with_limit = 64 * 1024 });
            c.events = .empty;
            c.copy_request = null;
            if (c.renderer) |r| if (r.cb != null) r.abandon();
            c.requestFrame();
        }
        try c.beginFrame(width, height, scale, now);
        try view(c, c.viewport);
        return c.finishFrame(present);
    }
    pub fn registerSelectable(c: *UiContext, id: u64, bounds: Rect, bytes: []const u8, callbacks: selection_api.Callbacks) !void {
        try c.selection.register(c.a, c.temp(), id, bounds, bytes, callbacks);
        try c.layer.regions.append(c.temp(), .{ .hit = .{ .id = id, .rect = bounds, .clip = c.layer.hitClip(), .focusable = false, .selectable = true, .cursor = .text }, .wheel = c.layer.wheel });
    }
    pub fn registerSelectableBorrowed(c: *UiContext, id: u64, bounds: Rect, bytes: []const u8, callbacks: selection_api.Callbacks) !void {
        try c.selection.registerBorrowed(c.a, c.temp(), id, bounds, bytes, callbacks);
        try c.layer.regions.append(c.temp(), .{ .hit = .{ .id = id, .rect = bounds, .clip = c.layer.hitClip(), .focusable = false, .selectable = true, .cursor = .text }, .wheel = c.layer.wheel });
    }
    pub fn paintSelectionFor(c: *UiContext, id: u64, color: Color) !void {
        for (try c.selection.rects(c.temp(), id)) |q| try c.box(rect(q.x, q.y, q.w, q.h).intersect(c.layer.clip), 0, color);
    }
    pub fn hasReadOnlySelection(c: *const UiContext) bool {
        return c.selection.hasSelection();
    }
    pub fn isSelecting(c: *const UiContext) bool {
        return c.selection.state.dragging;
    }
    pub fn selectedText(c: *const UiContext, a: std.mem.Allocator) !?[]u8 {
        return c.selection.selectedText(a);
    }
    pub fn selectionBounds(c: *const UiContext, a: std.mem.Allocator) !?Rect {
        return c.selection.selectionBounds(a);
    }
    pub fn selectionAnchorEnd(c: *const UiContext, a: std.mem.Allocator) !?Point {
        return c.selection.selectionAnchorEnd(a);
    }
    pub fn selectionRevision(c: *const UiContext) u64 {
        return c.selection.revision;
    }
    pub fn clearSelection(c: *UiContext) void {
        c.selection.clear();
    }
    pub fn hasBlockInSelection(c: *const UiContext, id: u64) bool {
        return c.selection.hasBlockInSelection(id);
    }
    pub fn selectBlockRange(c: *UiContext, first_id: u64, last_id: u64) bool {
        return c.selection.selectBlockRange(first_id, last_id);
    }
    /// Check the key's original recipient. Later events in the same frame can move focus.
    pub fn isEditorTarget(c: *const UiContext, target: ?u64) bool {
        const id = target orelse return false;
        for (c.layout.hitRegions()) |r| if (r.id == id) return r.focusable and r.cursor == .text;
        return false;
    }
    pub fn region(c: *UiContext, id: u64, r: Rect, focusable: bool, cursor: core.layout.CursorKind) !void {
        const clip = c.layer.hitClip();
        const can_focus = focusable and (c.layer.hit_clip == null or !r.intersect(clip).isEmpty());
        try c.layer.regions.append(c.temp(), .{ .hit = .{ .id = id, .rect = r, .clip = clip, .focusable = can_focus, .cursor = cursor }, .wheel = c.layer.wheel, .track_pointer = cursor != .forbidden and (focusable or cursor != .default), .keep_selection = c.layer.keep_selection });
    }
    pub fn control(c: *UiContext, id: u64, r: Rect, enabled: bool) !Interaction {
        try c.region(id, r, enabled, if (enabled) .pointer else .forbidden);
        // Ordinary buttons only depend on enter/leave. Raw pointer regions can
        // inspect positions within the region (charts, sliders and scrubbers).
        c.layer.regions.items[c.layer.regions.items.len - 1].track_pointer = false;
        if (!enabled) return .{};
        var v = Interaction{ .hovered = c.hovered == id, .pressed = c.pressed == id, .focused = c.layout.focused == id };
        for (c.events.items) |e| if (e.target == id) {
            switch (e.input) {
                .key => |k| v.clicked = v.clicked or k.code == .enter or k.code == .space,
                .up => v.clicked = v.clicked or e.clicked,
                .down => v.down = true,
                else => {},
            }
        };
        return v;
    }
    /// Position the context menu for a native secondary click on this region.
    pub fn contextClick(c: *UiContext, id: u64) ?Point {
        for (c.events.items) |e| if (e.target == id and e.input == .context) return e.input.context;
        return null;
    }
    pub fn pixels(c: *const UiContext, r: Rect) draw.Rect {
        return .{ r.x * c.scale, r.y * c.scale, r.w * c.scale, r.h * c.scale };
    }
    pub fn box(c: *UiContext, r: Rect, radius: f32, ink: Color) !void {
        if (!r.isEmpty()) try c.scene.box(c.pixels(r), radius * c.scale, ink);
    }
    /// Keep a one-pixel rule on a single pixel row or column. Wider section
    /// dividers retain their DIP thickness, including at fractional scales.
    pub fn divider(c: *UiContext, r: Rect) !void {
        if (r.isEmpty()) return;
        var q = c.pixels(r);
        const axis: usize = if (r.w < r.h) 0 else 1;
        if (q[axis + 2] <= 1.001) {
            q[axis] = @round(q[axis]);
            q[axis + 2] = 1;
        }
        try c.scene.box(q, 0, theme.dividerColor(c.palette));
    }
    pub fn focusRing(c: *UiContext, focused: bool, r: Rect, radius: f32) !void {
        if (focused and c.focus_visible)
            try c.border(r, radius, @splat(0), c.palette.focus, theme.focusRingWidth());
    }
    pub fn border(c: *UiContext, r: Rect, radius: f32, fill: Color, ink: Color, width: f32) !void {
        if (!r.isEmpty()) try c.scene.border(c.pixels(r), radius * c.scale, fill, ink, @splat(width * c.scale), false);
    }
    pub fn label(c: *UiContext, r: Rect, s: []const u8, px: f32, ink: Color, center: bool) !void {
        // Existing views use 16 DIP for section headings and 20+ for titles.
        const weight: FontWeight = if (px >= 20) .bold else if (px >= 16) .semibold else .regular;
        return c.labelWeight(r, s, px, weight, ink, center);
    }
    pub fn labelWeight(c: *UiContext, r: Rect, text: []const u8, px: f32, weight: FontWeight, color: Color, center: bool) !void {
        return c.labelStyled(r, text, .{ .px = px, .weight = weight, .color = color, .align_x = if (center) .center else .left });
    }
    pub fn labelStyled(c: *UiContext, r: Rect, text: []const u8, opts: LabelOptions) !void {
        _ = try c.paintLabel(r, text, opts, null);
    }

    /// Paint once and return the glyph advance in pixels for effects on the emitted glyphs.
    /// A changing field can replace its previous ellipsized layout by ID.
    pub fn paintLabel(c: *UiContext, r: Rect, text: []const u8, opts: LabelOptions, field_id: ?u64) !f32 {
        if (text.len == 0 or r.isEmpty() or r.intersect(c.layer.clip).isEmpty()) return 0;
        const q = c.pixels(r);
        const single_line = if (opts.ellipsis) text else text[0 .. std.mem.indexOfScalar(u8, text, '\n') orelse text.len];
        const spec = fonts.FontSpec{ .px = opts.px * c.scale, .weight = opts.weight, .mono = opts.mono, .tnum = opts.tnum };
        const ink = opts.color orelse c.palette.text;
        if (core.utf8.nextLineBreak(single_line, 0) == null) {
            var shaped = try c.text.shapeSingleLine(single_line, spec);
            defer shaped.deinit();
            if (!opts.ellipsis or shaped.width <= q[2] or q[2] <= 0) {
                const slack = q[2] - shaped.width;
                const offset: f32 = switch (opts.align_x) {
                    .left => 0,
                    .center => slack / 2,
                    .right => slack,
                };
                if (slack < 0) try c.scene.pushClip(q, 0);
                defer if (slack < 0) c.scene.popClip() catch unreachable;
                const top = q[1] + (q[3] - shaped.line_height) / 2;
                try shaped.emit(c.scene, q[0] + offset, top + shaped.ascent, ink);
                return shaped.width;
            }
        }
        var lines_ref = try c.text.layoutField(c.temp(), field_id, single_line, spec, q[2], .none, opts.ellipsis);
        defer lines_ref.deinit();
        const lines = lines_ref.get();
        const slack = q[2] - lines.metrics.width;
        const offset: f32 = switch (opts.align_x) {
            .left => 0,
            .center => slack / 2,
            .right => slack,
        };
        if (slack < 0) try c.scene.pushClip(q, 0);
        defer if (slack < 0) c.scene.popClip() catch unreachable;
        try lines.emitGlyphs(c.scene, q[0] + offset, q[1] + (q[3] - lines.line_height) / 2, ink);
        return lines.metrics.width;
    }
    pub fn icon(c: *UiContext, id: icons.IconId, r: Rect, ink: Color) !void {
        try c.icons.drawIcon(c.scene, null, id, r, ink, c.scale);
    }
    pub fn kephalMark(c: *UiContext, r: Rect) !void {
        try c.icons.drawKephalMark(c.scene, r, &c.palette, c.scale);
    }
    pub fn brandSlug(c: *UiContext, slug: []const u8, r: Rect, ink: ?Color) !void {
        try c.icons.drawBrandSlug(c.scene, slug, r, ink, &c.palette, c.scale);
    }
    pub fn runtimeBrand(c: *UiContext, runtime: []const u8, r: Rect, ink: ?Color) !void {
        try c.icons.drawRuntimeBrand(c.scene, runtime, r, ink, &c.palette, c.scale);
    }
    pub fn modelBrand(c: *UiContext, runtime: []const u8, model: []const u8, r: Rect, ink: ?Color) !void {
        try c.icons.drawModelBrand(c.scene, runtime, model, r, ink, &c.palette, c.scale);
    }
    pub fn agentTile(c: *UiContext, runtime: []const u8, r: Rect, glow: bool) !void {
        try c.icons.drawAgentTile(c.scene, runtime, r, &c.palette, glow, c.scale);
    }
    pub fn fileIcon(c: *UiContext, path: []const u8, r: Rect) !void {
        try c.icons.drawFileIconForPath(c.scene, path, r, &c.palette, c.scale);
    }
    pub fn bubbleTail(c: *UiContext, r: Rect, outgoing: bool, ink: Color) !void {
        if (r.isEmpty()) return;
        const q = c.pixels(r);
        const side = @max(@as(f32, 1), @round(@max(q[2], q[3])));
        const uv = try c.icons.motionMask(if (outgoing) .imessage_tail_out else .imessage_tail_in, side);
        const dest: draw.Rect = .{
            @floor(q[0] + (q[2] - side) * 0.5 + 0.5),
            @floor(q[1] + q[3] + 0.5) - side,
            side,
            side,
        };
        try c.scene.maskQuad(dest, uv, ink);
    }
};

test "new interactions ignore idle time but in-flight transitions catch up after a dropped frame" {
    const c = try UiContext.init(std.testing.allocator, null);
    defer c.deinit();
    try c.beginFrame(480, 200, 1, 1);
    _ = try c.springWith(1, 0.19, 0.12, 0.005, 0);
    _ = try c.tweenInteractive(2, 0, 0.16, .easeOutCubic);
    _ = try c.tween(3, 0, 0.16, .easeOutCubic);
    _ = try c.finishFrame(false);

    try c.beginFrame(480, 200, 1, 3);
    const press = try c.springWith(1, 0.19, 0.12, 0.005, 1);
    const reveal = try c.tweenInteractive(2, 1, 0.16, .easeOutCubic);
    try std.testing.expect(press > 0 and press < 1);
    try std.testing.expect(reveal > 0 and reveal < 1);
    try std.testing.expectEqual(1, try c.tween(3, 1, 0.16, .easeOutCubic));
    _ = try c.finishFrame(false);

    try c.beginFrame(480, 200, 1, 3.8);
    try std.testing.expectEqual(1, try c.springWith(1, 0.19, 0.12, 0.005, 1));
    try std.testing.expectEqual(1, try c.tweenInteractive(2, 1, 0.16, .easeOutCubic));
    try std.testing.expectEqual(0, c.animationRate());
    _ = try c.finishFrame(false);
}

test "short selection moves retain more of the resting pill shape" {
    const c = try UiContext.init(std.testing.allocator, null);
    defer c.deinit();
    try c.beginFrame(480, 200, 1, 1);
    const first = rect(0, 0, 64, 28);
    const near = rect(16, 0, 64, 28);
    const far = rect(300, 0, 64, 28);
    _ = try c.elasticPill(1, first, true, 0.15, false);
    _ = try c.elasticPill(2, first, true, 0.15, false);
    _ = try c.elasticPill(1, near, true, 0.15, false);
    _ = try c.elasticPill(2, far, true, 0.15, false);
    c.now += 0.06;
    const a = try c.elasticPill(1, near, true, 0.15, false);
    const b = try c.elasticPill(2, far, true, 0.15, false);
    try std.testing.expect(a.w > first.w and a.w < b.w);
    try std.testing.expect(a.h < first.h and a.h > b.h);
}

test "rail pill bounds stretch on long jumps, including mid-glide reversals and motion snaps" {
    const c = try UiContext.init(std.testing.allocator, null);
    defer c.deinit();
    try c.beginFrame(800, 600, 1, 0);
    const first = rect(0, 0, 200, 34);
    const last = rect(0, 12 * 36, 200, 34);
    _ = try c.elasticPill(1, first, false, 0.05, false);
    _ = try c.elasticPill(1, last, false, 0.05, false);
    for (0..8) |i| {
        const forward = i % 2 == 0;
        const current = if (forward) last else first;
        c.now += 0.075;
        const moving = try c.elasticPill(1, current, false, 0.05, false);
        try std.testing.expect(moving.h > first.h and moving.h <= first.h * 1.35);
        try std.testing.expect(moving.y > first.y and moving.y < last.y);
        const reversed = try c.elasticPill(1, if (forward) first else last, false, 0.05, true);
        try std.testing.expectApproxEqAbs(moving.w, reversed.w, 0.001);
        try std.testing.expectApproxEqAbs(moving.y, reversed.y, 0.001);
        try std.testing.expectApproxEqAbs(moving.h, reversed.h, 0.001);
    }
    for ([_]bool{ true, false }) |instant| {
        c.instant_transition = instant;
        c.scheduler.reduce_motion = !instant;
        try std.testing.expectEqual(first, try c.elasticPill(1, first, false, 0.05, false));
        c.instant_transition = false;
        c.scheduler.reduce_motion = false;
        try std.testing.expectEqual(first, try c.elasticPill(1, last, false, 0.05, false));
        c.now += 0.4;
        try std.testing.expectEqual(last, try c.elasticPill(1, last, false, 0.05, false));
    }
}

test "keyboard focus rings scale once and follow system contrast without changing the hit area" {
    const t = std.testing;
    const prev = theme.system_high_contrast;
    defer theme.system_high_contrast = prev;
    const c = try UiContext.init(t.allocator, null);
    defer c.deinit();
    try c.beginFrame(240, 160, 2, 1);
    const area = rect(4, 10, 60, 28);
    c.focus_visible = false;
    try c.focusRing(true, area, 14);
    c.focus_visible = true;
    try c.focusRing(false, area, 14);
    try t.expectEqual(0, c.scene.items.items.len);
    for ([_]bool{ false, true }, 0..) |high, i| {
        theme.system_high_contrast = high;
        try c.focusRing(true, area, 14);
        const item = c.scene.items.items[i].i;
        try t.expectEqual(if (high) @as(f32, 4) else 3, item.uv[0]);
        try t.expectEqual(c.palette.focus, item.border);
    }
    try t.expectEqual(2, c.scene.items.items.len);
    _ = try c.finishFrame(false);
    try t.expectEqual(0, c.animationRate());
}

test "settled pointer target requests no frames, unfocused visible keeps rendering, and occluded motion pauses" {
    const c = try UiContext.init(std.testing.allocator, null);
    defer c.deinit();
    try c.beginFrame(128, 96, 1, 1);
    _ = try c.control(7, c.viewport, true);
    _ = try c.finishFrame(false);
    try c.platformEvent(.{ .pointer_move = .{ .x = 2, .y = 3 } });
    try std.testing.expect(c.requested);
    c.requested = false;
    try c.platformEvent(.{ .pointer_move = .{ .x = 12, .y = 18 } });
    try std.testing.expect(!c.requested);
    try std.testing.expectEqual(0, c.animationRate());
    try c.scheduler.register(42, .workbench, true);
    try std.testing.expectEqual(c.refreshRate(), c.animationRate());
    c.animate();
    try std.testing.expectEqual(c.refreshRate(), c.animationRate());
    c.scheduleWake(0.033);
    c.scheduleWake(0.0025);
    c.scheduleWake(0.5);
    try std.testing.expectEqual(@as(f64, 1.0025), c.next_wake_at);
    c.scheduleWake(0);
    try std.testing.expectEqual(@as(f64, 1.001), c.next_wake_at);
    // Unfocused but still visible on screen continues animating and scheduling wakes.
    c.scheduler.window_focused = false;
    try std.testing.expectEqual(c.refreshRate(), c.animationRate());
    try std.testing.expect(c.needsFrame());
    // Minimized / completely occluded stops animating and schedules no wakes.
    c.scheduler.window_visible = false;
    try std.testing.expectEqual(0, c.animationRate());
    c.next_wake_at = 0;
    c.scheduleWake(0.033);
    try std.testing.expectEqual(0, c.next_wake_at);
    try std.testing.expect(!c.needsFrame());
    try std.testing.expectEqual(@as(u64, 0), c.cache.submissions);
}

test "keyed elasticPill stays locked during scroll and resize while gliding on selection change" {
    const c = try UiContext.init(std.testing.allocator, null);
    defer c.deinit();
    try c.beginFrame(800, 600, 1, 1);
    const a0 = rect(0, 0, 72, 26);
    try std.testing.expectEqual(a0, try c.elasticPillFor(9, 1, a0, true, 0.15, false));
    // Scroll / resize shifts geometry without changing the selected key: must snap with zero animation.
    c.now += 0.016;
    c.active = .{ false, false };
    const resized = rect(14, 40, 86, 26);
    try std.testing.expectEqual(resized, try c.elasticPillFor(9, 1, resized, true, 0.15, false));
    try std.testing.expectEqual(@as(u32, 0), c.animationRate());
    // Changing the logical key triggers the elastic glide.
    const next_seg = rect(100, 40, 86, 26);
    _ = try c.elasticPillFor(9, 2, next_seg, true, 0.15, false);
    try std.testing.expect(c.animationRate() >= 60);
    c.now += 0.06;
    const mid = try c.elasticPillFor(9, 2, next_seg, true, 0.15, false);
    try std.testing.expect(mid.x > resized.x and mid.x < next_seg.x);
    // Settling tail ramps down below peak 120 Hz without dropping below smooth 60 Hz or 0 early.
    c.rate_demand = .{ .idle, .idle };
    c.now += 0.19;
    _ = try c.elasticPillFor(9, 2, next_seg, true, 0.15, false);
    try std.testing.expect(c.animationRate() >= 60 and c.animationRate() <= 80);
    c.now += 0.4;
    c.rate_demand = .{ .idle, .idle };
    try std.testing.expectEqual(next_seg, try c.elasticPillFor(9, 2, next_seg, true, 0.15, false));
    try std.testing.expectEqual(@as(u32, 0), c.animationRate());
}

test "UiContext ProMotion rate demands merge without throttling and respect subtle 24 Hz cadence" {
    const c = try UiContext.init(std.testing.allocator, null);
    defer c.deinit();
    try c.beginFrame(800, 600, 1, 1);
    c.animateSubtle();
    try std.testing.expectEqual(@as(u32, 24), c.animationRate());
    // Fast velocity merges above subtle without losing subtle's floor or being capped at 24 Hz.
    c.animateVelocity(1200);
    try std.testing.expectEqual(@as(u32, 120), c.animationRate());
    // Beginning the next frame clears per-frame rate demands back to 0 FPS.
    try c.beginFrame(800, 600, 1, 1.016);
    try std.testing.expectEqual(@as(u32, 0), c.animationRate());
}

test "a settled context menu keeps the background indicator ticking until the run settles" {
    const t = std.testing;
    const c = try UiContext.init(t.allocator, null);
    defer c.deinit();
    const menus = @import("widget_overlays.zig");
    const icons_motion = @import("kubai_motion.zig");
    const items = [_]menus.RichMenuItem{ .{ .label = "Refresh" }, .{ .label = "Collapse all", .enabled = false, .separator_before = true } };
    var open = true;
    var previous_alpha: f32 = -1;
    for (0..24) |i| {
        try c.beginFrame(800, 600, 1, @as(f64, @floatFromInt(i)) * 0.04);
        const before = c.animation_marks;
        try icons_motion.paintIcon(c, .loader, rect(30, 30, 18, 18), c.workbench_time, icons_motion.resolveThemeColors(c.palette, .thinking), 1, true);
        const alpha = c.scene.items.items[0].i.color[3];
        try t.expect(alpha != previous_alpha);
        previous_alpha = alpha;
        try t.expectEqual(24, c.animationRate());
        try t.expect(c.animation_marks > before);
        _ = try menus.richContextMenu(c, 42, rect(20, 20, 1, 1), &items, &open, .{ .opened_this_frame = i == 0 });
        _ = try c.finishFrame(false);
        try t.expect(open and c.layout.focus_trap != null);
    }
    try t.expectEqual(24, c.animationRate());
    try c.beginFrame(800, 600, 1, 1);
    c.settled_run = true;
    c.animateSubtle();
    try t.expectEqual(0, c.animationRate());
    try t.expectEqual(2, c.next_wake_at);
    c.animateAmbient();
    try t.expect(c.animationRate() > 0);
    c.next_wake_at = 0;
    c.scheduler.reduce_motion = true;
    c.settled_run = false;
    try t.expect(!c.requestIndicatorFrame());
    c.scheduleRefresh(1);
    try t.expectEqual(2, c.next_wake_at);
    c.scheduler.window_visible = false;
    c.scheduleRefresh(0.5);
    try t.expectEqual(2, c.next_wake_at);
}

test "nested modals keep background time and wakeups without limiting foreground animation or creating idle work" {
    const t = std.testing;
    const c = try UiContext.init(t.allocator, null);
    defer c.deinit();
    for (0..5) |i| {
        const before = c.workbench_time;
        try c.beginFrame(800, 600, 1, 1 + @as(f64, @floatFromInt(i)) * 0.04);
        try t.expect(!c.paused() and c.workbench_time > before);
        if (i < 2) c.animateScroll();
        try c.pushOverlay(10, true);
        try c.region(10, c.viewport, false, .default);
        try c.pushOverlay(11, true);
        try c.region(11, c.viewport, false, .default);
        if (i == 0) c.animate();
        c.popOverlay();
        c.popOverlay();
        if (i == 2) c.scheduleWake(0.25);
        _ = try c.finishFrame(false);
        try t.expect(c.has_modal and c.layout.focus_trap == 11);
        try t.expectEqual(switch (i) {
            0 => c.refreshRate(),
            1 => @as(u32, 30),
            else => @as(u32, 0),
        }, c.animationRate());
        if (i == 2) try t.expectEqual(c.now + 0.25, c.next_wake_at);
        if (i >= 3) try t.expect(!c.needsFrame() and c.next_wake_at == 0);
    }
}

test "releaseFrameArenas detaches selection and preserves queued input events without use-after-free" {
    const t = std.testing;
    const c = try UiContext.init(t.allocator, null);
    defer c.deinit();

    const DummyCtx = struct {
        magic: u64 = 0x1122334455667788,
        fn hit(raw: ?*const anyopaque, _: *const selection_api.Block, p: [2]f32) usize {
            const self: *const @This() = @ptrCast(@alignCast(raw.?));
            std.debug.assert(self.magic == 0x1122334455667788);
            return if (p[0] > 40) 5 else 0;
        }
        fn rects(raw: ?*const anyopaque, a: std.mem.Allocator, _: *const selection_api.Block, _: [2]usize) std.mem.Allocator.Error![]const selection_api.Rect {
            const self: *const @This() = @ptrCast(@alignCast(raw.?));
            std.debug.assert(self.magic == 0x1122334455667788);
            const out = try a.alloc(selection_api.Rect, 1);
            out[0] = .{ .x = 0, .y = 0, .w = 80, .h = 20 };
            return out;
        }
    };

    try c.beginFrame(200, 100, 1, 1.0);
    const ctx = try c.temp().create(DummyCtx);
    ctx.* = .{};
    try c.registerSelectable(99, rect(0, 0, 100, 24), "hello world", .{ .ctx = ctx, .hit = DummyCtx.hit, .rects = DummyCtx.rects });
    try c.region(100, rect(110, 0, 80, 24), false, .pointer);
    _ = try c.finishFrame(false);

    // Select text and queue a tracked pointer_move event in `input_arena`.
    try c.platformEvent(.{ .pointer_down = .{ .at = .{ .x = 4, .y = 10 }, .button = .left } });
    try c.platformEvent(.{ .pointer_move = .{ .x = 80, .y = 10 } });
    try c.platformEvent(.{ .pointer_up = .{ .at = .{ .x = 80, .y = 10 }, .button = .left } });
    try c.platformEvent(.{ .pointer_move = .{ .x = 130, .y = 12 } });
    try t.expect(c.events.items.len > 0);

    // Background reclamation frees `c.arena`, must snapshot selection first and keep queued `c.events` valid.
    c.releaseFrameArenas();
    try t.expectEqual(@as(usize, 0), c.selection.state.blocks.items.len);
    const copied = (try c.selection.selectedText(t.allocator)).?;
    defer t.allocator.free(copied);
    try t.expectEqualStrings("hello", copied);

    // Subsequent pointer_move coalesces into `c.events` without touching freed memory.
    try c.platformEvent(.{ .pointer_move = .{ .x = 140, .y = 14 } });

    // Next frame consumes events, resets `input_arena`, and empty `releaseFrameArenas` frees `input_arena` cleanly.
    try c.beginFrame(200, 100, 1, 2.0);
    try c.region(100, rect(110, 0, 80, 24), false, .pointer);
    _ = try c.finishFrame(false);
    try t.expectEqual(@as(usize, 0), c.events.items.len);
    c.releaseFrameArenas();
    try t.expectEqual(@as(usize, 0), c.events.capacity);
    try c.platformEvent(.{ .pointer_move = .{ .x = 125, .y = 12 } });
    try t.expectEqual(@as(usize, 1), c.events.items.len);
}

test "tabular labels match the layout advance and glyphs at full width and with ellipsis" {
    const t = std.testing;
    const c = try UiContext.init(t.allocator, null);
    defer c.deinit();
    try c.beginFrame(900, 600, 1.25, 1);
    const opts = LabelOptions{ .px = 12, .weight = .medium, .tnum = true };
    const spec = fonts.FontSpec{ .px = opts.px * c.scale, .weight = opts.weight, .tnum = true };
    for ([_][]const u8{ "Working for 1:25", "已工作 55 秒", "Step 1\r\nStep 2" }) |label_text| {
        for ([_]f32{ 400, 50 }) |width| {
            const area = rect(15, 10, width, 26);
            const q = c.pixels(area);
            const first = c.scene.items.items.len;
            const advance = try c.paintLabel(area, label_text, opts, 9);
            const end = c.scene.items.items.len;
            var expected = try c.text.wrapLines(c.temp(), label_text, spec, q[2], .none, true);
            defer expected.deinit();
            try t.expectEqual(expected.metrics.width, advance);
            try expected.emitGlyphs(c.scene, q[0], q[1] + (q[3] - expected.line_height) / 2, c.palette.text);
            try t.expect(end > first);
            try t.expectEqual(end - first, c.scene.items.items.len - end);
            for (c.scene.items.items[first..end], c.scene.items.items[end..]) |actual, reference| {
                try t.expectEqual(reference.i, actual.i);
            }
        }
    }
    _ = try c.finishFrame(false);
}

test "Island Retained Display List replays stationary items and regions, keeps memory alive, and invalidates on pointer entry" {
    const t = std.testing;
    const c = try UiContext.init(t.allocator, null);
    defer c.deinit();
    c.profiler.setEnabled(true);
    const island_id: u64 = 0x51de0001;
    const bounds = rect(10, 10, 220, 400);
    var paint_calls: usize = 0;

    // Frame 1: cold record.
    try c.beginFrame(800, 600, 1, 1.0);
    try t.expectEqual(platform.tickFrequency(), c.profiler.tick_freq);
    try t.expectEqual(std.time.ns_per_s, c.profiler.ticksToNs(platform.tickFrequency()));
    if (!try c.tryReplayIsland(island_id, bounds, 42)) {
        const rec = c.beginIslandRecord(island_id, bounds, 42);
        paint_calls += 1;
        try c.scene.pushClip(c.pixels(bounds), 8);
        const mem = try c.memory(7001);
        mem.index = 99;
        _ = try c.control(7002, rect(20, 20, 180, 32), true);
        try c.box(rect(20, 20, 180, 32), 6, c.palette.surface);
        try c.label(rect(28, 24, 160, 24), "Stationary Sidebar", 13, c.palette.text, false);
        try c.scene.popClip();
        try c.finishIslandRecord(rec);
    }
    const items_f1 = c.scene.items.items.len;
    _ = try c.finishFrame(false);
    try t.expectEqual(@as(usize, 1), paint_calls);
    try t.expect(items_f1 > 10);

    // Frame 2: pointer outside island & sig unchanged -> cache hit!
    c.pointer = .{ .x = 500, .y = 300 };
    try c.beginFrame(800, 600, 1, 1.016);
    if (!try c.tryReplayIsland(island_id, bounds, 42)) {
        paint_calls += 1;
    }
    try t.expectEqual(@as(usize, 1), paint_calls);
    try t.expectEqual(items_f1, c.scene.items.items.len);
    _ = try c.finishFrame(false);
    // Widget memory inside the replayed island stayed alive across finishFrame sweep.
    try t.expect(c.state.get(7001) != null);
    try t.expectEqual(@as(usize, 99), c.state.get(7001).?.index);
    // Replayed hit region stays interactive.
    try t.expectEqual(@as(?u64, 7002), c.hitIdAt(50, 36));

    // Frame 3: pointer enters island -> must bypass cache so hover repaints immediately.
    c.pointer = .{ .x = 50, .y = 36 };
    try c.beginFrame(800, 600, 1, 1.032);
    try t.expect(!try c.tryReplayIsland(island_id, bounds, 42));
    _ = try c.finishFrame(false);
}

test "hasModal remains true across beginFrame while a modal was active on the prior frame" {
    const t = std.testing;
    const c = try UiContext.init(t.allocator, null);
    defer c.deinit();

    // Frame 1: modal overlay is mounted after root content.
    try c.beginFrame(400, 300, 1, 1.0);
    try t.expect(!c.hasModal());
    try c.pushOverlay(900, true);
    try c.region(900, rect(0, 0, 400, 300), false, .default);
    c.popOverlay();
    try t.expect(c.hasModal());
    _ = try c.finishFrame(false);
    try t.expect(c.has_modal);

    // Frame 2: immediately after beginFrame (before modal paints again), hasModal() stays true.
    try c.beginFrame(400, 300, 1, 1.016);
    try t.expect(c.hasModal());
    _ = try c.finishFrame(false);

    // Frame 3: modal is now closed -> hasModal() returns false.
    try c.beginFrame(400, 300, 1, 1.032);
    try t.expect(!c.hasModal());
    _ = try c.finishFrame(false);
}
