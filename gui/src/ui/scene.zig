const std = @import("std");
pub const gpu = @import("gpu");
const theme = @import("theme.zig");
const A = std.mem.Allocator;
pub const Vec4 = [4]f32;
pub const Rect = Vec4;
pub const Box = gpu.Scissor;
const R = gpu.Renderer;
pub const Mode = enum(u32) { whole, partial, miss, hit, unchanged };
pub fn number(n: anytype) f32 {
    return @floatFromInt(n);
}
fn bounds(q: Rect, pad: f32) Box {
    return .{ .left = @intFromFloat(@floor(q[0] - pad)), .top = @intFromFloat(@floor(q[1] - pad)), .right = @intFromFloat(@ceil(q[0] + q[2] + pad)), .bottom = @intFromFloat(@ceil(q[1] + q[3] + pad)) };
}
fn hash(seed: u64, data: anytype) u64 {
    return std.hash.Wyhash.hash(seed, std.mem.asBytes(&data));
}
pub const Stop = extern struct { color: Vec4, at: f32, spare: [3]f32 = @splat(0) };
const Triplet = [3]f32;

fn mul3(matrix: [3]Triplet, vector: Triplet) Triplet {
    var result: Triplet = undefined;
    for (&result, matrix) |*out, row| out.* = row[0] * vector[0] + row[1] * vector[1] + row[2] * vector[2];
    return result;
}

fn toLab(color: Vec4) Triplet {
    var linear: Triplet = undefined;
    for (&linear, color[0..3]) |*out, x| out.* = if (x <= 0.04045) x / 12.92 else std.math.pow(f32, (x + 0.055) / 1.055, 2.4);
    var lms = mul3(.{ .{ 0.41222147, 0.53633254, 0.05144599 }, .{ 0.21190350, 0.68069955, 0.10739696 }, .{ 0.08830246, 0.28171884, 0.62997870 } }, linear);
    for (&lms) |*v| v.* = std.math.cbrt(v.*);
    return mul3(.{ .{ 0.21045426, 0.79361779, -0.00407205 }, .{ 1.97799850, -2.42859221, 0.45059371 }, .{ 0.02590404, 0.78277177, -0.80867577 } }, lms);
}

// std140, set 1 binding 0. The image-size array uses a 16-byte stride.
// Origin 224:8, CurR 232:4, RingAlpha 236:4, RingCol 240:16, SheenCol 256:16.
pub const WaveUniforms = extern struct {
    image_sizes: [4]Vec4,
    rect_size: [2]f32,
    scale: f32,
    pad: f32 = 0,
    builtins: [36]f32 = @splat(0),
    origin: [2]f32,
    radius: f32,
    ring_alpha: f32,
    ring_col: Vec4,
    sheen_col: Vec4,
};
comptime {
    if (@sizeOf(WaveUniforms) != 272 or @offsetOf(WaveUniforms, "origin") != 224 or @offsetOf(WaveUniforms, "sheen_col") != 256) @compileError("theme wave std140 mismatch");
}
const Clip = struct { rect: Rect, radius: f32, parent: usize, key: u64, bounds: Box, mask: u64 = 0 };
const none = std.math.maxInt(usize);
const island_outer_clip = std.math.maxInt(usize) - 1;
const Item = struct {
    i: gpu.Instance,
    classes: u32,
    flags: u32 = 0,
    image: u64 = 0,
    effect: u64 = 0,
    blur: f32 = 0,
    clip: usize = none,
    area: Box,
    stops_start: usize = 0,
    stops_len: usize = 0,
    wave: usize = 0,
    textures: [2]u64 = .{ 0, 0 },
    revision: u64 = 0,
    sample_key: u64 = 0,
    region_slot: ?usize = null,
    uniform_blur: bool = false,
    // Keep the boundary with the commands, including when replaying an
    // island after the sidebar added a shadow in front of it.
    island_part: enum { none, button, progress, sidebar_nav, thread_list, file_highlight, file_action, title_control } = .none,
    // Zero denotes the list background. Running ink can change even
    // when the row and all of its neighbours have stayed in place.
    row_top: u16 = 0,
    sample_color: ?Vec4 = null,
    sample_change: ?Box = null,
    overlay_start: ?usize = null,
};
const Stamp = struct { key: u64, area: Box, hollow: Box = std.mem.zeroes(Box) };
const LensInput = struct { index: usize, stamp_index: usize, key: u64 };
const CachedEffect = struct {
    slot: usize,
    index: usize,
    sample_key: u64,
    pose_key: u64,
    bk_sig: u64,
    area: Box,
};
const EffectRecord = struct {
    slot: usize,
    index: usize,
    stamp_index: usize,
    sample_key: u64,
    pose_key: u64,
    bk_sig: u64,
    area: Box,
    bk: gpu.Backdrop,
    sample: Box,
    sample_input_idx: ?usize,
};
const max_cached_effects = 16;

fn findPrevEffect(prev: []const CachedEffect, slot: usize) ?CachedEffect {
    for (prev) |pe| {
        if (pe.slot == slot) return pe;
    }
    return null;
}

pub const ScrollBlit = struct {
    pub const prefetch_px = 256;

    fn bandHeight(view: Box) i32 {
        if (comptime @hasDecl(R, "scrollBandHeight")) return @intCast(R.scrollBandHeight(@intCast(view.right - view.left)));
        return prefetch_px;
    }

    first: usize,
    end: usize,
    rect: Box,
    scroll_y_px: i32,
    content_key: u64,
    clip: usize = none,
    // Only opt in when the rest of the foreground is cheap to replay.
    // A sidebar, for example, can have an entire chat painted after it.
    recompose_window: bool = false,
    // The visible rows can change while scrolling, even at the same offset.
    live: bool = false,
    sidebar: bool = false,
    row_clip: usize = none,
    // The composer covers the last few rows at the live tail. Reserve
    // space for them without extending paint, hit testing or glass inputs.
    max_bottom: i32 = 0,
    // At the very top the list stops painting under the header. Preserve
    // that clip and use the same physical row for the first line.
    min_top: ?i32 = null,
    decoration_tick: ?f64 = null,
    scroll_transition: bool = false,
    activity_len: usize = 0,
    navigation_len: usize = 0,
    activity_shadow_len: usize = 0,
    // Original scene indices, before replacing the list with ring quads.
    foreground: ?struct { dock: usize, header: usize } = null,
    header_stats: ?struct { first: usize, end: usize } = null,
    workspace: ?struct { first: usize, end: usize } = null,

    fn ringTop(sb: ScrollBlit, view: Box) i32 {
        return @min(sb.min_top orelse view.top, view.top);
    }

    fn ringY(sb: ScrollBlit, view: Box) i32 {
        return sb.scroll_y_px +| (view.top - sb.ringTop(view));
    }

    fn ringHeight(sb: ScrollBlit, r: *const R, view: Box) u32 {
        const h: u32 = @intCast(view.bottom - view.top);
        if (comptime !@hasDecl(R, "scrollRingHeight")) return h;
        const extra: u32 = @intCast(@max(0, sb.max_bottom - view.bottom) + (view.top - sb.ringTop(view)));
        return r.scrollRingHeight(@intCast(view.right - view.left), h, extra, sb.decoration_tick != null);
    }
};

// Align bands to the content, so a scroll only shifts the index of an unchanged band.
const ScrollBands = struct {
    const count = 64;
    const Keys = [count + 1]u64; // Both ends of the viewport can cut through a band.
    const Ink = [count + 1]Box;
    keys: Keys = @splat(0),
    height: i32,
    phase: i32,
    first: i32,
    len: i32,
    row_clip: usize,

    fn init(view: Box, y: i32, row_clip: usize) ScrollBands {
        const h = view.bottom - view.top;
        const height = @max(if (row_clip == none) @as(i32, 32) else ScrollBlit.bandHeight(view), @divFloor(h + count - 1, count));
        const phase = @mod(y, height);
        return .{ .height = height, .phase = phase, .first = @divFloor(y, height), .len = @divFloor(h + phase + height - 1, height), .row_clip = row_clip };
    }

    fn extent(b: *const ScrollBands, view: Box) Box {
        if (b.row_clip == none) return view;
        var area = view;
        area.top -= b.phase;
        area.bottom = area.top + b.len * b.height;
        return area;
    }

    // Ignore f32 translation noise only in the cache key, never in the draw list.
    fn localY(v: f32) f32 {
        return @round(v * 256) / 256;
    }

    fn include(b: *ScrollBands, s: *const Scene, r: *R, sigs: Scene.AtlasSigs, y: i32, view: Box, item: Item, ink: ?*Ink) void {
        const area = item.area.intersect(b.extent(view));
        if (area.empty()) return;
        var visible = area;
        // Keep subpixel coordinates local even on very long timelines.
        var it = item;
        it.clip = none;
        Scene.translateItem(&it, 0, -item.area.top);
        if (it.i.transform0[3] != 0) {
            it.i.transform1[2] = localY(it.i.transform1[2]);
        } else {
            it.i.rect[1] = localY(it.i.rect[1]);
            if (it.i.params[0] == 1) it.i.uv[1] = localY(it.i.uv[1]);
            if (it.classes == 4 and (it.i.params[2] == 4 or it.i.params[2] == 5)) {
                // A horizontal sheen may use screen y=0 for both endpoints.
                const flat = it.i.grad[1] == it.i.grad[3];
                it.i.grad[1] = if (flat) 0 else localY(it.i.grad[1]);
                it.i.grad[3] = if (flat) 0 else localY(it.i.grad[3]);
            }
        }
        var key = hash(s.keyWithSigs(r, &it, sigs), @as(i64, item.area.top) + y);
        // Table and code block clips travel with their rows. A stationary clip
        // cutting the same item changes its relative coordinates instead.
        var idx = item.clip;
        while (idx != none and idx != b.row_clip) {
            const clip = s.clips.items[idx];
            const clip_box = bounds(clip.rect, 0);
            visible = visible.intersect(clip_box);
            if (visible.empty()) return;
            idx = clip.parent;
            // Only this clip can affect the key here. The viewport ancestors are removed in the ring.
            if (std.meta.eql(clip_box.intersect(item.area), item.area) and Scene.opaqueClip(clip, item.area)) continue;
            var rect = clip.rect;
            rect[1] = localY(rect[1] - number(item.area.top));
            key = hash(hash(key, rect), clip.radius);
        }
        const start: usize = @intCast(@divFloor(visible.top - view.top + b.phase, b.height));
        const end: usize = @intCast(@divFloor(visible.bottom - 1 - view.top + b.phase, b.height) + 1);
        for (b.keys[start..end], start..) |*k, i| {
            k.* = hash(k.*, key);
            if (ink) |boxes| {
                const top = view.top + @as(i32, @intCast(i)) * b.height - b.phase;
                var part = visible.intersect(view);
                part.top = @max(part.top, top);
                part.bottom = @min(part.bottom, top + b.height);
                if (!part.empty()) boxes[i] = if (boxes[i].empty()) part else combine(boxes[i], part);
            }
        }
    }

    fn changes(b: *const ScrollBands, old: *const ScrollBands, a: A, damage: *std.ArrayList(Box), view: Box) !void {
        const extent_box = b.extent(view);
        for (b.keys[0..@intCast(b.len)], 0..) |key, i| {
            const idx: i32 = @intCast(i);
            const top = idx * b.height - b.phase;
            const prev = idx + b.first - old.first;
            if (prev >= 0 and prev < old.len and key == old.keys[@intCast(prev)]) continue;
            try addArea(a, damage, .{ .left = 0, .right = view.right, .top = @max(extent_box.top, top), .bottom = @min(extent_box.bottom, top + b.height) });
        }
    }
};

// Short replies can sit on opposite sides of an otherwise empty column.
// Track a bounded number of bands so their bounding box doesn't make the
// entire column dirty. Dense text keeps the single-rectangle fast path.
const ScrollCoverage = struct {
    const capacity = 4;
    // The last slot is reserved for content under the composer. It must
    // stay separate until the sample's dependencies have been computed.
    boxes: [capacity + 1]Box = @splat(std.mem.zeroes(Box)),
    count: usize = 1,
    sample_top: i32 = std.math.maxInt(i32),

    fn include(c: *ScrollCoverage, view: Box, area: Box) void {
        var hit = view.intersect(area);
        if (hit.bottom > c.sample_top and !hit.empty()) {
            var under = hit;
            under.top = @max(hit.top, c.sample_top);
            const slot = &c.boxes[capacity];
            slot.* = if (slot.empty()) under else combine(slot.*, under);
            hit.bottom = c.sample_top;
        }
        if (hit.empty()) return;
        const stride = @divTrunc(view.bottom - view.top + capacity - 1, capacity);
        var band: usize = @intCast(@divTrunc(hit.top - view.top, stride));
        var part = hit;
        while (part.top < hit.bottom) : (band += 1) {
            part.bottom = @min(hit.bottom, view.top + @as(i32, @intCast(band + 1)) * stride);
            const box = &c.boxes[band];
            box.* = if (box.empty()) part else combine(box.*, part);
            part.top = part.bottom;
        }
    }

    fn finish(c: *ScrollCoverage) void {
        var whole = std.mem.zeroes(Box);
        var pixels: i64 = 0;
        var n: usize = 0;
        for (c.boxes[0..capacity]) |box| {
            if (box.empty()) continue;
            whole = if (whole.empty()) box else combine(whole, box);
            pixels += box.pixels();
            c.boxes[n] = box;
            n += 1;
        }
        if (whole.pixels() - pixels >= @max(65_536, @divTrunc(whole.pixels(), 3))) {
            c.count = n;
        } else c.boxes[0] = whole;
        if (!c.boxes[capacity].empty()) {
            if (n == 0) c.count = 0;
            c.boxes[c.count] = c.boxes[capacity];
            c.count += 1;
        }
    }
};

pub const Cache = struct {
    allocator: A,
    previous: std.ArrayList(Stamp) = .empty,
    captured_prefix: std.ArrayList(Stamp) = .empty,
    captured_content: ?u64 = null,
    stale_prefix: std.ArrayList(Box) = .empty,
    full: ?u64 = null,
    prefix: ?u64 = null,
    prefix_content: ?u64 = null,
    overlay_underlay: ?u64 = null,
    menu_base: bool = false,
    glass_count: usize = 0,
    lens_input: ?LensInput = null,
    prev_effects: [max_cached_effects]CachedEffect = undefined,
    prev_effect_count: usize = 0,
    scroll_blit_key: ?u64 = null,
    scroll_blit_rect: Box = std.mem.zeroes(Box),
    scroll_blit_y: i32 = 0,
    scroll_blit_ring_y: u32 = 0,
    scroll_blit_ring_h: u32 = 0,
    scroll_blit_valid: bool = false,
    scroll_bands: ?ScrollBands = null,
    scratch: std.heap.ArenaAllocator.State = .{},
    base: ?u64 = null,
    submissions: u64 = 0,
    last_renderer: ?*R = null,
    last_submission: u64 = 0,
    last_damage_rects: u32 = 0,
    tick_fn: ?*const fn () i64 = null,
    last_diff_ticks: i64 = 0,
    last_compile_ticks: i64 = 0,
    last_submit_ticks: i64 = 0,
    pub fn deinit(c: *Cache) void {
        var scratch = c.scratch.promote(c.allocator);
        scratch.deinit();
        c.previous.deinit(c.allocator);
        c.captured_prefix.deinit(c.allocator);
        c.stale_prefix.deinit(c.allocator);
    }
};
pub const Atlases = struct {
    mask: u64 = 0,
    color: u64 = 0,
    // Borrowed from the text engine between prepare() and render() only.
    coverage: []const u8 = &.{},
    rgba: []const u8 = &.{},
    mask_size: [2]u32 = .{ 1, 1 },
    color_size: [2]u32 = .{ 1, 1 },
    // Append-only sheets retain their first handle as a content identity
    // across growth. Mutable sheets can invalidate existing quads via version.
    mask_identity: ?u64 = null,
    color_identity: ?u64 = null,
    version: u64 = 0,
};
pub const OverlayPose = struct {
    start_item: usize,
    end_item: usize,
    start_clip: usize,
    end_clip: usize,
    tx: f32 = 0,
    ty: f32 = 0,
    sx: f32 = 1,
    sy: f32 = 1,
    pivot_x: f32 = 0,
    pivot_y: f32 = 0,
    opacity: f32 = 1,

    pub fn isIdentity(p: OverlayPose) bool {
        return p.tx == 0 and p.ty == 0 and p.sx == 1 and p.sy == 1 and p.opacity >= 0.9999;
    }
};
pub const IslandData = struct {
    items: []Item = &.{},
    clips: []Clip = &.{},
    stops: []Stop = &.{},
    stamps: []Stamp = &.{},
    stamps_sigs: ?Scene.AtlasSigs = null,
    // Retain only handle IDs. Textures remain owned by the renderer and can
    // be evicted independently while an island is offscreen.
    image_handles: []u64 = &.{},

    pub fn deinit(self: *IslandData, a: A) void {
        if (self.items.len > 0) a.free(self.items);
        if (self.clips.len > 0) a.free(self.clips);
        if (self.stops.len > 0) a.free(self.stops);
        if (self.stamps.len > 0) a.free(self.stamps);
        if (self.image_handles.len > 0) a.free(self.image_handles);
        self.* = .{};
    }
};

const CachedRun = struct {
    first: usize,
    end: usize,
    data: *IslandData,
    owner_alloc: A,
};

pub const Scene = struct {
    a: A,
    width: u32,
    height: u32,
    clear: Vec4,
    atlases: Atlases = .{},
    items: std.ArrayList(Item) = .empty,
    clips: std.ArrayList(Clip) = .empty,
    stops: std.ArrayList(Stop) = .empty,
    waves: std.ArrayList(WaveUniforms) = .empty,
    cached_runs: std.ArrayList(CachedRun) = .empty,
    active_clip: usize = none,
    // Boundary before a moving list. Retain the window chrome here while
    // scrolling, even when a later glass layer needs a new sample every frame.
    scroll_base: ?usize = null,
    scroll_blit: ?ScrollBlit = null,
    sidebar_activity: ?struct { first: usize, end: usize } = null,
    sample_change: ?Box = null,
    moving_column: ?struct { first: usize, right: i32 } = null,
    overlay_pose: ?OverlayPose = null,
    overlay_rows: ?struct { first: usize, end: usize, viewport: Box } = null,

    // Running count of animating stream-reveal glyphs in this frame for adaptive tap/mosaic budgeting.
    stream_reveal_glyphs: u32 = 0,
    pub fn init(a: A, w: u32, h: u32, clear: Vec4) Scene {
        return .{ .a = a, .width = w, .height = h, .clear = clear };
    }
    /// Reuse the root draw lists across frames. A text-heavy view can append
    /// thousands of quads. Growing those lists inside the input/selection
    /// arena would pin all intermediate allocations until the next frame.
    pub fn reset(s: *Scene, w: u32, h: u32, clear: Vec4) void {
        var fresh = init(s.a, w, h, clear);
        inline for (.{ "items", "clips", "stops", "waves", "cached_runs" }) |field| {
            const list = &@field(s, field);
            const stride = @sizeOf(std.meta.Elem(@TypeOf(list.items)));
            if (list.capacity > (512 * 1024) / stride and list.items.len < list.capacity / 4) {
                list.clearAndFree(s.a);
            } else {
                list.clearRetainingCapacity();
            }
            @field(fresh, field) = list.*;
        }
        s.* = fresh;
    }
    pub fn deinit(s: *Scene) void {
        s.items.deinit(s.a);
        s.clips.deinit(s.a);
        s.stops.deinit(s.a);
        s.waves.deinit(s.a);
        s.cached_runs.deinit(s.a);
    }
    pub fn activeClipKey(s: *const Scene) u64 {
        return if (s.active_clip == none) 0 else s.clips.items[s.active_clip].key;
    }
    pub fn captureIsland(
        s: *Scene,
        a: A,
        first_item: usize,
        first_clip: usize,
        first_stop: usize,
        first_wave: usize,
        outer_clip: usize,
    ) !?IslandData {
        if (s.waves.items.len != first_wave or s.active_clip != outer_clip) return null;
        if (first_item > s.items.items.len or first_clip > s.clips.items.len or first_stop > s.stops.items.len) return null;
        const src_items = s.items.items[first_item..];
        const src_clips = s.clips.items[first_clip..];
        const src_stops = s.stops.items[first_stop..];
        var image_count: usize = 0;
        for (src_items) |it| {
            if (it.effect != 0 or it.overlay_start != null) return null;
            if (it.clip != none and it.clip != outer_clip and it.clip < first_clip) return null;
            if (it.stops_len > 0 and it.stops_start < first_stop) return null;
            for ([_]u64{ it.image, it.textures[0], it.textures[1] }) |handle| {
                if (handle != 0) image_count += 1;
            }
        }
        for (src_clips) |cl| {
            if (cl.parent != none and cl.parent != outer_clip and cl.parent < first_clip) return null;
        }
        var out: IslandData = .{};
        errdefer out.deinit(a);
        if (image_count != 0) out.image_handles = try a.alloc(u64, image_count);
        var image_idx: usize = 0;
        if (src_items.len > 0) {
            out.items = try a.alloc(Item, src_items.len);
            for (src_items, out.items) |src, *dst| {
                if (image_count != 0) {
                    for ([_]u64{ src.image, src.textures[0], src.textures[1] }) |handle| {
                        if (handle == 0) continue;
                        out.image_handles[image_idx] = handle;
                        image_idx += 1;
                    }
                }
                dst.* = src;
                dst.clip = if (src.clip == outer_clip)
                    island_outer_clip
                else if (src.clip == none)
                    none
                else
                    src.clip - first_clip;
                if (src.stops_len > 0) dst.stops_start = src.stops_start - first_stop;
            }
        }
        if (src_clips.len > 0) {
            out.clips = try a.alloc(Clip, src_clips.len);
            for (src_clips, out.clips) |src, *dst| {
                dst.* = src;
                dst.parent = if (src.parent == outer_clip)
                    island_outer_clip
                else if (src.parent == none)
                    none
                else
                    src.parent - first_clip;
            }
        }
        if (src_stops.len > 0) {
            out.stops = try a.dupe(Stop, src_stops);
        }
        return out;
    }

    pub fn registerCachedRun(s: *Scene, owner_alloc: A, first: usize, end: usize, data: *IslandData) !void {
        if (end <= first or data.image_handles.len != 0) return;
        try s.cached_runs.append(s.a, .{ .first = first, .end = end, .data = data, .owner_alloc = owner_alloc });
    }

    pub fn replayIsland(s: *Scene, owner_alloc: A, data: *IslandData) !void {
        const base_item = s.items.items.len;
        const base_clip = s.clips.items.len;
        const base_stop = s.stops.items.len;
        const outer_clip = s.active_clip;
        if (data.stops.len > 0) try s.stops.appendSlice(s.a, data.stops);
        if (data.clips.len > 0) {
            try s.clips.ensureUnusedCapacity(s.a, data.clips.len);
            for (data.clips) |src| {
                var cl = src;
                cl.parent = if (src.parent == island_outer_clip)
                    outer_clip
                else if (src.parent == none)
                    none
                else
                    base_clip + src.parent;
                s.clips.appendAssumeCapacity(cl);
            }
        }
        if (data.items.len > 0) {
            try s.items.ensureUnusedCapacity(s.a, data.items.len);
            for (data.items) |src| {
                var it = src;
                it.clip = if (src.clip == island_outer_clip)
                    outer_clip
                else if (src.clip == none)
                    none
                else
                    base_clip + src.clip;
                if (src.stops_len > 0) it.stops_start = base_stop + src.stops_start;
                s.items.appendAssumeCapacity(it);
            }
            if (data.image_handles.len == 0) {
                try s.cached_runs.append(s.a, .{
                    .first = base_item,
                    .end = base_item + data.items.len,
                    .data = data,
                    .owner_alloc = owner_alloc,
                });
            }
        }
    }
    fn addClip(s: *Scene, a: A, parent: usize, q: Rect, radius: f32) !usize {
        const clip_key = hash(hash(if (parent == none) 0 else s.clips.items[parent].key, q), radius);
        const parent_bounds = if (parent == none) Box.full(s.width, s.height) else s.clips.items[parent].bounds;
        try s.clips.append(a, .{ .rect = q, .radius = radius, .parent = parent, .key = clip_key, .bounds = parent_bounds.intersect(bounds(q, 0)) });
        return s.clips.items.len - 1;
    }
    pub fn pushClip(s: *Scene, q: Rect, radius: f32) !void {
        s.active_clip = try s.addClip(s.a, s.active_clip, q, radius);
    }
    pub fn popClip(s: *Scene) !void {
        if (s.active_clip == none) return error.ClipUnderflow;
        s.active_clip = s.clips.items[s.active_clip].parent;
    }
    /// Update a previously pushed clip rectangle and refresh derived bounds/keys
    /// for it and any descendant clips pushed after `clip_idx`.
    pub fn updateClipRect(s: *Scene, clip_idx: usize, q: Rect) void {
        if (clip_idx >= s.clips.items.len) return;
        const full = Box.full(s.width, s.height);
        const root_clip = &s.clips.items[clip_idx];
        root_clip.rect = q;
        root_clip.key = hash(hash(if (root_clip.parent == none) 0 else s.clips.items[root_clip.parent].key, q), root_clip.radius);
        const root_parent = if (root_clip.parent == none) full else s.clips.items[root_clip.parent].bounds;
        root_clip.bounds = root_parent.intersect(bounds(q, 0));
        for (s.clips.items[clip_idx + 1 ..]) |*child| {
            const p_bounds = if (child.parent == none) full else s.clips.items[child.parent].bounds;
            const p_key = if (child.parent == none) 0 else s.clips.items[child.parent].key;
            child.bounds = p_bounds.intersect(bounds(child.rect, 0));
            child.key = hash(hash(p_key, child.rect), child.radius);
        }
    }
    /// Materialize a deferred overlay pose onto its recorded items and clips.
    pub fn materializeOverlayPose(s: *Scene) void {
        const op = s.overlay_pose orelse return;
        s.overlay_pose = null;
        if (op.start_item <= s.items.items.len and op.start_clip <= s.clips.items.len) {
            s.applyPoseAndOpacity(op.start_item, op.start_clip, op.tx, op.ty, op.sx, op.sy, op.pivot_x, op.pivot_y, op.opacity);
        }
    }
    /// Append an independent overlay in paint order after the workbench.
    pub fn appendScene(s: *Scene, overlay: *const Scene) !void {
        s.materializeOverlayPose();
        try s.appendSceneRaw(overlay);
    }
    /// Append a non-modal overlay while deferring its uniform screen-space pose
    /// so layered GPU compositors can animate scale/translate/opacity without re-rasterizing.
    pub fn appendSceneWithPose(
        s: *Scene,
        overlay: *const Scene,
        tx: f32,
        ty: f32,
        sx: f32,
        sy: f32,
        pivot_x: f32,
        pivot_y: f32,
        opacity: f32,
    ) !void {
        const can_defer = s.overlay_pose == null and s.items.items.len > 0 and overlay.items.items.len > 0;
        if (!can_defer) {
            s.materializeOverlayPose();
            const first_item = s.items.items.len;
            const first_clip = s.clips.items.len;
            try s.appendSceneRaw(overlay);
            s.applyPoseAndOpacity(first_item, first_clip, tx, ty, sx, sy, pivot_x, pivot_y, opacity);
            return;
        }
        const start_item = s.items.items.len;
        const start_clip = s.clips.items.len;
        try s.appendSceneRaw(overlay);
        s.overlay_pose = .{
            .start_item = start_item,
            .end_item = s.items.items.len,
            .start_clip = start_clip,
            .end_clip = s.clips.items.len,
            .tx = tx,
            .ty = ty,
            .sx = sx,
            .sy = sy,
            .pivot_x = pivot_x,
            .pivot_y = pivot_y,
            .opacity = opacity,
        };
    }
    fn appendSceneRaw(s: *Scene, overlay: *const Scene) !void {
        const item_base = s.items.items.len;
        const clip_base = s.clips.items.len;
        const stop_base = s.stops.items.len;
        const wave_base = s.waves.items.len;
        try s.clips.ensureUnusedCapacity(s.a, overlay.clips.items.len);
        try s.items.ensureUnusedCapacity(s.a, overlay.items.items.len);
        try s.stops.ensureUnusedCapacity(s.a, overlay.stops.items.len);
        try s.waves.ensureUnusedCapacity(s.a, overlay.waves.items.len);
        if (overlay.overlay_rows) |rows| s.overlay_rows = .{ .first = item_base + rows.first, .end = item_base + rows.end, .viewport = rows.viewport };
        s.stops.appendSliceAssumeCapacity(overlay.stops.items);
        s.waves.appendSliceAssumeCapacity(overlay.waves.items);
        const full = Box.full(s.width, s.height);
        for (overlay.clips.items) |source| {
            var clip = source;
            if (clip.parent != none) clip.parent += clip_base;
            const parent_bounds = if (clip.parent == none) full else s.clips.items[clip.parent].bounds;
            clip.bounds = parent_bounds.intersect(bounds(clip.rect, 0));
            s.clips.appendAssumeCapacity(clip);
        }
        for (overlay.items.items) |source| {
            var it = source;
            it.overlay_start = item_base + (source.overlay_start orelse 0);
            if (it.clip != none) it.clip += clip_base;
            it.stops_start += stop_base;
            it.wave += wave_base;
            s.items.appendAssumeCapacity(it);
        }
    }
    fn item(s: *Scene, q: Rect, radius: f32, color: Vec4, classes: u32) !*Item {
        // Initialize the full instance in place, including slots reused after reset.
        const it = try s.items.addOne(s.a);
        it.* = .{
            .i = std.mem.zeroes(gpu.Instance),
            .classes = classes,
            .flags = @intFromBool(radius < 0),
            .clip = s.active_clip,
            .area = bounds(q, 1),
        };
        it.i.rect = q;
        it.i.radii = @splat(std.math.sign(radius) * @min(@abs(radius), @max(0, @min(q[2], q[3]) * 0.5)));
        it.i.color = color;
        it.i.params[3] = 1;
        it.i.transform0[0] = 1;
        it.i.transform1 = .{ 0, 1, 0, 3 };
        return it;
    }
    pub fn box(s: *Scene, q: Rect, radius: f32, color: Vec4) !void {
        _ = try s.item(q, radius, color, 2);
    }
    pub fn hole(s: *Scene, q: Rect, radius: f32) !void {
        const it = try s.item(q, radius, @splat(1), 2);
        it.flags |= 2;
    }
    pub fn border(s: *Scene, q: Rect, radius: f32, fill: Vec4, ink: Vec4, widths: Vec4, dashed: bool) !void {
        const it = try s.item(q, radius, fill, 4);
        it.i.border = ink;
        it.i.uv = widths;
        it.i.params[1] = number(@intFromBool(dashed));
        for (0..4) |j| it.i.inner[j] = std.math.sign(radius) * @max(0, @abs(radius) - @max(widths[j], widths[(j + 3) % 4]));
    }
    pub fn gradient(s: *Scene, q: Rect, radius: f32, radial: bool, axis: Vec4, colors: []const Stop) !void {
        const first = s.stops.items.len;
        try s.stops.appendSlice(s.a, colors);
        const it = try s.item(q, radius, @splat(0), 4);
        it.i.grad = axis;
        it.i.params[2] = if (radial) 8 else 4;
        it.stops_start = first;
        it.stops_len = colors.len;
        // For radial glows whose outer stop is transparent (alpha == 0), every pixel
        // beyond axis[2] * last_stop.at contributes strictly zero under Source-Over.
        // Tighten item.area to the non-zero disk bounding box (keeping rect intact).
        if (radial and colors.len > 0 and colors[colors.len - 1].color[3] == 0 and axis[2] > 0) {
            const r_eff = @max(@as(f32, 0), axis[2] * @max(@as(f32, 0), colors[colors.len - 1].at));
            const disk = bounds(.{ axis[0] - r_eff, axis[1] - r_eff, 2 * r_eff, 2 * r_eff }, 1);
            it.area = it.area.intersect(disk);
        }
    }
    pub fn linearOklab(s: *Scene, q: Rect, radius: f32, axis: Vec4, colors: []const Stop) !void {
        const first = s.stops.items.len;
        try s.gradient(q, radius, false, axis, colors);
        for (s.stops.items[first..]) |*st| st.spare = toLab(st.color);
        s.items.items[s.items.items.len - 1].i.params[2] = 5;
    }
    /// GPU conic-gradient rounded-rect stroke (params[1]=2, params[2]=6, Oklab interpolated).
    pub fn conicBorder(s: *Scene, q: Rect, radius: f32, width: f32, start_angle: f32, colors: []const Stop) !void {
        if (colors.len == 0 or width <= 0) return;
        const first = s.stops.items.len;
        try s.stops.appendSlice(s.a, colors);
        for (s.stops.items[first..]) |*st| st.spare = toLab(st.color);
        const it = try s.item(q, radius, @splat(0), 4);
        it.i.border = .{ 1, 1, 1, 1 };
        it.i.uv = @splat(width);
        it.i.params[1] = 2;
        it.i.params[2] = 6;
        it.i.grad = .{ q[0] + q[2] * 0.5, q[1] + q[3] * 0.5, start_angle, 0 };
        const abs_rad = @abs(radius);
        const sign_rad = std.math.sign(radius);
        for (0..4) |j| it.i.inner[j] = sign_rad * @max(0, abs_rad - width);
        it.stops_start = first;
        it.stops_len = colors.len;
    }
    pub const LiquidButtonDesc = struct {
        color: Vec4,
        color2_rgb: [3]f32,
        rim_strength: f32 = 0.55,
        border: Vec4 = @splat(0),
        border_width_px: f32 = 0,
        surface_rgb: [3]f32 = .{ 1, 1, 1 },
        light_mix: f32 = 0,
        light_dir: [2]f32 = .{ 0.707, -0.707 },
        scale: f32 = 1,
        press: f32 = 0,
        clear_hybrid: bool = false,
        dark: bool = false,
        inner_strength: f32 = 0.10,
        caustic_strength: f32 = 0.08,
        press_local: [2]f32 = .{ 0, 0 },
        glow_radius_px: f32 = 1,
        glow_amount: f32 = 0,
        light_radius_px: f32 = 1,
        light_alpha: f32 = 0,
    };

    /// Analytical Liquid Glass button/pill primitive (`params[0] == 7`),
    /// rendered in 1 draw call across D3D11, Vulkan, and macOS Core Animation.
    pub fn liquidButton(s: *Scene, q: Rect, radius: f32, desc: LiquidButtonDesc) !void {
        const it = try s.item(q, radius, desc.color, 256);
        it.flags |= gpu.liquid_button_batch;
        it.i.radii = .{ radius, desc.press_local[0], desc.press_local[1], @max(desc.light_radius_px, 1) };
        it.i.inner = .{
            @max(desc.scale, 0.5),
            std.math.clamp(desc.press, 0, 1),
            if (desc.clear_hybrid) 1 else 0,
            if (desc.clear_hybrid) (if (desc.dark) @as(f32, 1) else 0) else desc.inner_strength,
        };
        it.i.color = desc.color;
        it.i.color2 = .{ desc.color2_rgb[0], desc.color2_rgb[1], desc.color2_rgb[2], desc.rim_strength };
        it.i.border = desc.border;
        it.i.grad = .{ desc.surface_rgb[0], desc.surface_rgb[1], desc.surface_rgb[2], std.math.clamp(desc.light_mix, 0, 1) };
        it.i.uv = .{ desc.light_dir[0], desc.light_dir[1], @max(desc.glow_radius_px, 1), @max(desc.glow_amount, 0) };
        it.i.params = .{ 7, @max(desc.light_alpha, 0), @max(desc.border_width_px, 0), 1 };
        it.i.transform2 = .{ 0, 0, 0, @max(desc.caustic_strength, 0) };
        it.area = bounds(q, 2);
    }

    pub fn shadow(s: *Scene, q: Rect, radius: f32, ink: Vec4, sigma: f32, cutout: Rect, inset: bool) !void {
        const it = try s.item(q, radius, ink, 8);
        it.i.inner = @splat(radius);
        it.i.uv = cutout;
        it.i.params = .{ 1, number(@intFromBool(inset)), sigma, 1 };
        it.area = bounds(q, 3 * sigma + 1);
    }
    pub fn image(s: *Scene, q: Rect, radius: f32, handle: u64, uv: Vec4, revision: u64) !void {
        const it = try s.item(q, radius, @splat(1), 64);
        it.i.params[0] = 4;
        it.i.uv = uv;
        it.image = handle;
        it.revision = revision;
    }
    pub fn glyph(s: *Scene, q: Rect, pixels: Vec4, color: Vec4, is_color: bool) !void {
        const it = try s.item(q, 0, color, if (is_color) 64 else 16);
        it.i.params[0] = if (is_color) 3 else 2;
        it.i.uv = pixels;
        if (!is_color) {
            // DirectWrite 1.8 gamma coverage coefficients consumed by the fragment shader.
            it.i.radii = .{ 0.148054421, -0.894594550, 1.47590804, -0.324668258 };
            it.i.inner[0] = 1;
        }
    }
    pub fn maskQuad(s: *Scene, q: Rect, pixels: Vec4, ink: Vec4) !void {
        const it = try s.item(q, 0, ink, 16);
        it.i.params[0] = 2;
        it.i.uv = pixels;
    }
    /// Apply an affine pose to the last quad and publish its transformed damage bounds.
    pub fn transformLast(s: *Scene, row_x: [3]f32, row_y: [3]f32) void {
        const it = &s.items.items[s.items.items.len - 1];
        const q = it.i.rect;
        const x = row_x[0] * q[0] + row_x[1] * q[1] + row_x[2];
        const y = row_y[0] * q[0] + row_y[1] * q[1] + row_y[2];
        const xx = row_x[0] * q[2];
        const xy = row_x[1] * q[3];
        const yx = row_y[0] * q[2];
        const yy = row_y[1] * q[3];
        it.area = bounds(.{ x + @min(0, xx) + @min(0, xy), y + @min(0, yx) + @min(0, yy), @abs(xx) + @abs(xy), @abs(yx) + @abs(yy) }, 2);
        it.i.transform0 = row_x ++ [1]f32{1};
        it.i.transform1 = row_y ++ [1]f32{3};
        it.classes = 1;
    }

    /// Apply a screen-space 2D pose (scale about pivot + translate) and opacity multiplier
    /// to a contiguous range of recorded items and clips in device pixels.
    pub fn applyPoseAndOpacity(
        s: *Scene,
        first_item: usize,
        first_clip: usize,
        tx: f32,
        ty: f32,
        sx: f32,
        sy: f32,
        pivot_x: f32,
        pivot_y: f32,
        opacity: f32,
    ) void {
        const has_pose = tx != 0 or ty != 0 or sx != 1 or sy != 1;
        const op = std.math.clamp(opacity, 0, 1);
        const has_op = op < 0.9999;
        if (!has_pose and !has_op) return;
        const ox = pivot_x * (1 - sx) + tx;
        const oy = pivot_y * (1 - sy) + ty;
        const rad_scale = @min(@abs(sx), @abs(sy));
        if (has_pose) {
            const full = Box.full(s.width, s.height);
            for (s.clips.items[first_clip..]) |*clip| {
                clip.rect = .{
                    sx * clip.rect[0] + ox,
                    sy * clip.rect[1] + oy,
                    clip.rect[2] * sx,
                    clip.rect[3] * sy,
                };
                clip.radius *= rad_scale;
                clip.key = hash(hash(if (clip.parent == none) 0 else s.clips.items[clip.parent].key, clip.rect), clip.radius);
                const parent_bounds = if (clip.parent == none) full else s.clips.items[clip.parent].bounds;
                clip.bounds = parent_bounds.intersect(bounds(clip.rect, 0));
            }
        }
        for (s.items.items[first_item..]) |*it| {
            if (has_op) it.i.params[3] *= op;
            if (!has_pose) continue;
            if (it.effect == 1 or it.effect == 2) {
                it.i.rect = .{
                    sx * it.i.rect[0] + ox,
                    sy * it.i.rect[1] + oy,
                    it.i.rect[2] * sx,
                    it.i.rect[3] * sy,
                };
                for (&it.i.radii) |*r| r.* *= rad_scale;
                // Padded input belongs to the blur pass. Only the lens itself
                // writes pixels to the scene.
                it.area = bounds(it.i.rect, 2);
                continue;
            }
            const a = it.i.transform0[0];
            const b = it.i.transform0[1];
            const c = it.i.transform0[2];
            const d = it.i.transform1[0];
            const e = it.i.transform1[1];
            const f = it.i.transform1[2];
            const nx0 = sx * a;
            const nx1 = sx * b;
            const nx2 = sx * c + ox;
            const ny0 = sy * d;
            const ny1 = sy * e;
            const ny2 = sy * f + oy;
            it.i.transform0[0] = nx0;
            it.i.transform0[1] = nx1;
            it.i.transform0[2] = nx2;
            it.i.transform0[3] = 1;
            it.i.transform1[0] = ny0;
            it.i.transform1[1] = ny1;
            it.i.transform1[2] = ny2;
            const q = it.i.rect;
            const x = nx0 * q[0] + nx1 * q[1] + nx2;
            const y = ny0 * q[0] + ny1 * q[1] + ny2;
            const xx = nx0 * q[2];
            const xy = nx1 * q[3];
            const yx = ny0 * q[2];
            const yy = ny1 * q[3];
            const pad: f32 = if (it.i.params[0] == 1) 3 * it.i.params[2] + 2 else 2;
            it.area = bounds(.{
                x + @min(0, xx) + @min(0, xy),
                y + @min(0, yx) + @min(0, yy),
                @abs(xx) + @abs(xy),
                @abs(yx) + @abs(yy),
            }, pad);
            // Keep the original fractional transform and opacity for translation and
            // pure axis-aligned scale (e.g. modal/menu enter transitions). Only rotation/shear
            // needs the fully general uber-shader pipeline.
            // A second slide (e.g. the terminal prompt inside the stage slide)
            // already has local coordinates. Reclassifying it loses the paint type.
            if (nx1 != 0 or ny0 != 0) {
                it.classes = 1;
            } else if (it.classes & 1 == 0) {
                it.classes = gpu.translatedClass(it.classes);
            }
        }
    }

    /// Apply a button liquid swell/stretch pose to analytical surfaces (SDF glass,
    /// shadows, borders, gradients) while keeping pre-rasterized text glyphs and icons
    /// (`params[0] == 2 | 3`) at exact 1:1 native pixel scale with integer-snapped
    /// translation so hovering, pressing, or pulling never blurs button typography.
    pub fn applySharpContentPose(
        s: *Scene,
        first_item: usize,
        first_clip: usize,
        tx: f32,
        ty: f32,
        sx: f32,
        sy: f32,
        pivot_x: f32,
        pivot_y: f32,
    ) void {
        const has_pose = tx != 0 or ty != 0 or sx != 1 or sy != 1;
        if (!has_pose) return;
        const ox = pivot_x * (1 - sx) + tx;
        const oy = pivot_y * (1 - sy) + ty;
        const rad_scale = @min(@abs(sx), @abs(sy));
        const rdx: i32 = @intFromFloat(@round(tx));
        const rdy: i32 = @intFromFloat(@round(ty));
        const clip_sx = @max(@as(f32, 1), sx);
        const clip_sy = @max(@as(f32, 1), sy);
        const clip_ox = pivot_x * (1 - clip_sx) + number(rdx);
        const clip_oy = pivot_y * (1 - clip_sy) + number(rdy);
        const full = Box.full(s.width, s.height);
        for (s.clips.items[first_clip..]) |*clip| {
            clip.rect = .{
                clip_sx * clip.rect[0] + clip_ox,
                clip_sy * clip.rect[1] + clip_oy,
                clip.rect[2] * clip_sx,
                clip.rect[3] * clip_sy,
            };
            clip.radius *= @min(clip_sx, clip_sy);
            clip.key = hash(hash(if (clip.parent == none) 0 else s.clips.items[clip.parent].key, clip.rect), clip.radius);
            const parent_bounds = if (clip.parent == none) full else s.clips.items[clip.parent].bounds;
            clip.bounds = parent_bounds.intersect(bounds(clip.rect, 0));
        }
        for (s.items.items[first_item..]) |*it| {
            if (it.i.params[0] == 2 or it.i.params[0] == 3) {
                if (rdx != 0 or rdy != 0) translateItem(it, rdx, rdy);
                continue;
            }
            if (it.effect == 1 or it.effect == 2) {
                it.i.rect = .{
                    sx * it.i.rect[0] + ox,
                    sy * it.i.rect[1] + oy,
                    it.i.rect[2] * sx,
                    it.i.rect[3] * sy,
                };
                for (&it.i.radii) |*r| r.* *= rad_scale;
                it.area = bounds(it.i.rect, 2);
                continue;
            }
            const a = it.i.transform0[0];
            const b = it.i.transform0[1];
            const c = it.i.transform0[2];
            const d = it.i.transform1[0];
            const e = it.i.transform1[1];
            const f = it.i.transform1[2];
            const nx0 = sx * a;
            const nx1 = sx * b;
            const nx2 = sx * c + ox;
            const ny0 = sy * d;
            const ny1 = sy * e;
            const ny2 = sy * f + oy;
            it.i.transform0[0] = nx0;
            it.i.transform0[1] = nx1;
            it.i.transform0[2] = nx2;
            it.i.transform0[3] = 1;
            it.i.transform1[0] = ny0;
            it.i.transform1[1] = ny1;
            it.i.transform1[2] = ny2;
            const q = it.i.rect;
            const x = nx0 * q[0] + nx1 * q[1] + nx2;
            const y = ny0 * q[0] + ny1 * q[1] + ny2;
            const xx = nx0 * q[2];
            const xy = nx1 * q[3];
            const yx = ny0 * q[2];
            const yy = ny1 * q[3];
            const pad: f32 = if (it.i.params[0] == 1) 3 * it.i.params[2] + 2 else 2;
            it.area = bounds(.{
                x + @min(0, xx) + @min(0, xy),
                y + @min(0, yx) + @min(0, yy),
                @abs(xx) + @abs(xy),
                @abs(yx) + @abs(yy),
            }, pad);
            if (nx1 != 0 or ny0 != 0) {
                it.classes = 1;
            } else if (it.classes & 1 == 0) {
                it.classes = gpu.translatedClass(it.classes);
            }
        }
    }

    /// Translate all clips and items by an exact integer pixel offset without enabling
    /// affine transforms on axis-aligned primitives, preserving fast_ui / fast_grad / fast_shadow.
    fn translateInt(s: *Scene, dx: i32, dy: i32) void {
        if (dx == 0 and dy == 0) return;
        const tx = number(dx);
        const ty = number(dy);
        const full = Box.full(s.width, s.height);
        for (s.clips.items) |*clip| {
            clip.rect[0] += tx;
            clip.rect[1] += ty;
            clip.key = hash(hash(if (clip.parent == none) 0 else s.clips.items[clip.parent].key, clip.rect), clip.radius);
            const parent_bounds = if (clip.parent == none) full else s.clips.items[clip.parent].bounds;
            clip.bounds = parent_bounds.intersect(bounds(clip.rect, 0));
        }
        for (s.items.items) |*it| translateItem(it, dx, dy);
    }

    fn translateItem(it: *Item, dx: i32, dy: i32) void {
        const tx = number(dx);
        const ty = number(dy);
        if (it.i.transform0[3] == 0) {
            it.i.rect[0] += tx;
            it.i.rect[1] += ty;
            if (it.i.params[0] == 1) {
                // Shadow cutout rect.
                it.i.uv[0] += tx;
                it.i.uv[1] += ty;
            } else if (it.classes == 4) {
                if (it.i.params[2] == 4 or it.i.params[2] == 5) {
                    // Linear gradient endpoints (x0, y0, x1, y1).
                    it.i.grad[0] += tx;
                    it.i.grad[1] += ty;
                    it.i.grad[2] += tx;
                    it.i.grad[3] += ty;
                } else if (it.i.params[2] == 8 or it.i.params[2] == 6) {
                    // Radial / conic gradient center (cx, cy).
                    it.i.grad[0] += tx;
                    it.i.grad[1] += ty;
                }
            }
        } else {
            it.i.transform0[2] += tx;
            it.i.transform1[2] += ty;
        }
        it.area = .{
            .left = it.area.left + dx,
            .top = it.area.top + dy,
            .right = it.area.right + dx,
            .bottom = it.area.bottom + dy,
        };
    }

    pub fn backdropGlass(s: *Scene, q: Rect, radius: f32, p: theme.Palette, scale: f32) !void {
        if (p.glass_level <= 0.005) return s.box(q, radius, theme.withAlpha(theme.settingsSheetBase(p), 1));
        if (scale <= 0) return error.InvalidScale;
        var glass = theme.settingsGlass(p, @min(q[2], q[3]), scale);
        const clear_mode = glass.blur <= 0.001;
        const max_bezel: f32 = if (clear_mode) 15.0 else 20.0;
        const rad_scale: f32 = if (clear_mode) 1.15 else 1.35;
        const bezel = @min(glass.lens[0], @min(max_bezel * scale, @max(@as(f32, 7.0) * scale, radius * rad_scale)));
        glass.lens[0] = bezel;
        glass.lens[1] = @min(bezel * (if (clear_mode) @as(f32, 1.70) else 1.65), @min(q[2], q[3]) * 0.38);
        try s.backdropGlassLens(q, radius, glass);
        try s.opticalSheen(q, radius, glass.sheen, @splat(0), scale);
    }

    /// Record the cached backdrop effect. Surface optics are separate draws in the suffix.
    pub fn backdropGlassLens(s: *Scene, q: Rect, radius: f32, glass: theme.GlassMaterial) !void {
        const it = try s.item(q, radius, glass.tint, 1);
        it.i.params[0] = 6;
        it.effect = 1;
        it.blur = glass.blur;
        it.i.inner = glass.lens;
        it.i.grad[0] = glass.scale;
        it.i.color2 = glass.tone;
        it.i.border = .{ glass.light_dir[0], glass.light_dir[1], glass.crystal, @max(0, glass.dispersion) };
    }

    /// The menu moves inside this envelope. Keep its sample grid fixed so
    /// changing opacity, scale or corner radius cannot shimmer or reblur it.
    pub fn menuGlass(s: *Scene, q: Rect, radius: f32, glass: theme.GlassMaterial, travel: f32) !void {
        try s.backdropGlassLens(q, radius, glass);
        // For effects compile() replaces UVs with the resolved texture mapping.
        s.items.items[s.items.items.len - 1].i.uv = .{ q[0], q[1] - travel, q[2], q[3] + 2 * travel };
    }

    pub fn opticalSheen(s: *Scene, q: Rect, radius: f32, sheen: Vec4, edge: Vec4, scale: f32) !void {
        if (sheen[3] == 0 and edge[3] == 0) return;
        try s.pushClip(q, radius);
        defer s.popClip() catch unreachable;
        const empty = theme.withAlpha(edge, 0);
        const h = @min(q[3] * 0.44, 72 * scale);
        if (sheen[3] > 0 and h > 4 * scale) try s.gradient(.{ q[0], q[1], q[2], h }, 0, false, .{ q[0], q[1], q[0], q[1] + h }, &.{ .{ .at = 0, .color = sheen }, .{ .at = 0.45, .color = theme.withAlpha(sheen, sheen[3] * 0.42) }, .{ .at = 1, .color = theme.withAlpha(sheen, 0) } });
        if (edge[3] == 0) return;
        const inset = @min(radius * 0.52, 10 * scale);
        const left = q[0] + inset;
        const right = q[0] + q[2] - inset;
        if (right - left > 8 * scale) {
            try s.gradient(.{ left, q[1] + 0.5 * scale, right - left, scale }, 0.5 * scale, false, .{ left, 0, right, 0 }, &.{ .{ .at = 0, .color = empty }, .{ .at = 0.14, .color = edge }, .{ .at = 0.58, .color = theme.withAlpha(edge, edge[3] * 0.82) }, .{ .at = 0.88, .color = theme.withAlpha(edge, edge[3] * 0.52) }, .{ .at = 1, .color = empty } });
            if (q[3] > 26 * scale) try s.gradient(.{ left, q[1] + q[3] - 1.3 * scale, right - left, 0.8 * scale }, 0.4 * scale, false, .{ left, 0, right, 0 }, &.{ .{ .at = 0, .color = empty }, .{ .at = 0.24, .color = theme.withAlpha(edge, edge[3] * 0.30 * 0.65) }, .{ .at = 0.72, .color = theme.withAlpha(edge, edge[3] * 0.30) }, .{ .at = 1, .color = empty } });
        }
        const side = @min(q[3] - 2 * inset, @max(0.64 * q[3], 24 * scale));
        const top = q[1] + inset;
        if (side > 10 * scale and q[2] > 24 * scale) {
            try s.gradient(.{ q[0] + 0.5 * scale, top, scale, side }, 0.5 * scale, false, .{ 0, top, 0, top + side }, &.{ .{ .at = 0, .color = empty }, .{ .at = 0.14, .color = theme.withAlpha(edge, edge[3] * 0.68) }, .{ .at = 0.62, .color = theme.withAlpha(edge, edge[3] * 0.68 * 0.42) }, .{ .at = 1, .color = empty } });
            const r_top = q[1] + q[3] - inset - side;
            try s.gradient(.{ q[0] + q[2] - 1.5 * scale, r_top, scale, side }, 0.5 * scale, false, .{ 0, r_top, 0, r_top + side }, &.{ .{ .at = 0, .color = empty }, .{ .at = 0.38, .color = theme.withAlpha(edge, edge[3] * 0.44 * 0.55) }, .{ .at = 0.86, .color = theme.withAlpha(edge, edge[3] * 0.44) }, .{ .at = 1, .color = empty } });
        }
    }
    pub fn backdropBlur(s: *Scene, q: Rect, radius: f32, sigma: f32) !void {
        const it = try s.item(q, radius, .{ 1, 1, 0, 1 }, 1);
        it.effect = 2;
        it.i.params[0] = 6;
        it.blur = @max(0, sigma);
    }
    /// Geometry is in device pixels. Scale preserves the shader's 14 DIP feather at any DPI.
    pub fn themeWave(s: *Scene, new: u64, old: u64, origin: [2]f32, radius: f32, alpha: f32, ring: Vec4, sheen: Vec4, revision: u64, scale: f32) !void {
        if (scale <= 0) return error.InvalidScale;
        const w = number(s.width);
        const h = number(s.height);
        const idx = s.waves.items.len;
        try s.waves.append(s.a, .{ .image_sizes = .{ .{ w, h, 0, 0 }, .{ w, h, 0, 0 }, @splat(0), @splat(0) }, .rect_size = .{ w / scale, h / scale }, .scale = scale, .origin = .{ origin[0] / scale, origin[1] / scale }, .radius = radius / scale, .ring_alpha = alpha, .ring_col = ring, .sheen_col = sheen });
        const it = try s.item(.{ 0, 0, w, h }, 0, @splat(0), 1);
        it.i.params[0] = 6;
        it.effect = 3;
        it.wave = idx;
        it.textures = .{ new, old };
        it.revision = revision;
    }
    const AtlasSigs = struct { mask: u64, color: u64 };
    fn computeAtlasSigs(s: *const Scene) AtlasSigs {
        var mh = std.hash.Wyhash.init(0x6d61736b);
        const mid = s.atlases.mask_identity orelse s.atlases.mask;
        mh.update(std.mem.asBytes(&mid));
        if (s.atlases.mask_identity == null) mh.update(std.mem.asBytes(&s.atlases.mask_size));
        mh.update(std.mem.asBytes(&s.atlases.version));

        var ch = std.hash.Wyhash.init(0x636f6c72);
        const cid = s.atlases.color_identity orelse s.atlases.color;
        ch.update(std.mem.asBytes(&cid));
        if (s.atlases.color_identity == null) ch.update(std.mem.asBytes(&s.atlases.color_size));
        ch.update(std.mem.asBytes(&s.atlases.version));
        return .{ .mask = mh.final(), .color = ch.final() };
    }
    fn key(s: *Scene, r: *R, it: *const Item) u64 {
        return s.keyWithSigs(r, it, s.computeAtlasSigs());
    }
    fn keyWithSigs(s: *const Scene, r: *R, it: *const Item, sigs: AtlasSigs) u64 {
        const clip_key: u64 = if (it.clip != none) s.clips.items[it.clip].key else 0x9e3779b97f4a7c15;
        if (it.effect == 0 and it.flags == 0 and it.image == 0 and it.stops_len == 0) {
            if (it.classes == 16 and it.i.params[0] == 2 and it.i.transform0[3] == 0) {
                const FastGlyph = extern struct {
                    rect: [4]f32,
                    color: [4]f32,
                    uv: [4]f32,
                    opacity: f32,
                    gamma_flag: f32,
                    clip_key: u64,
                    atlas_sig: u64,
                };
                const fg = FastGlyph{
                    .rect = it.i.rect,
                    .color = it.i.color,
                    .uv = it.i.uv,
                    .opacity = it.i.params[3],
                    .gamma_flag = it.i.inner[0],
                    .clip_key = clip_key,
                    .atlas_sig = sigs.mask,
                };
                return std.hash.Wyhash.hash(0x16a1b2c3d4e5f601, std.mem.asBytes(&fg));
            }
            if (it.classes == 17 and it.i.params[0] == 2 and it.i.transform0[3] != 0 and
                it.i.transform0[0] == 1 and it.i.transform0[1] == 0 and
                it.i.transform1[0] == 0 and it.i.transform1[1] == 1 and
                it.i.transform2[0] == 0 and it.i.transform2[1] == 0 and it.i.transform2[2] == 0)
            {
                const FastTransGlyph = extern struct {
                    rect: [4]f32,
                    color: [4]f32,
                    uv: [4]f32,
                    opacity: f32,
                    gamma_flag: f32,
                    tx: f32,
                    ty: f32,
                    clip_key: u64,
                    atlas_sig: u64,
                };
                const fg = FastTransGlyph{
                    .rect = it.i.rect,
                    .color = it.i.color,
                    .uv = it.i.uv,
                    .opacity = it.i.params[3],
                    .gamma_flag = it.i.inner[0],
                    .tx = it.i.transform0[2],
                    .ty = it.i.transform1[2],
                    .clip_key = clip_key,
                    .atlas_sig = sigs.mask,
                };
                return std.hash.Wyhash.hash(0x17a1b2c3d4e5f602, std.mem.asBytes(&fg));
            }
            if (it.classes == 2 and it.i.params[0] == 0 and it.i.params[1] == 0 and it.i.params[2] == 0 and it.i.transform0[3] == 0) {
                const FastBox = extern struct {
                    rect: [4]f32,
                    radii: [4]f32,
                    color: [4]f32,
                    opacity: f32,
                    _pad: u32 = 0,
                    clip_key: u64,
                };
                const fb = FastBox{
                    .rect = it.i.rect,
                    .radii = it.i.radii,
                    .color = it.i.color,
                    .opacity = it.i.params[3],
                    .clip_key = clip_key,
                };
                return std.hash.Wyhash.hash(0x02a1b2c3d4e5f603, std.mem.asBytes(&fb));
            }
        }
        var h = std.hash.Wyhash.init(0);
        h.update(std.mem.asBytes(&it.i));
        const meta = extern struct {
            classes: u32,
            flags: u32,
            blur: f32,
            _pad: u32 = 0,
            image: u64,
            effect: u64,
            textures: [2]u64,
            revision: u64,
        }{
            .classes = it.classes,
            .flags = it.flags,
            .blur = it.blur,
            .image = it.image,
            .effect = it.effect,
            .textures = it.textures,
            .revision = it.revision,
        };
        h.update(std.mem.asBytes(&meta));
        if (it.image != 0 or it.textures[0] != 0 or it.textures[1] != 0) {
            for ([_]u64{ it.image, it.textures[0], it.textures[1] }) |handle| {
                if (handle != 0) {
                    const rev: u64 = if (r.resources.textures.getPtr(handle)) |entry| entry.revision else std.math.maxInt(u64);
                    h.update(std.mem.asBytes(&rev));
                }
            }
        }
        if (it.clip != none) h.update(std.mem.asBytes(&s.clips.items[it.clip].key));
        if (it.i.params[0] == 2 or it.i.params[0] == 3) {
            const sig = if (it.i.params[0] == 2) sigs.mask else sigs.color;
            h.update(std.mem.asBytes(&sig));
        }
        if (it.stops_len > 0) h.update(std.mem.sliceAsBytes(s.stops.items[it.stops_start..][0..it.stops_len]));
        if (it.effect == 3) h.update(std.mem.asBytes(&s.waves.items[it.wave]));
        return h.final();
    }
    fn columnItem(s: *Scene, source: Item, right: i32, left: bool) !?Item {
        const area = source.area.intersect(s.clipBounds(source.clip));
        if (if (left) area.left >= right else area.right <= right) return null;
        var it = source;
        if (area.left < right and area.right > right) {
            s.active_clip = it.clip;
            const x = number(right);
            try s.pushClip(.{ if (left) 0 else x, 0, if (left) x else number(s.width) - x, number(s.height) }, 0);
            it.clip = s.active_clip;
        }
        return it;
    }

    // Render a moving sidebar and a scrolling or fading list in one pass.
    // Reorder only disjoint columns, retaining paint order within each one.
    // Split crossing shadows at a device-pixel boundary. Backdrop effects
    // can read across that boundary and must use the original order.
    fn partitionColumns(s: *Scene, a: A, r: *R, stamps: []const Stamp) !?[]const Stamp {
        const col = s.moving_column orelse return null;
        const end = s.scroll_base orelse return null;
        if (col.first >= end or col.right <= 0 or col.right >= s.width) return null;
        const old = s.items.items;
        if (end >= old.len or old[old.len - 1].overlay_start != null) return null;
        const middle = old[col.first..end];
        for (middle) |it| if (it.effect != 0 or it.overlay_start != null) return null;
        // Use frame scratch only. No new render target or retained texture.
        var out: std.ArrayList(Item) = .empty;
        try out.ensureTotalCapacity(a, old.len + middle.len);
        try out.appendSlice(a, old[0..col.first]);
        // Emit the retained prefix in draw order. Damage and glass inputs
        // keep their original paint order even as the sidebar starts moving.
        const prefix = try a.alloc(Stamp, end);
        @memcpy(prefix[0..col.first], stamps[0..col.first]);
        var clips: std.ArrayList(Clip) = .empty;
        try clips.appendSlice(a, s.clips.items);
        s.clips = clips;
        s.a = a;
        for ([_]bool{ false, true }) |left| {
            for (middle, stamps[col.first..end]) |source, stamp| {
                const it = try s.columnItem(source, col.right, left) orelse continue;
                if (!left) {
                    prefix[out.items.len] = if (it.clip == source.clip) stamp else .{
                        .area = it.area.intersect(s.clipBounds(it.clip)),
                        .key = s.key(r, &it),
                    };
                }
                out.appendAssumeCapacity(it);
            }
            if (!left) s.scroll_base = out.items.len;
        }
        try out.appendSlice(a, old[end..]);
        s.items = out;
        return prefix[0..s.scroll_base.?];
    }
    fn canLayerOverlay(s: *const Scene, op: OverlayPose) ?Box {
        if (op.start_item == 0 or op.end_item != s.items.items.len) return null;
        // A tagged topmost overlay prevents both scroll collapsing and column
        // reordering. Animated sidebar pixels stay in the ordinary base damage.
        if (s.moving_column != null and s.items.items[op.end_item - 1].overlay_start == null) return null;
        const full_box = Box.full(s.width, s.height);
        var bounds_box = std.mem.zeroes(Box);
        for (s.items.items[op.start_item..op.end_item], op.start_item..) |it, idx| {
            if ((it.flags & 2) != 0 or it.effect == 3) return null;
            if (it.effect != 0 and (idx != op.start_item or it.effect != 1)) return null;
            const vis = it.area.intersect(s.clipBounds(it.clip)).intersect(full_box);
            if (!vis.empty()) bounds_box = if (bounds_box.empty()) vis else combine(bounds_box, vis);
        }
        if (bounds_box.empty() or bounds_box.pixels() > 6_000_000) return null;
        return bounds_box;
    }

    pub fn render(s: *Scene, r: *R, c: *Cache, present: bool) !Mode {
        var arena = c.scratch.promote(c.allocator);
        defer {
            // Draw packets have been copied into the backend by submit.
            // Keep only the small working buffer between frames.
            _ = arena.reset(.{ .retain_with_limit = 512 * 1024 });
            c.scratch = arena.state;
        }
        const a = arena.allocator();
        c.last_diff_ticks = 0;
        c.last_compile_ticks = 0;
        c.last_submit_ticks = 0;
        var frame = s.*;
        defer s.atlases.coverage = &.{};
        defer s.atlases.rgba = &.{};
        defer if (frame.overlay_pose == null) {
            s.overlay_pose = null;
        };
        if (comptime @hasDecl(R, "supports_ca_layers")) {
            if (present and frame.overlay_pose != null) {
                if (try frame.renderScrollOverlay(a, r, c)) |mode| return mode;
            }
        }
        const mode = try frame.renderCached(a, r, c, present);
        if (comptime @hasDecl(R, "supports_ca_layers")) {
            if (present and r.closeScrollOverlay() and mode == .unchanged) return .hit;
        }
        return mode;
    }

    fn overlayPose(op: OverlayPose) R.LayerPose {
        return .{
            .tx = op.tx,
            .ty = op.ty,
            .sx = op.sx,
            .sy = op.sy,
            .pivot_x = op.pivot_x,
            .pivot_y = op.pivot_y,
            .opacity = op.opacity,
        };
    }

    fn scrollAtlas(s: *const Scene) R.ScrollAtlas {
        return .{
            .handle = s.atlases.mask,
            .coverage = s.atlases.coverage,
            .w = s.atlases.mask_size[0],
            .h = s.atlases.mask_size[1],
            .color = .{
                .handle = s.atlases.color,
                .rgba = s.atlases.rgba,
                .w = s.atlases.color_size[0],
                .h = s.atlases.color_size[1],
            },
        };
    }

    // A popover can have a tooltip above it. Each samples the surfaces
    // immediately underneath it, and each keeps its own animation.
    const Floating = struct {
        area: Box,
        list: gpu.DrawList,
        lens: R.LensSpec,
        geom: u64,
        rows: ?struct { area: Box, list: gpu.DrawList, key: u64 } = null,
    };

    fn compileFloating(s: *Scene, a: A, r: *R, first: usize, end: usize) !?Floating {
        if (first == 0 or end <= first or end > s.items.items.len) return null;
        const items = s.items.items[first..end];
        for (items) |it| if (it.overlay_start != first) return null;
        // Tooltips emit the same rounded cutout before the glass. Match
        // the standard popover batch order without changing the caller.
        const shadow_first = items.len >= 2 and items[0].classes == 8 and items[0].i.params[1] == 0 and
            items[1].effect == 1 and std.meta.eql(items[0].i.uv, items[1].i.rect) and std.meta.eql(items[0].i.radii, items[1].i.radii);
        if (shadow_first) std.mem.swap(Item, &items[0], &items[1]);
        defer if (shadow_first) std.mem.swap(Item, &items[0], &items[1]);
        if (items[0].effect != 1) return null;
        var frame = s.*;
        frame.items.items.len = end;
        const region = frame.canLayerOverlay(.{ .start_item = first, .end_item = end, .start_clip = 0, .end_clip = 0 }) orelse return null;
        if (region.pixels() > 1536 * 1024) return null;
        const sigs = s.computeAtlasSigs();
        var cut = items.len;
        if (s.overlay_rows) |rows| {
            if (rows.first > first and rows.first < end and rows.end == end and rows.viewport.pixels() <= 640 * 1024) {
                cut = rows.first - first;
                for (items[cut..]) |it| {
                    const vis = it.area.intersect(s.clipBounds(it.clip));
                    if (it.effect != 0 or (!vis.empty() and !std.meta.eql(vis, vis.intersect(rows.viewport)))) {
                        cut = items.len;
                        break;
                    }
                }
            }
        }
        const geom = s.overlayLayerKeys(r, items[0..cut], region, sigs).geom;
        var lens: ?R.LensSpec = null;
        const list = try s.compileSubLayer(r, a, items[0..cut], region, &lens);
        var out = Floating{ .area = region, .list = list, .geom = geom, .lens = lens orelse return null };
        if (cut < items.len) {
            const viewport = s.overlay_rows.?.viewport;
            const h = R.panel_band_height;
            const count: usize = @intCast(@divTrunc(region.bottom - region.top + h - 1, h));
            if (count > 1 and count <= R.max_panel_bands) {
                const keys = try a.alloc(u64, count);
                @memset(keys, hash(0x70616e656c01, region));
                for (items[0..cut]) |*it| {
                    const visible = it.area.intersect(s.clipBounds(it.clip)).intersect(region);
                    if (visible.empty()) continue;
                    const k = s.keyWithSigs(r, it, sigs);
                    const from: usize = @intCast(@divTrunc(visible.top - region.top, h));
                    const to: usize = @intCast(@divTrunc(visible.bottom - region.top + h - 1, h));
                    for (keys[from..to]) |*slot| slot.* = hash(slot.*, k);
                }
                out.lens.band_keys = keys;
            }
            out.rows = .{ .area = viewport, .list = try s.compileSubLayer(r, a, items[cut..], viewport, null), .key = s.clusterKeys(r, items[cut..], viewport, sigs).content };
        }
        return out;
    }

    fn renderScrollOverlay(s: *Scene, a: A, r: *R, c: *Cache) !?Mode {
        const sb = s.scroll_blit orelse return null;
        if (sb.sidebar or !sb.recompose_window or !r.shared_scroll or !r.retainsChatBase() or !r.canCompositeLayers()) return null;
        const op = s.overlay_pose.?;
        if (op.start_item == 0 or op.start_item < sb.end or op.end_item != s.items.items.len) return null;
        const first = s.items.items[op.start_item - 1].overlay_start orelse op.start_item;
        if (first < sb.end or first > op.start_item or first == 0 or s.items.items[first - 1].overlay_start != null) return null;
        const nested = first != op.start_item;
        const base = try s.compileFloating(a, r, first, if (nested) op.start_item else op.end_item) orelse return null;
        const tip = if (nested) try s.compileFloating(a, r, op.start_item, op.end_item) orelse return null else null;
        const atlas = s.scrollAtlas();
        if (!R.supportsScrollOverlay(atlas, &base.list, &base.lens)) return null;
        if (base.rows) |*rows| if (!R.supportsScrollOverlay(atlas, &rows.list, null)) return null;
        if (tip) |*top| if (!R.supportsScrollOverlay(atlas, &top.list, &top.lens)) return null;

        var below = s.*;
        // Leave room for the four possible shadow slices. Save the
        // borrowed slots rather than cloning the entire conversation.
        var saved: [4]Item = undefined;
        const borrowed = s.items.items[first..@min(first + saved.len, s.items.items.len)];
        @memcpy(saved[0..borrowed.len], borrowed);
        defer @memcpy(borrowed, saved[0..borrowed.len]);
        below.items.items.len = first;
        below.items.capacity = first + borrowed.len;
        below.overlay_pose = null;
        R.LayerTransaction.begin();
        defer R.LayerTransaction.commit();
        const mode = try below.renderCached(a, r, c, true);
        const content = c.full orelse r.submission_id;
        if (!try r.presentScrollOverlay(a, atlas, false, base.area, if (nested) .{} else overlayPose(op), base.geom, content, &base.list, &base.lens)) return null;
        if (base.rows) |*rows| {
            if (!try r.presentOverlayRows(atlas, rows.area, if (nested) .{} else overlayPose(op), rows.key, &rows.list)) return null;
        } else r.closeOverlayRows();
        if (tip) |*top| {
            if (!try r.presentScrollOverlay(a, atlas, true, top.area, overlayPose(op), top.geom, content, &top.list, &top.lens)) return null;
        } else r.closeScrollTooltip();
        return if (mode == .unchanged) .hit else mode;
    }

    // Keep the chat and composer below the scrolling sidebar. Preserve overlap
    // with the main pane shadow and never move glass across a sampled pixel.
    fn liftSidebar(s: *Scene, a: A) !void {
        const sb = if (s.scroll_blit) |*blit| blit else return;
        const items = s.items.items;
        if (!sb.sidebar or s.scroll_base != sb.first or sb.first >= sb.end or sb.end > items.len or s.overlay_pose != null) return;
        if (sb.rect.empty() or (sb.clip != none and sb.clip >= s.clips.items.len) or !s.opaqueClips(sb.clip, sb.rect)) return;
        const right = sb.rect.right;
        const rows = items[sb.first..sb.end];
        const rest = items[sb.end..];
        for (rows) |*it| {
            const hit = it.area.intersect(s.clipBounds(it.clip));
            if (it.overlay_start != null or it.effect != 0 or (!hit.empty() and hit.right > right)) return;
        }
        for (rest) |*it| {
            if (it.overlay_start != null or it.effect > 2) return;
            if (it.effect != 0) {
                const clip = s.clipBounds(it.clip);
                const bk = backdrop(sampleRect(it), clip, it.blur);
                if (bk.down.origin[0] < right or it.area.intersect(clip).left < right) return;
            }
        }
        var out: std.ArrayList(Item) = .empty;
        try out.ensureTotalCapacity(a, items.len);
        try out.appendSlice(a, items[0..sb.first]);
        s.clips = try s.clips.clone(a);
        s.a = a;
        for (rest) |source| if (try s.columnItem(source, right, false)) |it| try out.append(a, it);
        sb.first = out.items.len;
        s.scroll_base = sb.first;
        try out.appendSlice(a, rows);
        sb.end = out.items.len;
        for (rest) |source| if (try s.columnItem(source, right, true)) |it| try out.append(a, it);
        s.items = out;
        s.cached_runs = .empty;
        sb.recompose_window = true;
        s.moving_column = null;
    }

    pub fn markNavigation(s: *Scene, first: usize) void {
        for (s.items.items[first..]) |*it| it.island_part = .sidebar_nav;
    }

    const activity_ink = std.math.maxInt(u16);

    pub fn markListRow(s: *Scene, first: usize, y: f32) void {
        // Group by position in the list, independent of the viewport. Wrapping
        // a very long list only starts a new band. Keys still check every item.
        const top: u16 = @intFromFloat(@mod(@floor(y), 65534));
        for (s.items.items[first..]) |*it| {
            if (it.row_top != activity_ink) it.row_top = top + 1;
        }
    }

    pub fn markThreadList(s: *Scene, first: usize, end: usize) void {
        for (s.items.items[first..end]) |*it| it.island_part = .thread_list;
    }

    pub fn markFileOverlay(s: *Scene, first: usize, action: bool) void {
        for (s.items.items[first..]) |*it| it.island_part = if (action) .file_action else .file_highlight;
    }

    pub fn markFileRefresh(s: *Scene, button: usize, progress: usize) void {
        for (s.items.items[button..progress]) |*it| it.island_part = .button;
        for (s.items.items[progress..]) |*it| it.island_part = .progress;
    }

    pub fn recordSidebarActivity(s: *Scene, first: usize) void {
        if (first >= s.items.items.len) return;
        for (s.items.items[first..]) |*it| it.row_top = activity_ink;
        if (s.sidebar_activity) |*prev| {
            prev.end = s.items.items.len;
        } else {
            s.sidebar_activity = .{ .first = first, .end = s.items.items.len };
        }
    }

    // Keep sidebar controls and small thread lists independent of the
    // scrolling chat. For tall lists fall back to the running row alone.
    // Only disjoint items may change order.
    // The frame borrows the scene's packet array. Move the small activity
    // row to the foreground for this draw only, even on an error return.
    const ActivityMove = struct {
        first: usize = 0,
        end: usize = 0,
        row: []const Item = &.{},
        nav: ?Group = null,
        shadow: [4]struct { index: usize, value: Item } = undefined,
        count: usize = 0,

        fn restore(move: *const ActivityMove, items: []Item) void {
            if (move.row.len == 0) return;
            const n = move.count;
            const past = move.first + move.row.len;
            @memmove(items[past..move.end], items[move.first .. move.end - move.row.len]);
            @memcpy(items[move.first..past], move.row);
            if (move.nav) |nav| {
                const n_nav = nav.end - nav.first;
                @memmove(items[nav.end .. move.first + n_nav], items[nav.first..move.first]);
                @memcpy(items[nav.first..nav.end], move.row[0..n_nav]);
            }
            for (move.shadow[0..n]) |pair| items[pair.index] = pair.value;
            if (n != 0) @memmove(items[move.end .. items.len - n], items[move.end + n ..]);
        }
    };

    const Group = struct { first: usize, end: usize };

    fn sidebarInk(s: *const Scene, group: Group) ?Box {
        var area = std.mem.zeroes(Box);
        for (s.items.items[group.first..group.end]) |it| {
            if (it.effect != 0 or it.overlay_start != null or it.flags & 6 != 0) return null;
            const vis = it.area.intersect(s.clipBounds(it.clip));
            if (!vis.empty()) area = if (area.empty()) vis else area.combine(vis);
        }
        const limit: i64 = if (s.items.items[group.first].island_part == .thread_list) 1600 * 1024 else 256 * 1024;
        if (area.empty() or area.right > s.scroll_blit.?.rect.left or area.pixels() > limit) return null;
        return area;
    }
    fn sidebarGroup(s: *const Scene, limit: usize, part: @FieldType(Item, "island_part")) ?Group {
        const before = s.items.items[0..limit];
        const first = for (before, 0..) |it, i| {
            if (it.island_part == part) break i;
        } else return null;
        var end = first + 1;
        while (end < limit and before[end].island_part == part) end += 1;
        return .{ .first = first, .end = end };
    }

    fn liftSidebarActivity(s: *Scene, a: A, move: *ActivityMove) !void {
        const sb = s.scroll_blit orelse return;
        if (sb.sidebar or !sb.recompose_window or s.scroll_base != sb.first or sb.first >= sb.end or sb.end > s.items.items.len or
            s.overlay_pose != null or s.items.items[s.items.items.len - 1].overlay_start != null) return;
        const activity: ?Group = if (s.sidebar_activity) |r| .{ .first = r.first, .end = r.end } else null;
        if (activity) |r| if (r.first >= r.end or r.end > sb.first) return;
        if (s.sidebarGroup(sb.first, .thread_list)) |list| {
            if (activity == null or (list.first <= activity.?.first and list.end >= activity.?.end)) {
                try s.moveSidebarGroups(a, move, list, s.sidebarGroup(list.first, .sidebar_nav));
                if (move.row.len != 0) return;
            }
        }
        if (s.sidebarGroup(if (activity) |r| r.first else sb.first, .sidebar_nav)) |nav| {
            if (activity) |row| {
                try s.moveSidebarGroups(a, move, row, nav);
            } else try s.moveSidebarGroups(a, move, nav, null);
            if (move.row.len != 0) return;
        }
        if (activity) |row| try s.moveSidebarGroups(a, move, row, null);
    }

    fn moveSidebarGroups(s: *Scene, a: A, move: *ActivityMove, row: Group, nav: ?Group) !void {
        const sb = &s.scroll_blit.?;
        const items = s.items.items;
        const ink = s.sidebarInk(row) orelse return;
        const nav_ink = if (nav) |controls| s.sidebarInk(controls) orelse return else std.mem.zeroes(Box);
        if (nav) |controls| for (items[controls.end..row.first]) |it| {
            if (it.effect != 0 or it.overlay_start != null or !it.area.intersect(s.clipBounds(it.clip)).intersect(nav_ink).empty()) return;
        };
        // The main pane's soft shadow can extend a few pixels over the
        // timer. Split at a stable pixel boundary and keep the narrow
        // overlapping strip *above* the ink, in its own static layer.
        const right_edge = @max(nav_ink.right, ink.right);
        var edge = @min(sb.rect.left, (right_edge + 31) & ~@as(i32, 31));
        // Alignment must not pull a disjoint opaque pane into the shadow
        // strip. Clip it at the first non-shadow item in the padding.
        for (items[row.end..sb.end]) |it| {
            if (it.area.left >= edge or it.classes == 8) continue;
            const vis = it.area.intersect(s.clipBounds(it.clip));
            if (!vis.empty() and vis.left >= right_edge) edge = @min(edge, vis.left);
        }
        var strip = std.mem.zeroes(Box);
        var crossing: [4]usize = undefined;
        var n: usize = 0;
        for (items[row.end..sb.end], row.end..) |it, idx| {
            if (it.effect != 0 or it.overlay_start != null) return;
            if (it.area.left >= edge) continue;
            // Damage includes a pixel of padding on both sides. An
            // axis-aligned divider starting at the list's bottom does
            // not paint the last row. Only tighten ordinary solid fills.
            var vis = it.area.intersect(s.clipBounds(it.clip));
            if (it.classes == 2 and it.flags == 0 and it.i.params[0] == 0 and it.i.transform0[3] == 0 and
                std.mem.allEqual(f32, &it.i.radii, 0)) vis = vis.intersect(bounds(it.i.rect, 0));
            if (vis.empty() or (vis.intersect(ink).empty() and vis.intersect(nav_ink).empty() and vis.intersect(strip).empty())) continue;
            if (idx >= sb.first or n == crossing.len or it.classes != 8 or it.i.params[1] != 0 or
                vis.right <= edge or it.i.transform0[3] != 0) return;
            var part = vis;
            part.right = edge;
            strip = if (strip.empty()) part else strip.combine(part);
            if (strip.pixels() > 256 * 1024) return;
            crossing[n] = idx;
            n += 1;
        }

        var left: [4]Item = undefined;
        var right: [4]Item = undefined;
        if (n != 0) {
            s.clips = try s.clips.clone(a);
            s.a = a;
            const saved_clip = s.active_clip;
            defer s.active_clip = saved_clip;
            for (crossing[0..n], 0..) |idx, i| {
                left[i] = (try s.columnItem(items[idx], edge, false)).?;
                right[i] = (try s.columnItem(items[idx], edge, true)).?;
            }
            if (sb.foreground) |*fg| {
                fg.dock += n;
                fg.header += n;
            }
            if (sb.header_stats) |*stats| {
                stats.first += n;
                stats.end += n;
            }
            if (sb.workspace) |*pane| {
                pane.first += n;
                pane.end += n;
            }
        }
        const nav_len = if (nav) |g| g.end - g.first else 0;
        const len = row.end - row.first + nav_len;
        const start = row.first - nav_len;
        if (s.items.unusedCapacitySlice().len < n) {
            // The original backing belongs to the caller's allocator.
            s.items = try std.ArrayList(Item).initCapacity(a, items.len + n);
            s.items.appendSliceAssumeCapacity(items);
        }
        const copy = try a.alloc(Item, len);
        if (nav) |g| @memcpy(copy[0..nav_len], items[g.first..g.end]);
        @memcpy(copy[nav_len..], items[row.first..row.end]);
        move.* = .{ .first = start, .end = sb.end, .row = copy, .count = n, .nav = nav };
        const out = s.items.allocatedSlice()[0 .. items.len + n];
        s.items.items = out;
        if (n != 0) @memmove(out[sb.end + n ..], out[sb.end..items.len]);
        for (crossing[0..n], 0..) |idx, i| {
            move.shadow[i] = .{ .index = idx, .value = out[idx] };
            out[idx] = left[i];
        }
        if (nav) |g| @memmove(out[g.first..start], out[g.end..row.first]);
        @memmove(out[start .. sb.end - len], out[row.end..sb.end]);
        @memcpy(out[sb.end - len .. sb.end], copy);
        @memcpy(out[sb.end..][0..n], right[0..n]);
        sb.activity_len = len;
        sb.navigation_len = nav_len;
        sb.activity_shadow_len = n;
        sb.first -= sb.activity_len;
        sb.end -= sb.activity_len;
        s.scroll_base = sb.first;
        s.cached_runs = .empty;
        s.moving_column = null;
    }

    pub fn markOverlayRows(s: *Scene, first: usize, viewport: Rect) void {
        if (first >= s.items.items.len) return;
        const region = bounds(viewport, 0).intersect(Box.full(s.width, s.height));
        if (!region.empty()) s.overlay_rows = .{ .first = first, .end = s.items.items.len, .viewport = region };
    }

    pub fn markTitleControl(s: *Scene, first: usize) void {
        for (s.items.items[first..]) |*it| it.island_part = .title_control;
    }

    // Keep a title control independent through hover, focus and selection.
    // Moving it must leave the order of opaque or sampled pixels intact.
    fn liftTitleControl(s: *Scene, a: A, move: *ActivityMove) !void {
        const sb = if (s.scroll_blit) |*v| v else return;
        if (sb.sidebar or !sb.recompose_window or s.scroll_base != sb.first or sb.first >= sb.end or sb.end > s.items.items.len or
            s.overlay_pose != null or s.items.items[s.items.items.len - 1].overlay_start != null) return;
        const group = s.sidebarGroup(sb.first, .title_control) orelse return;
        const items = s.items.items;
        var area = std.mem.zeroes(Box);
        for (items[group.first..group.end]) |it| {
            if (it.effect != 0 or it.overlay_start != null or it.flags & 6 != 0) return;
            const vis = it.area.intersect(s.clipBounds(it.clip));
            if (!vis.empty()) area = if (area.empty()) vis else area.combine(vis);
        }
        if (area.empty() or area.pixels() > 64 * 1024) return;
        const end = sb.end + sb.activity_len + sb.activity_shadow_len;
        if (end > items.len) return;
        for (items[group.end..end]) |it| {
            if (it.effect != 0 or it.overlay_start != null) return;
            // The soft top tail of an island may reach the titlebar. Keep
            // the controls on top only beyond two standard deviations.
            if (it.classes == 8 and it.i.params[0] == 1 and it.i.params[1] == 0 and
                it.i.transform0[3] == 0 and number(area.bottom) <= it.i.rect[1] - 2 * it.i.params[2] and
                bounds(it.i.uv, 0).intersect(area).empty()) continue;
            if (!it.area.intersect(s.clipBounds(it.clip)).intersect(area).empty()) return;
        }
        const copy = try a.dupe(Item, items[group.first..group.end]);
        move.* = .{ .first = group.first, .end = end, .row = copy };
        @memmove(items[group.first .. end - copy.len], items[group.end..end]);
        @memcpy(items[end - copy.len .. end], copy);
        sb.first -= copy.len;
        sb.end -= copy.len;
        s.scroll_base = sb.first;
        s.cached_runs = .empty;
    }

    fn renderCached(s: *Scene, a: A, r: *R, c: *Cache, present: bool) !Mode {
        const native_tree = (comptime @hasDecl(R, "isNativeLayerTree")) and r.isNativeLayerTree();
        var activity: ActivityMove = .{};
        defer activity.restore(s.items.items);
        var control_move: ActivityMove = .{};
        defer control_move.restore(s.items.items);
        var ca_overlay_box: ?Box = null;
        if (comptime @hasDecl(R, "supports_ca_layers")) {
            if (present and r.canCompositeLayers()) {
                try s.liftSidebar(a);
                try s.liftSidebarActivity(a, &activity);
                try s.liftTitleControl(a, &control_move);
                if (s.overlay_pose) |op| {
                    ca_overlay_box = s.canLayerOverlay(op);
                }
            }
        }
        if (ca_overlay_box == null) s.materializeOverlayPose();
        const diff_t0: i64 = if (c.tick_fn) |tf| tf() else 0;
        const base = hash(hash(hash(0, s.clear), s.width), s.height);
        var full = base;
        var regions: ?u64 = null;
        var prefix_content: ?u64 = null;
        var overlay_start: ?usize = null;
        var layer_underlay = base;
        var overlay_underlay: ?u64 = null;
        var split: usize = 0;
        var scroll_content: ?u64 = null;
        var scroll_inputs: usize = 0;
        var scroll_effects: usize = 0;
        var effects: usize = 0;
        var cur_effects: [max_cached_effects]EffectRecord = undefined;
        var cur_effect_count: usize = 0;
        var sample_inputs: std.ArrayList(Box) = .empty;
        var samples_match = true;
        var lens_input: ?LensInput = null;
        s.sample_change = null;
        const sigs = s.computeAtlasSigs();
        const BlitPrep = struct {
            first: usize,
            end: usize,
            view: Box,
            coverage: ScrollCoverage,
            uniform: bool,
            layer_clear: Vec4,
            base_layer_key: u64,
            layer_key: u64,
            scroll_y_px: i32,
            clip_key: u64,
            layered_clip_ok: bool,
            rounded_shell: usize,
        };
        var bands: ?ScrollBands = null;
        var band_ink: ?*ScrollBands.Ink = null;
        const collapse_blit: ?BlitPrep = blk: {
            const sb = s.scroll_blit orelse break :blk null;
            const sbase = s.scroll_base orelse break :blk null;
            // All backends can repair the sidebar spinner in the retained prefix backdrop
            // while keeping the scrolling chat collapsed into its ring-buffered scroll layer.
            if (s.moving_column != null and !(sb.recompose_window and sb.first == sbase)) break :blk null;
            if (sb.first < sbase or sb.end <= sb.first or sb.end > s.items.items.len) break :blk null;
            if (gpu.tracks_drawables and s.items.items[s.items.items.len - 1].overlay_start != null) break :blk null;
            const sb_clip = if (sb.clip != none and sb.clip < s.clips.items.len) sb.clip else none;
            const view = sb.rect.intersect(s.clipBounds(sb_clip)).intersect(Box.full(s.width, s.height));
            if (view.empty()) break :blk null;
            const opaque_clip = sb_clip == none or s.opaqueClips(sb_clip, view);
            var uniform_color = s.clear;
            var uniform = opaque_clip and s.clear[3] >= 0.9999;
            if (opaque_clip) {
                for (s.items.items[0..sb.first]) |source| {
                    const area = source.area.intersect(s.clipBounds(source.clip));
                    if (area.intersect(view).empty()) continue;
                    const inside = bounds(source.i.rect, -(@abs(source.i.radii[0]) + 1));
                    const covers = source.classes == 2 and source.effect == 0 and source.flags == 0 and
                        source.i.params[0] == 0 and source.i.color[3] >= 0.9999 and source.i.params[3] >= 0.9999 and
                        source.i.transform0[3] == 0 and (source.clip == none or std.meta.eql(s.clipBounds(source.clip).intersect(view), view)) and
                        std.meta.eql(inside.intersect(view), view);
                    if (covers) {
                        uniform = true;
                        uniform_color = source.i.color;
                    } else {
                        uniform = false;
                    }
                }
            }
            // The timeline has a stable texture extent. Only the populated
            // region moves pixels or invalidates a glass sample. Other lists
            // can have fixed edge decorations spanning the full clip.
            const trim_rows = sb.recompose_window and !sb.sidebar;
            var coverage = ScrollCoverage{};
            if (trim_rows) {
                // A wide row above the glass must not enlarge the blur region
                // for a short reply beneath it. Include the filter's halo.
                const mid = view.top + @divTrunc(view.bottom - view.top, 2);
                for (s.items.items[sb.end..]) |*lens| {
                    if (lens.effect != 1 or lens.i.uv[2] > 0 or lens.blur <= 0) continue;
                    const clip = s.clipBounds(lens.clip);
                    const hit = lens.area.intersect(clip).intersect(view);
                    if (hit.empty() or hit.top < mid) continue;
                    coverage.sample_top = backdrop(lens.i.rect, clip, lens.blur).down.origin[1];
                    break;
                }
            }
            for (s.items.items[sb.first..sb.end]) |it| {
                if (it.effect != 0 or it.overlay_start != null or (!uniform and (it.flags & 6) != 0)) break :blk null;
                if (trim_rows) coverage.include(view, it.area);
            }
            if (trim_rows) coverage.finish() else coverage.boxes[0] = view;
            const layer_clear: Vec4 = if (uniform) uniform_color else .{ 0, 0, 0, 0 };
            const layer_key = hash(hash(sb.content_key, uniform), layer_clear);
            // Rasterize through both boundary bands in the ring's spare space. Only
            // remove the viewport clip when it covers the whole visible rectangle.
            const prefetch = if (comptime @hasDecl(R, "scrollRingHeight")) blk2: {
                if (sb.row_clip >= s.clips.items.len or !sb.recompose_window) break :blk2 false;
                const h: u32 = @intCast(view.bottom - view.top);
                const band: u32 = @intCast(ScrollBlit.bandHeight(view));
                if (h > ScrollBands.count * band or sb.ringHeight(r, view) < h + 2 * band) break :blk2 false;
                if (sb_clip != none and !isAncestorClip(s.clips.items, sb.row_clip, sb_clip)) break :blk2 false;
                if (!std.meta.eql(view.intersect(s.clipBounds(sb.row_clip)), view) or !s.opaqueClipsUntil(sb.row_clip, sb_clip, view)) break :blk2 false;
                for (s.items.items[sb.first..sb.end]) |it| if (!isAncestorClip(s.clips.items, it.clip, sb.row_clip)) break :blk2 false;
                break :blk2 true;
            } else false;
            if (sb.live or prefetch) {
                bands = ScrollBands.init(view, if (prefetch) sb.ringY(view) else sb.scroll_y_px, if (prefetch) sb.row_clip else none);
                // On a retained framebuffer an animated glyph should only
                // damage its bands. The layer compositor tracks its own tiles.
                if (!gpu.tracks_drawables and sb.live) {
                    band_ink = try a.create(ScrollBands.Ink);
                    @memset(band_ink.?, std.mem.zeroes(Box));
                }
                for (s.items.items[sb.first..sb.end]) |it| bands.?.include(s, r, sigs, sb.scroll_y_px, view, it, band_ink);
            }
            const clear_edges = opaque_clip or s.layeredClipSafe(sb_clip, view, &coverage, s.items.items[sb.first..sb.end]);
            const shell = if (comptime @hasDecl(R, "canShareScrollBase")) blk2: {
                if (clear_edges or !trim_rows or !r.canShareScrollBase()) break :blk2 none;
                break :blk2 s.roundedScrollShell(sb_clip, view);
            } else none;
            const clip_key: u64 = if (sb_clip == none) 0 else s.clips.items[sb_clip].key;
            break :blk .{
                .first = sb.first,
                .end = sb.end,
                .view = view,
                .coverage = coverage,
                .uniform = uniform,
                .layer_clear = layer_clear,
                .base_layer_key = layer_key,
                .layer_key = if (bands) |*b| hash(layer_key, b.keys) else layer_key,
                .scroll_y_px = sb.scroll_y_px,
                .clip_key = clip_key,
                .layered_clip_ok = clear_edges or shell != none,
                .rounded_shell = shell,
            };
        };
        const stamp_cap = if (collapse_blit) |cb| s.items.items.len - (cb.end - cb.first) +
            (if (band_ink != null) @as(usize, @intCast(bands.?.len)) else cb.coverage.count) else s.items.items.len;
        const stamps_buf = try a.alloc(Stamp, stamp_cap);
        const stamp_items = try a.alloc(usize, stamp_cap);
        const chunk_shift = 6;
        const chunk_size: usize = 1 << chunk_shift;
        const chunk_cap = (stamp_cap + chunk_size - 1) >> chunk_shift;
        const chunk_bounds = try a.alloc(Box, chunk_cap);
        @memset(chunk_bounds, std.mem.zeroes(Box));
        var stamp_len: usize = 0;
        var run_cursor: usize = 0;
        var j: usize = 0;
        while (j < s.items.items.len) : (j += 1) {
            if (s.scroll_base == j) {
                scroll_content = full;
                scroll_inputs = sample_inputs.items.len;
                scroll_effects = effects;
            }
            if (collapse_blit) |cb| {
                if (j == cb.first) {
                    const scroll_stamp_key = hash(hash(hash(cb.layer_key, cb.scroll_y_px), cb.view), cb.clip_key);
                    full = hash(full, scroll_stamp_key);
                    const coverage = if (band_ink) |ink| ink[0..@intCast(bands.?.len)] else cb.coverage.boxes[0..cb.coverage.count];
                    const band_base = hash(hash(hash(cb.base_layer_key, cb.scroll_y_px), cb.view), cb.clip_key);
                    for (coverage, 0..) |region, bi| {
                        if (region.empty()) continue;
                        const stamp_key = if (band_ink != null) hash(band_base, bands.?.keys[bi]) else scroll_stamp_key;
                        stamps_buf[stamp_len] = .{ .key = stamp_key, .area = region };
                        stamp_items[stamp_len] = none;
                        const cb_slot = &chunk_bounds[stamp_len >> chunk_shift];
                        cb_slot.* = if (cb_slot.empty()) region else combine(cb_slot.*, region);
                        stamp_len += 1;
                    }
                    j = cb.end - 1;
                    continue;
                }
            }
            while (run_cursor < s.cached_runs.items.len and s.cached_runs.items[run_cursor].first < j) : (run_cursor += 1) {}
            if (run_cursor < s.cached_runs.items.len and s.cached_runs.items[run_cursor].first == j) {
                const run = s.cached_runs.items[run_cursor];
                const run_len = run.end - run.first;
                const overlaps_scroll = if (collapse_blit) |cb| !(run.end <= cb.first or run.first >= cb.end) else false;
                const splits_scroll_base = if (s.scroll_base) |sb| (sb > run.first and sb < run.end) else false;
                if (!overlaps_scroll and !splits_scroll_base and run.end <= s.items.items.len and
                    run.data.image_handles.len == 0 and run.data.stamps.len == run_len and
                    std.meta.eql(run.data.stamps_sigs, sigs))
                {
                    if (overlay_start != null) {
                        layer_underlay = full;
                        overlay_start = null;
                    }
                    @memcpy(stamps_buf[stamp_len..][0..run_len], run.data.stamps);
                    for (run.data.stamps, 0..) |st, offset| {
                        stamp_items[stamp_len + offset] = j + offset;
                        if (!st.area.empty()) {
                            full = hash(full, st.key);
                            const cb_slot = &chunk_bounds[(stamp_len + offset) >> chunk_shift];
                            cb_slot.* = if (cb_slot.empty()) st.area else combine(cb_slot.*, st.area);
                        }
                    }
                    stamp_len += run_len;
                    j = run.end - 1;
                    run_cursor += 1;
                    continue;
                }
            }
            const it = &s.items.items[j];
            if (it.overlay_start != overlay_start) {
                layer_underlay = full;
                overlay_start = it.overlay_start;
            }
            const clip = s.clipBounds(it.clip);
            const output = it.area.intersect(clip);
            if (output.empty()) {
                stamps_buf[stamp_len] = .{ .key = 0, .area = output };
                stamp_items[stamp_len] = j;
                stamp_len += 1;
                continue;
            }
            var k = s.keyWithSigs(r, it, sigs);
            if (it.effect == 1 or it.effect == 2) {
                const raw_key = k;
                const source_rect = sampleRect(it);
                const bk = backdrop(source_rect, clip, it.blur);
                const sample = Box{ .left = bk.down.origin[0], .top = bk.down.origin[1], .right = bk.down.limit[0] + 1, .bottom = bk.down.limit[1] + 1 };
                const anchored = it.effect == 1 and it.i.uv[2] > 0;
                var deps = if (anchored) hash(hash(hash(base, source_rect), clip), it.blur) else hash(base, k);
                var uniform_color = s.clear;
                var uniform = s.clear[3] == 1;
                var chunk_start: usize = 0;
                while (chunk_start < stamp_len) : (chunk_start += chunk_size) {
                    if (chunk_bounds[chunk_start >> chunk_shift].intersect(sample).empty()) continue;
                    const chunk_end = @min(stamp_len, chunk_start + chunk_size);
                    for (stamps_buf[chunk_start..chunk_end], stamp_items[chunk_start..chunk_end]) |prior, src_idx| {
                        if (prior.area.intersect(sample).empty()) continue;
                        if (src_idx == none) {
                            uniform = false;
                            if (band_ink != null) {
                                deps = hash(deps, prior.key);
                                continue;
                            }
                            if (bands) |*b| {
                                const cb = collapse_blit.?;
                                const hit = prior.area.intersect(sample).intersect(cb.view);
                                if (!hit.empty()) {
                                    // Hash only the content-aligned ScrollBands that actually overlap
                                    // this glass surface's sample footprint so distant streaming bands
                                    // never trigger redundant header/composer blur passes.
                                    const b_start: usize = @intCast(std.math.clamp(@divFloor(hit.top - cb.view.top + b.phase, b.height), 0, b.len));
                                    const b_end: usize = @intCast(std.math.clamp(@divFloor(hit.bottom - 1 - cb.view.top + b.phase, b.height) + 1, 0, b.len));
                                    var any_band = false;
                                    var band_h = hash(hash(cb.base_layer_key, cb.view), cb.clip_key);
                                    for (b.keys[b_start..b_end]) |bk_v| {
                                        if (bk_v != 0) any_band = true;
                                        band_h = hash(band_h, bk_v);
                                    }
                                    if (any_band) band_h = hash(hash(band_h, b.phase), b.first);
                                    deps = hash(deps, band_h);
                                }
                            } else {
                                deps = hash(deps, prior.key);
                            }
                            continue;
                        }
                        deps = hash(deps, prior.key);
                        const source = s.items.items[src_idx];
                        // A flat opaque box covering the entire footprint hides
                        // all preceding variation, including rounded/AA edges.
                        const inside = bounds(source.i.rect, -(@abs(source.i.radii[0]) + 1));
                        uniform = source.classes == 2 and source.effect == 0 and source.flags == 0 and
                            source.i.params[0] == 0 and source.i.color[3] == 1 and source.i.params[3] == 1 and
                            source.i.transform0[3] == 0 and source.clip == none and std.meta.eql(inside.intersect(sample), sample);
                        if (uniform) uniform_color = source.i.color;
                    }
                }
                if (!anchored and !uniform and bk.has_blur != 0) lens_input = .{ .index = j, .stamp_index = stamp_len, .key = k };
                it.uniform_blur = uniform and it.effect == 2;
                it.sample_color = if (uniform) uniform_color else null;
                it.sample_change = null;
                it.region_slot = effects;
                it.sample_key = deps;
                var sample_input_idx: ?usize = null;
                if (!it.uniform_blur and (effects >= r.samples.items.len or r.samples.items[effects].key != deps)) {
                    samples_match = false;
                    // A partial frame contains last frame's foreground. Replay
                    // the padded footprint before reading a new nonuniform sample.
                    if (!uniform) {
                        sample_input_idx = sample_inputs.items.len;
                        try sample_inputs.append(a, sample);
                    }
                }
                if (cur_effect_count < max_cached_effects) {
                    cur_effects[cur_effect_count] = .{
                        .slot = effects,
                        .index = j,
                        .stamp_index = stamp_len,
                        .sample_key = deps,
                        .pose_key = raw_key,
                        .bk_sig = gpu.backdropSig(&bk),
                        .area = output,
                        .bk = bk,
                        .sample = sample,
                        .sample_input_idx = sample_input_idx,
                    };
                    cur_effect_count += 1;
                }
                effects += 1;
                // Separate the cached sample identity from the visible pose.
                k = if (anchored) hash(deps, k) else deps;
                regions = hash(regions orelse base, deps);
                // Native lenses sample the layers below them directly. Keep the
                // whole overlay above the workbench so a moving selection lens
                // cannot pull the rail and its changing labels into the base.
                if (native_tree and overlay_start != null) {
                    split = overlay_start.?;
                    prefix_content = layer_underlay;
                } else {
                    split = if (anchored and overlay_start == j) j else j + 1;
                    if (split == j) prefix_content = full;
                }
                overlay_underlay = if (overlay_start != null) layer_underlay else null;
            }
            full = hash(full, k);
            stamps_buf[stamp_len] = .{ .key = k, .area = output, .hollow = hollowCenter(it) };
            stamp_items[stamp_len] = j;
            const cb_slot = &chunk_bounds[stamp_len >> chunk_shift];
            cb_slot.* = if (cb_slot.empty()) output else combine(cb_slot.*, output);
            stamp_len += 1;
            if (split == j + 1) prefix_content = full;
        }
        if (ca_overlay_box != null) {
            if (s.overlay_pose) |op| {
                // Fold deferred pose into full scene hash so pose animation ticks are never treated as .unchanged,
                // while keeping prefix_content and overlay item stamps invariant.
                full = hash(full, op);
                if (overlay_underlay == null) {
                    split = op.start_item;
                    prefix_content = layer_underlay;
                    overlay_underlay = layer_underlay;
                    if (regions == null) regions = base;
                }
            }
        }
        const stamps = stamps_buf[0..stamp_len];
        // Populate precomputed stamps for newly captured islands so subsequent replays skip keyWithSigs.
        if (s.cached_runs.items.len > 0) {
            for (s.cached_runs.items) |run| {
                const run_len = run.end - run.first;
                const aligned = if (collapse_blit) |cb| run.end <= cb.first else true;
                if (!aligned or run.data.image_handles.len != 0 or run.end > stamps.len) continue;
                if (run.data.stamps.len == run_len and std.meta.eql(run.data.stamps_sigs, sigs)) continue;
                if (run.data.stamps.len > 0) run.owner_alloc.free(run.data.stamps);
                run.data.stamps = run.owner_alloc.dupe(Stamp, stamps[run.first..run.end]) catch &.{};
                run.data.stamps_sigs = if (run.data.stamps.len == run_len) sigs else null;
            }
        }
        try r.reserveSamples(effects);
        for (0..effects) |ei| r.touchSample(ei);
        const retained = c.last_renderer == r and c.last_submission == r.submission_id and !(present and r.present_whole);
        if (retained and c.full == full and r.valid_surface and r.cb == null and (present or r.pending_count == 0)) {
            if (c.tick_fn) |tf| c.last_diff_ticks = tf() - diff_t0;
            return .unchanged;
        }
        const retained_base = retained and c.base == base and r.valid_surface;
        // Reuse the existing backdrop image. The same change tracking that
        // repairs overlays also handles a moving sidebar, wallpaper or resize.
        // Retained framebuffers can draw menus after the same scrolling
        // foreground. Keep the chat ring and its stationary base on both
        // sides of a popup transition.
        const scrolling = scroll_content != null and (overlay_underlay == null or !gpu.tracks_drawables);
        const orig_scroll_base = s.scroll_base;
        const orig_items_len = s.items.items.len;
        const columns = if (scrolling and s.moving_column != null and collapse_blit == null) try s.partitionColumns(a, r, stamps) else null;
        const item_shift = s.items.items.len - orig_items_len;
        // The menu already cached the stationary chat, including the composer.
        // Keep that snapshot on dismissal. Switching back to the pre-list
        // split would erase (and later rebuild) every message for each click.
        const ca_overlay_dismiss_ok = (comptime @hasDecl(R, "supports_ca_layers")) and present and r.isOverlayLayerActive();
        const keep_menu_base = gpu.tracks_drawables and retained_base and c.menu_base and
            scrolling and s.scroll_blit == null and s.moving_column == null and overlay_start == null and
            samples_match and (ca_overlay_dismiss_ok or (r.valid_backdrop and c.stale_prefix.items.len == 0));
        if (scrolling) {
            if (columns) |prefix| {
                var signature = base;
                for (prefix) |st| {
                    if (!st.area.empty()) signature = hash(signature, st.key);
                }
                scroll_content = signature;
            }
            split = s.scroll_base.?;
            prefix_content = scroll_content;
            if (keep_menu_base) {
                split = s.items.items.len;
                prefix_content = full;
                scroll_effects = effects;
            }
            if (regions == null) regions = base;
        }
        // A lens at the start of its own overlay can sample the repaired
        // underlay directly. This also covers its first frame over the chat.
        const ca_overlay_active = ca_overlay_box != null and s.overlay_pose != null and split == s.overlay_pose.?.start_item;
        const anchored_overlay = overlay_underlay != null and split < s.items.items.len and
            s.items.items[split].overlay_start == split and s.items.items[split].effect == 1 and s.items.items[split].i.uv[2] > 0;
        // While a tooltip is on top, its frozen prefix includes the panel
        // underneath. On dismissal remove those pixels before lifting the
        // panel back onto its own layer, even when the effect count drops.
        // Other overlays on a retained framebuffer can repair their changed
        // prefix from the stamp diff, including additional tooltip layers.
        const repair_overlay = if (gpu.tracks_drawables)
            (anchored_overlay or ca_overlay_active) and effects <= c.glass_count + 1
        else
            overlay_underlay != null;
        const new_overlay = overlay_underlay != null and (c.overlay_underlay == null or effects > c.glass_count);
        // A disjoint animation can redraw directly into the retained surface
        // using the glass samples even after trimIdle freed the stale snapshot.
        // Frozen prefixes, scrolling and overlays still need that snapshot.
        const same_prefix = c.prefix_content == prefix_content;
        const needs_backdrop = gpu.tracks_drawables or same_prefix or scrolling or overlay_underlay != null or !samples_match;
        // A standalone popup over a plain surface (or after idle trimming)
        // can replay its padded sample directly into the retained surface.
        // There is no saved prefix to repair and no reason to seed a new one.
        if (!gpu.tracks_drawables and retained_base and !scrolling and overlay_underlay != null and
            (c.prefix == null or !r.hasBackdropImage())) regions = null;
        const capture = regions != null and (!retained_base or c.prefix == null or (new_overlay and !repair_overlay) or
            (needs_backdrop and !r.hasBackdropImage()));
        const frozen = regions != null and !capture and same_prefix and (r.valid_backdrop or samples_match or scrolling);
        const repair = frozen and !r.valid_backdrop;
        // Allow stationary prefix blurs (e.g. wallpaper + island glass) and
        // partitioned moving sidebar columns without disabling partial-sample
        // blur clipping or direct presentation under the composer lens.
        const dynamic_effects = effects -| scroll_effects;
        const timeline_lens = scrolling and dynamic_effects == 1 and lens_input != null and lens_input.?.index >= orig_scroll_base.?;
        const same_lens = timeline_lens and frozen and !repair and c.lens_input != null and
            c.lens_input.?.stamp_index < c.previous.items.len and c.lens_input.?.key == lens_input.?.key;
        // Keep the snapshot current during an overlay transition or when the
        // chrome changes during a scroll. Only repair the changed rectangles.
        const update_prefix = regions != null and !capture and !frozen and (scrolling or repair_overlay or (overlay_underlay != null and c.overlay_underlay == overlay_underlay));
        const mode: Mode = if (regions != null)
            (if (!capture and (samples_match or (frozen and !scrolling))) Mode.hit else .miss)
        else if (retained_base and (c.prefix == null or !gpu.tracks_drawables)) .partial else .whole;
        const prefix_stamps = columns orelse stamps[0..split];
        // A menu can be presented directly even if the saved background
        // outside it is stale. takeStaleAreas repairs the complete damage
        // (including pending_surface) before the overlay is drawn.
        const direct_overlay = overlay_underlay != null and samples_match;
        const post_lenses = scrolling and dynamic_effects > 0 and scroll_inputs == 0 and
            lens_input != null and lens_input.?.index >= orig_scroll_base.? and
            sample_inputs.items.len <= dynamic_effects;
        const direct_scroll = scrolling and !repair and (samples_match or post_lenses);
        const direct_suffix = samples_match and !repair;
        const direct_partial = !capture and !frozen and !update_prefix and mode != .whole and sample_inputs.items.len == 0;
        // A new target needs a current background
        // everywhere and the complete foreground, including stationary widgets.
        const rebuild_drawable = gpu.tracks_drawables;
        const current_prefix = frozen and !repair and c.stale_prefix.items.len == 0;
        // A lifted sidebar can keep scrolling while the prefix repairs a changing composer.
        const complete_scroll = collapse_blit != null and collapse_blit.?.first == split and s.scroll_blit.?.recompose_window and
            (direct_scroll or (s.scroll_blit.?.sidebar and update_prefix and dynamic_effects == 0));
        // Status ticks can reuse every glass sample. The complete foreground
        // is replayable onto each drawable after its own damage is restored
        // from a current (or fully repaired) prefix. No second canvas needed.
        const retained_foreground = samples_match and (current_prefix or update_prefix);
        var direct = present and r.direct_window and (if (rebuild_drawable)
            retained_foreground or ((repair_overlay or keep_menu_base) and update_prefix) or (current_prefix and (repair_overlay or keep_menu_base or complete_scroll))
        else
            (frozen and (direct_overlay or direct_scroll or direct_suffix)) or direct_partial);
        var damage: std.ArrayList(Box) = .empty;
        if (!capture and mode != .whole) {
            if (same_lens) {
                // Align the two paint streams at the stationary composer. A
                // changing number of glyphs must not invalidate its shadow.
                const old = c.lens_input.?.stamp_index;
                const current = lens_input.?.stamp_index;
                const lens_item_idx = lens_input.?.index + item_shift;
                const lens_slot = s.items.items[lens_item_idx].region_slot.?;
                try changedAreas(a, &damage, c.previous.items[0..old], stamps[0..current]);
                var lens_damage: ?Box = null;
                if (sample_inputs.items.len == 1 and scroll_inputs == 0 and r.samples.items[lens_slot].key == c.previous.items[old].key) {
                    const input = &sample_inputs.items[0];
                    var lens_change: ?Box = null;
                    for (damage.items) |region| {
                        const hit = input.intersect(region);
                        if (!hit.empty()) lens_change = if (lens_change) |change| combine(change, hit) else hit;
                    }
                    if (lens_change) |change| {
                        const glass = &s.items.items[lens_item_idx];
                        const bk = backdrop(glass.i.rect, s.clipBounds(glass.clip), glass.blur);
                        const changed = gpu.SampleRegion.compute(&bk, change);
                        input.* = changed.input;
                        glass.sample_change = change;
                        s.sample_change = change;
                        // The lens itself didn't move. Its output can change
                        // only inside the blur footprint plus refraction and
                        // a bilinear texel at each edge.
                        const d = bk.down.down;
                        const pad = d + @as(i32, @intFromFloat(@ceil(@abs(glass.i.inner[1]))));
                        lens_damage = stamps[current].area.intersect(.{
                            .left = bk.down.origin[0] + changed.output.left * d - pad,
                            .top = bk.down.origin[1] + changed.output.top * d - pad,
                            .right = bk.down.origin[0] + changed.output.right * d + pad,
                            .bottom = bk.down.origin[1] + changed.output.bottom * d + pad,
                        });
                    }
                }
                if (lens_damage) |area| {
                    try addArea(a, &damage, area);
                    try changedAreas(a, &damage, c.previous.items[old + 1 ..], stamps[current + 1 ..]);
                } else try changedAreas(a, &damage, c.previous.items[old..], stamps[current..]);
            } else {
                // Generalize partial backdrop blur to all stationary glass/blur
                // layers (including popovers over live header indicators and
                // multiple glass surfaces) by aligning the previous and current
                // item streams at each qualifying retained-sample slot.
                var prev_cursor: usize = 0;
                var cur_cursor: usize = 0;
                for (cur_effects[0..cur_effect_count]) |e| {
                    const si = e.sample_input_idx orelse continue;
                    if (e.bk.has_blur == 0) continue;
                    if (c.stale_prefix.items.len > 0 and e.index < split) continue;
                    if (e.slot >= r.samples.items.len) continue;
                    const slot_state = &r.samples.items[e.slot];
                    if (slot_state.key == null or slot_state.is_uniform or slot_state.backdrop_sig != e.bk_sig) continue;
                    const pe = findPrevEffect(c.prev_effects[0..c.prev_effect_count], e.slot) orelse continue;
                    if (pe.index < prev_cursor or pe.index >= c.previous.items.len) continue;
                    if (pe.bk_sig != e.bk_sig or slot_state.key.? != pe.sample_key) continue;

                    try changedAreas(a, &damage, c.previous.items[prev_cursor..pe.index], stamps[cur_cursor..e.stamp_index]);
                    var eff_change: ?Box = null;
                    for (damage.items) |region| {
                        const hit = e.sample.intersect(region);
                        if (!hit.empty()) eff_change = if (eff_change) |acc| combine(acc, hit) else hit;
                    }
                    if (eff_change) |change| {
                        const glass_idx = if (columns != null and e.index >= orig_scroll_base.?) e.index + item_shift else e.index;
                        const glass = &s.items.items[glass_idx];
                        const changed = gpu.SampleRegion.compute(&e.bk, change);
                        sample_inputs.items[si] = changed.input;
                        glass.sample_change = change;
                        s.sample_change = change;
                        const stationary = pe.pose_key == e.pose_key and std.meta.eql(pe.area, e.area);
                        if (stationary) {
                            const d = e.bk.down.down;
                            const pad = d + @as(i32, @intFromFloat(@ceil(@abs(glass.i.inner[1]))));
                            const lens_damage = e.area.intersect(.{
                                .left = e.bk.down.origin[0] + changed.output.left * d - pad,
                                .top = e.bk.down.origin[1] + changed.output.top * d - pad,
                                .right = e.bk.down.origin[0] + changed.output.right * d + pad,
                                .bottom = e.bk.down.origin[1] + changed.output.bottom * d + pad,
                            });
                            if (!lens_damage.empty()) try addArea(a, &damage, lens_damage);
                            prev_cursor = pe.index + 1;
                            cur_cursor = e.stamp_index + 1;
                        } else {
                            prev_cursor = pe.index;
                            cur_cursor = e.stamp_index;
                        }
                    } else {
                        prev_cursor = pe.index;
                        cur_cursor = e.stamp_index;
                    }
                }
                try changedAreas(a, &damage, c.previous.items[prev_cursor..], stamps[cur_cursor..]);
            }
            // Direct frames leave the offscreen surface behind. Replay its
            // exact outstanding rectangles before a fallback or readback.
            if (direct) {
                var pixels: i64 = 0;
                for (damage.items) |area| pixels += areaSize(area);
                if (r.pending_count == 0 and columns != null) {
                    // Cover the preceding subpixel positions of moving edges
                    // across a triple-buffered swapchain, once per transition.
                    for (damage.items) |*area| {
                        area.left -|= 3;
                        area.top -|= 3;
                        area.right +|= 3;
                        area.bottom +|= 3;
                    }
                } else {
                    var pending: i64 = 0;
                    for (r.pending_surface[0..r.pending_count]) |area| pending += areaSize(area);
                    if (!rebuild_drawable and pending > 2 * pixels) direct = false;
                }
            }
            // The direct path tracks tile damage separately. Pending canvas repairs
            // only belong to the next frame that actually uses that canvas.
            if (!direct or !rebuild_drawable) {
                for (r.pending_surface[0..r.pending_count]) |area| try addArea(a, &damage, area);
            }
            for (sample_inputs.items) |area| try addArea(a, &damage, area);
            if (damage.items.len > 1) {
                compactDamage(&damage, max_damage_rects);
                if (scrolling) std.mem.sort(Box, damage.items, {}, struct {
                    fn larger(_: void, lhs: Box, rhs: Box) bool {
                        return lhs.pixels() > rhs.pixels();
                    }
                }.larger);
            }
        }
        try c.previous.ensureTotalCapacity(c.allocator, stamps.len);
        const changed_capture = capture or update_prefix or (repair and c.captured_content != prefix_content);
        if (changed_capture) try c.captured_prefix.ensureTotalCapacity(c.allocator, split);
        if (c.tick_fn) |tf| c.last_diff_ticks = tf() - diff_t0;
        errdefer if (r.cb != null) r.abandon();

        var layered_submitted = false;
        var lens_deferred = false;
        var prefix_repaired = false;
        var repaired_needed: []const Box = &.{};
        var prepared_scroll: ?PreparedScroll = null;

        if (comptime @hasDecl(R, "supports_ca_layers")) {
            // Fast path 1: Zero-GPU CoreAnimation popover dismiss when stationary full workbench is already on root layer.
            if (!layered_submitted and present and r.isOverlayLayerActive() and keep_menu_base and !capture and split == s.items.items.len) {
                if (update_prefix or repair or c.stale_prefix.items.len > 0) {
                    if (changed_capture) try changedAreas(c.allocator, &c.stale_prefix, c.captured_prefix.items, prefix_stamps);
                    repaired_needed = c.stale_prefix.items;
                    if (repaired_needed.len > 0) {
                        if (r.cb == null) try r.begin();
                        const prefix = try s.compile(r, a, s.items.items[0..split], true, repaired_needed);
                        try r.repairBackdrop(&prefix, repaired_needed);
                        // Copy slice before clearing stale_prefix so dismissLayeredOverlay can blit those exact rects.
                        const flushed = try a.dupe(Box, repaired_needed);
                        repaired_needed = flushed;
                    }
                    c.stale_prefix.clearRetainingCapacity();
                    prefix_repaired = true;
                }
                if (try r.dismissLayeredOverlay(@backingInt(mode), repaired_needed, c.stale_prefix.items.len == 0)) {
                    c.scroll_blit_valid = false;
                    layered_submitted = true;
                }
            }

            // Fast path 2: Non-modal popover / dropdown hosted on hardware IOSurface CALayer (0 GPU zoom/fade).
            if (!layered_submitted and ca_overlay_active) {
                const op = s.overlay_pose.?;
                const ov_box = ca_overlay_box.?;
                const ov_items = s.items.items[op.start_item..op.end_item];
                const ov_keys = s.overlayLayerKeys(r, ov_items, ov_box, sigs);
                const pose = overlayPose(op);
                const need_ov = r.needsOverlayRender(ov_box, pose, ov_keys.geom, ov_keys.sample);
                var base_patch_list: gpu.DrawList = undefined;
                var base_patch: ?R.LayerSlice = null;
                var base_sprite_list: gpu.DrawList = undefined;
                var base_sprite: ?R.LayerSlice = null;

                // Between sparse overlay updates the root can hold the original
                // pixels without a second full-window texture. Keep capture set
                // for the normal fallback if the layer or lens cannot be reused.
                const retained_root = capture and retained_base and !r.hasBackdropImage() and
                    c.prefix_content != null and c.stale_prefix.items.len == 0 and
                    r.hasPresentedBase(c.prefix_content.?);
                const presented = retained_root and samples_match;
                var replay: ?gpu.DrawList = null;
                if (presented and c.prefix_content != prefix_content) {
                    var delta: std.ArrayList(Box) = .empty;
                    try changedAreas(a, &delta, c.captured_prefix.items, prefix_stamps);
                    if (delta.items.len > 0) {
                        if (r.cb == null) try r.begin();
                        replay = try s.compile(r, a, s.items.items[0..split], true, null);
                        repaired_needed = delta.items;
                    }
                } else if (capture and !presented) {
                    if (r.cb == null) try r.begin();
                    const pre = try s.compile(r, a, s.items.items[0..split], true, null);
                    try r.captureBackdrop(&pre);
                    c.stale_prefix.clearRetainingCapacity();
                    prefix_repaired = true;
                } else if (update_prefix or repair or c.stale_prefix.items.len > 0) {
                    if (changed_capture) try changedAreas(c.allocator, &c.stale_prefix, c.captured_prefix.items, prefix_stamps);
                    if (update_prefix) {
                        const input_count = sample_inputs.items.len - @as(usize, @intFromBool(repair_overlay and
                            cur_effect_count != 0 and cur_effects[cur_effect_count - 1].index == split and
                            cur_effects[cur_effect_count - 1].sample_input_idx != null));
                        const inputs = sample_inputs.items[0..if (scrolling) scroll_inputs else input_count];
                        for (inputs) |area| try addArea(c.allocator, &c.stale_prefix, area);
                    }
                    // When the overlay is already active and animating (e.g. model_picker's 25x26 rotating chevron),
                    // route tiny local workbench updates to chrome[0] (+ hardware-rotated chrome[1] sprite) instead of touching 4112x2450 frozen+drawable!
                    // Keep frozen.tex untouched while !pose.isIdentity() even if overlay geometry changed on close click
                    // (the overlay's blur sample stays frozen during the open/close transition).
                    if (r.isOverlayLayerActive() and !pose.isIdentity() and c.stale_prefix.items.len > 0) {
                        base_patch = try s.buildOverlayBasePatch(r, a, split, c.stale_prefix.items, sigs, &base_patch_list, &base_sprite, &base_sprite_list);
                    }
                    if (base_patch == null) {
                        repaired_needed = if (update_prefix or !pose.isIdentity() or c.stale_prefix.items.len > 0) c.stale_prefix.items else try takeStaleAreas(a, c, damage.items);
                        if (repaired_needed.len > 0) {
                            if (r.cb == null) try r.begin();
                            const prefix = try s.compile(r, a, s.items.items[0..split], true, repaired_needed);
                            try r.repairBackdrop(&prefix, repaired_needed);
                            const flushed = try a.dupe(Box, repaired_needed);
                            repaired_needed = flushed;
                        }
                        c.stale_prefix.clearRetainingCapacity();
                        prefix_repaired = true;
                    }
                }
                var ov_list_val: gpu.DrawList = undefined;
                var ov_list_ptr: ?*const gpu.DrawList = null;
                var ov_lens: ?R.LensSpec = null;
                if (need_ov) {
                    if (r.cb == null) try r.begin();
                    ov_list_val = try s.compileSubLayer(r, a, ov_items, ov_box, &ov_lens);
                    // While animating an already-visible overlay (e.g. closing model menu when focus ring vanishes),
                    // keep reusing the cached glass blur slot instead of re-blurring frozen.tex for a fading popover.
                    if (r.isOverlayLayerActive() and !pose.isIdentity()) {
                        if (ov_lens) |*ol| {
                            if (ol.sample_slot < r.samples.items.len) {
                                if (r.samples.items[ol.sample_slot].key) |cached_k| {
                                    if (r.samples.items[ol.sample_slot].backdrop_sig == gpu.backdropSig(&ol.bk)) {
                                        ol.sample_key = cached_k;
                                        const batches: [*]gpu.DrawBatch = @ptrCast(@constCast(ov_list_val.batches.?));
                                        for (batches[0..ov_list_val.batch_count]) |*b| {
                                            if (b.backdrop_index != 0 and (b.flags & gpu.retained_sample) != 0 and b.shader_textures[0] == ol.sample_slot) {
                                                b.shader_textures[1] = cached_k;
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                    ov_list_ptr = &ov_list_val;
                }
                var base_dirty_for_layer = repaired_needed;
                // A taller process list changes its glass footprint without
                // changing the root. Refill the lens, keeping the displayed
                // IOSurface instead of allocating an identical swapchain.
                const base_already_on_screen = (retained_root and (samples_match or c.prefix_content == prefix_content)) or
                    (!capture and retained_base and !r.isScrollLayerActive() and (r.isOverlayLayerActive() or c.overlay_underlay == null));
                if (base_already_on_screen and !r.isOverlayLayerActive() and c.overlay_underlay == null) {
                    var screen_diff: std.ArrayList(Box) = .empty;
                    try changedAreas(a, &screen_diff, c.previous.items, prefix_stamps);
                    base_dirty_for_layer = screen_diff.items;
                }
                if (try r.submitLayeredOverlay(
                    @backingInt(mode),
                    prefix_content orelse base,
                    base_already_on_screen,
                    base_dirty_for_layer,
                    if (replay) |*list| list else null,
                    base_patch,
                    base_sprite,
                    ov_box,
                    pose,
                    ov_keys.geom,
                    ov_keys.sample,
                    ov_list_ptr,
                    ov_lens,
                    c.stale_prefix.items.len == 0,
                )) {
                    c.scroll_blit_valid = false;
                    layered_submitted = true;
                } else {
                    s.materializeOverlayPose();
                    damage.clearRetainingCapacity();
                    try damage.append(a, Box.full(s.width, s.height));
                }
            }

            // Hardware scroll with a stationary base and independently sampled glass layers.
            const capture_scroll = capture and r.canShareScrollBase() and s.scroll_blit != null and !s.scroll_blit.?.sidebar;
            if (!layered_submitted and present and r.canCompositeLayers() and complete_scroll and collapse_blit.?.layered_clip_ok and s.overlay_pose == null and (capture_scroll or frozen or update_prefix)) {
                if (update_prefix or repair) {
                    if (changed_capture) try changedAreas(c.allocator, &c.stale_prefix, c.captured_prefix.items, prefix_stamps);
                    repaired_needed = if (update_prefix) blk: {
                        const inputs = sample_inputs.items[0..scroll_inputs];
                        for (inputs) |area| try addArea(c.allocator, &c.stale_prefix, area);
                        break :blk c.stale_prefix.items;
                    } else try takeStaleAreas(a, c, damage.items);
                    if (repaired_needed.len > 0) {
                        if (r.cb == null) try r.begin();
                        const prefix = try s.compile(r, a, s.items.items[0..split], true, repaired_needed);
                        try r.repairBackdrop(&prefix, repaired_needed);
                    }
                    if (update_prefix) c.stale_prefix.clearRetainingCapacity();
                    prefix_repaired = true;
                }
                const blit = s.scroll_blit.?;
                if (blit.recompose_window and !blit.sidebar and repaired_needed.len == 0 and !update_prefix and !capture) {
                    r.beginScrollWrites(a, s.scrollAtlas());
                }
                defer r.endScrollWrites();
                prepared_scroll = try s.prepareScrollBlit(a, r, c, split, item_shift, bands);
                if (prepared_scroll) |ps| {
                    if (try s.partitionScrollOverlay(r, a, ps.after, sigs)) |plan| {
                        var chrome_lists: [R.max_chrome_layers]gpu.DrawList = undefined;
                        var chrome_slices: [R.max_chrome_layers]R.LayerSlice = undefined;
                        for (0..plan.chrome_count) |ci| {
                            const cl = plan.chrome[ci];
                            if (cl.items.len == 0) {
                                chrome_slices[ci] = .{};
                                continue;
                            }
                            var slice_spec = R.LayerSlice{
                                .box = cl.box,
                                .pose = .{ .tx = cl.tx, .ty = cl.ty },
                                .content_key = cl.content_key,
                                .geom_key = cl.geom_key,
                                .z_pos = ScrollLayerPlan.z_order[ci],
                            };
                            if (r.needsChromeLayer(ci, cl.box, cl.geom_key)) {
                                if (r.cb == null) try r.begin();
                                chrome_lists[ci] = try s.compileSubLayer(r, a, cl.items, cl.box, null);
                                slice_spec.list = &chrome_lists[ci];
                            }
                            chrome_slices[ci] = slice_spec;
                        }
                        var shadow_list: gpu.DrawList = undefined;
                        var shadow_slice: ?R.LayerSlice = null;
                        if (plan.dock_shadow) |ds| {
                            var spec = R.LayerSlice{ .box = ds.box, .content_key = ds.content_key, .geom_key = ds.geom_key, .z_pos = 19.0 };
                            if (r.needsDockShadow(ds.box, ds.content_key)) {
                                if (r.cb == null) try r.begin();
                                shadow_list = try s.compileSubLayer(r, a, ds.items, ds.box, null);
                                spec.list = &shadow_list;
                            }
                            shadow_slice = spec;
                        }
                        var lens_list: gpu.DrawList = undefined;
                        var lens_spec: ?R.LensSpec = null;
                        if (plan.dock_lens) |dl| {
                            const lit = &dl.items[0];
                            const slot_idx = lit.region_slot.?;
                            const update = r.dockLensUpdate(dl.box, dl.content_key, slot_idx, lit.sample_key, dl.geom_key);
                            if (update == .render) {
                                if (r.cb == null) try r.begin();
                                lens_list = try s.compileSubLayer(r, a, dl.items, dl.box, &lens_spec);
                                if (lens_spec) |*ls| {
                                    ls.list = &lens_list;
                                    ls.content_key = dl.content_key;
                                    ls.geom_key = dl.geom_key;
                                }
                            } else {
                                lens_deferred = update == .deferred;
                                lens_spec = .{
                                    .list = null,
                                    .box = dl.box,
                                    .content_key = dl.content_key,
                                    .sample_slot = slot_idx,
                                    .sample_key = lit.sample_key,
                                };
                            }
                        }
                        var dock_chrome_list: gpu.DrawList = undefined;
                        var dock_chrome_slice: ?R.LayerSlice = null;
                        if (plan.dock_chrome) |dc| {
                            var spec = R.LayerSlice{ .box = dc.box, .content_key = dc.content_key, .geom_key = dc.geom_key, .z_pos = 25.0 };
                            if (r.needsDockChrome(dc.box, dc.content_key)) {
                                if (r.cb == null) try r.begin();
                                dock_chrome_list = try s.compileSubLayer(r, a, dc.items, dc.box, null);
                                spec.list = &dock_chrome_list;
                            }
                            dock_chrome_slice = spec;
                        }
                        var header_list: gpu.DrawList = undefined;
                        var header_spec: ?R.LensSpec = null;
                        if (plan.header) |hdr| {
                            const lit = &hdr.items[0];
                            const flat = lit.effect == 0;
                            if (flat) header_spec = .{ .box = hdr.box, .flat = true, .content_key = hdr.content_key };
                            if (r.needsScrollHeader(hdr.box, hdr.content_key)) {
                                if (r.cb == null) try r.begin();
                                header_list = try s.compileSubLayer(r, a, hdr.items, hdr.box, if (flat) null else &header_spec);
                                header_spec.?.list = &header_list;
                                header_spec.?.underlay = plan.header_ink;
                                header_spec.?.content_key = hdr.content_key;
                            } else if (!flat) {
                                header_spec = .{ .box = hdr.box, .content_key = hdr.content_key, .sample_slot = lit.region_slot.?, .sample_key = lit.sample_key };
                            }
                        }
                        // The first frame and an invalidated prefix can both
                        // go directly to the stationary layer. Do this only
                        // after the foreground has passed partitioning.
                        const whole = [_]Box{Box.full(s.width, s.height)};
                        if (capture_scroll) {
                            if (r.cb == null) try r.begin();
                            const prefix = try s.compile(r, a, s.items.items[0..split], true, null);
                            try r.captureBackdrop(&prefix);
                            c.stale_prefix.clearRetainingCapacity();
                            repaired_needed = &whole;
                        }
                        const scroll_info = R.ScrollSurfaceInfo{
                            .view = ps.view,
                            .ring_y = ps.ring_y,
                            .ring_h = ps.ring_h,
                            .uniform = ps.uniform,
                            .dirty_pixels = ps.dirty_pixels,
                            .shell = if (collapse_blit.?.rounded_shell != none) blk: {
                                const clip = s.clips.items[collapse_blit.?.rounded_shell];
                                break :blk .{ .box = bounds(clip.rect, 0), .radius = clip.radius };
                            } else null,
                            // A translucent repair would blend with the old
                            // root, exposing stale pixels through the patch.
                            .opaque_base = blk: {
                                if (header_spec == null or repaired_needed.len == 0 or s.clear[3] != 1) break :blk false;
                                for (s.items.items[0..split]) |*it| if (it.flags & 2 != 0) break :blk false;
                                break :blk true;
                            },
                        };
                        if (try r.submitLayeredScroll(
                            @backingInt(mode),
                            prefix_content orelse base,
                            repaired_needed,
                            scroll_info,
                            chrome_slices[0..plan.chrome_count],
                            shadow_slice,
                            lens_spec,
                            dock_chrome_slice,
                            header_spec,
                            c.stale_prefix.items.len == 0,
                        )) {
                            layered_submitted = true;
                        }
                    }
                }
                if (!layered_submitted) try r.flushScrollStage();
            }
        }

        if (!layered_submitted) {
            const reset_prefix = (comptime @hasDecl(R, "needsPrefixReset")) and r.needsPrefixReset();
            const full_prefix_repair = native_tree or reset_prefix;
            if (comptime @hasDecl(R, "isLayeredActive")) {
                if (r.isLayeredActive()) {
                    damage.clearRetainingCapacity();
                    try damage.append(a, Box.full(s.width, s.height));
                }
            }
            if (r.cb == null) try r.begin();
            // A retained tree reconciles all prefix nodes on repair. Compile
            // both lists before touching either tree so they change in one frame.
            const sync_layers = native_tree and !prefix_repaired and (frozen or update_prefix) and
                (update_prefix or repair or reset_prefix or c.stale_prefix.items.len > 0);
            if (capture or sync_layers) {
                const ct0: i64 = if (c.tick_fn) |tf| tf() else 0;
                const pre = try s.compile(r, a, s.items.items[0..split], true, null);
                const post = try s.compile(r, a, s.items.items[split..], true, null);
                const st0: i64 = if (c.tick_fn) |tf| blk: {
                    const now = tf();
                    c.last_compile_ticks +|= now - ct0;
                    break :blk now;
                } else 0;
                if (comptime @hasDecl(R, "submitLayerFrame")) {
                    try r.submitLayerFrame(@backingInt(mode), &pre, &post, present);
                } else {
                    try r.submitFrame(2, &pre, &post, &.{}, present);
                }
                if (c.tick_fn) |tf| c.last_submit_ticks +|= tf() - st0;
                c.stale_prefix.clearRetainingCapacity();
            } else if (frozen or update_prefix) {
                if (!prefix_repaired and (update_prefix or repair or reset_prefix or c.stale_prefix.items.len > 0)) {
                    if (changed_capture) try changedAreas(c.allocator, &c.stale_prefix, c.captured_prefix.items, prefix_stamps);
                    const needed = if (update_prefix) blk: {
                        // A sample behind the list belongs to the saved image.
                        // The composer's padded input is replayed only on the surface.
                        // A changed anchored menu takes its last sample directly
                        // from the repaired prefix. Only prefix effects need replay.
                        const input_count = sample_inputs.items.len - @as(usize, @intFromBool(repair_overlay and
                            cur_effect_count != 0 and cur_effects[cur_effect_count - 1].index == split and
                            cur_effects[cur_effect_count - 1].sample_input_idx != null));
                        const inputs = sample_inputs.items[0..if (scrolling) scroll_inputs else input_count];
                        for (inputs) |area| try addArea(c.allocator, &c.stale_prefix, area);
                        break :blk c.stale_prefix.items;
                    } else try takeStaleAreas(a, c, damage.items);
                    if (needed.len > 0 or (full_prefix_repair and (changed_capture or repair or reset_prefix))) {
                        const ct0: i64 = if (c.tick_fn) |tf| tf() else 0;
                        const full_area = [_]Box{Box.full(s.width, s.height)};
                        const repair_areas = if (full_prefix_repair) &full_area else needed;
                        const prefix = try s.compile(r, a, s.items.items[0..split], true, if (full_prefix_repair) null else needed);
                        const st0: i64 = if (c.tick_fn) |tf| blk: {
                            const now = tf();
                            c.last_compile_ticks +|= now - ct0;
                            break :blk now;
                        } else 0;
                        try r.repairBackdrop(&prefix, repair_areas);
                        if (c.tick_fn) |tf| c.last_submit_ticks +|= tf() - st0;
                    }
                    if (update_prefix or full_prefix_repair) c.stale_prefix.clearRetainingCapacity();
                }
                if (!native_tree and prepared_scroll == null) prepared_scroll = try s.prepareScrollBlit(a, r, c, split, item_shift, bands);
                const original_clips = s.clips;
                defer s.clips = original_clips;
                const post_items = if (prepared_scroll) |*ps| try ps.flatten(s, a) else s.items.items[split..];
                const ct0: i64 = if (c.tick_fn) |tf| tf() else 0;
                const post = try s.compile(r, a, post_items, true, if (full_prefix_repair or (direct and rebuild_drawable)) null else damage.items);
                const st0: i64 = if (c.tick_fn) |tf| blk: {
                    const now = tf();
                    c.last_compile_ticks +|= now - ct0;
                    break :blk now;
                } else 0;
                try r.submitFrozen(@backingInt(mode), &post, damage.items, c.stale_prefix.items.len == 0, present, direct);
                if (c.tick_fn) |tf| c.last_submit_ticks +|= tf() - st0;
            } else {
                c.scroll_blit_valid = false;
                const ct0: i64 = if (c.tick_fn) |tf| tf() else 0;
                const list = try s.compile(r, a, s.items.items, true, if (native_tree or mode == .whole) null else damage.items);
                const st0: i64 = if (c.tick_fn) |tf| blk: {
                    const now = tf();
                    c.last_compile_ticks +|= now - ct0;
                    break :blk now;
                } else 0;
                if (mode == .whole) try r.submitFrame(0, &list, null, &.{}, present) else try r.submitPartialDirect(@backingInt(mode), &list, damage.items, present, direct);
                if (c.tick_fn) |tf| c.last_submit_ticks +|= tf() - st0;
            }
        }
        if (changed_capture) {
            c.captured_content = prefix_content;
            c.captured_prefix.clearRetainingCapacity();
            c.captured_prefix.appendSliceAssumeCapacity(prefix_stamps);
        }
        c.last_renderer = r;
        c.last_submission = r.submission_id;
        // A stopped scroll must still refresh the lens even when its last offset is unchanged.
        c.full = if (layered_submitted and lens_deferred) null else full;
        c.prefix = regions;
        c.prefix_content = prefix_content;
        c.overlay_underlay = overlay_underlay;
        c.menu_base = anchored_overlay or ca_overlay_active or keep_menu_base;
        c.glass_count = effects;
        c.lens_input = if (timeline_lens) lens_input else null;
        c.prev_effect_count = cur_effect_count;
        for (cur_effects[0..cur_effect_count], 0..) |e, ei| {
            c.prev_effects[ei] = .{
                .slot = e.slot,
                .index = e.stamp_index,
                .sample_key = e.sample_key,
                .pose_key = e.pose_key,
                .bk_sig = e.bk_sig,
                .area = e.area,
            };
        }
        c.base = base;
        c.last_damage_rects = @intCast(damage.items.len);
        c.previous.clearRetainingCapacity();
        c.previous.appendSliceAssumeCapacity(stamps);
        c.submissions += 1;
        return mode;
    }
    fn isAncestorClip(clips: []const Clip, root: usize, target: usize) bool {
        var cur = root;
        while (cur != none and cur < clips.len) {
            if (cur == target) return true;
            cur = clips[cur].parent;
        }
        return false;
    }

    fn stripScrollAncestorClips(local: *Scene, parent_clips: []const Clip, sb_clip: usize) void {
        if (sb_clip == none) return;
        const full = Box.full(local.width, local.height);
        for (local.clips.items) |*clip| {
            if (clip.parent != none and isAncestorClip(parent_clips, sb_clip, clip.parent)) clip.parent = none;
            clip.key = hash(hash(if (clip.parent == none) 0 else local.clips.items[clip.parent].key, clip.rect), clip.radius);
            const parent_bounds = if (clip.parent == none) full else local.clips.items[clip.parent].bounds;
            clip.bounds = parent_bounds.intersect(bounds(clip.rect, 0));
        }
    }

    // A selected index is considerably smaller than an Item. Reuse the
    // same selection buffer for both pieces of a wrapped scroll. Translate
    // the borrowed item while compiling it, so the recorded scene and its
    // original clips remain available to any later fallback.
    const ScrollItems = struct {
        indices: []const usize,
        clips: []const Clip,
        row_clip: usize,
        dx: i32,
        dy: i32,

        fn at(src: ScrollItems, items: []const Item, idx: usize) Item {
            var it = items[src.indices[idx]];
            if (it.clip != none and isAncestorClip(src.clips, src.row_clip, it.clip)) it.clip = none;
            if (src.dx != 0 or src.dy != 0) translateItem(&it, src.dx, src.dy);
            return it;
        }
    };

    fn compileScroll(local: *Scene, r: *R, a: A, rows: []const Item, source: ScrollItems, damage: ?[]const Box) !gpu.DrawList {
        local.clips.clearRetainingCapacity();
        try local.clips.appendSlice(a, source.clips);
        stripScrollAncestorClips(local, source.clips, source.row_clip);
        local.translateInt(source.dx, source.dy);
        return local.compileInternal(r, a, rows, false, damage, .{ .scroll_items = source });
    }

    const PreparedScroll = struct {
        before: []const Item,
        rows: []const Item,
        after: []const Item,
        quads: []const Item,
        view: Box,
        ring_y: u32,
        ring_h: u32,
        uniform: bool,
        dirty_pixels: bool,

        fn appendBand(s: *Scene, a: A, out: *std.ArrayList(Item), items: []const Item, band: Box) !void {
            if (band.empty()) return;
            var clip: usize = none;
            for (items) |*it| {
                const visible = it.area.intersect(s.clipBounds(it.clip));
                const part = visible.intersect(band);
                if (part.empty()) continue;
                var copy = it.*;
                if (!std.meta.eql(part, visible)) {
                    if (clip == none or s.clips.items[clip].parent != it.clip) {
                        clip = try s.addClip(a, it.clip, .{ number(band.left), number(band.top), number(band.right - band.left), number(band.bottom - band.top) }, 0);
                    }
                    copy.clip = clip;
                }
                try out.append(a, copy);
            }
        }

        // Flattening translucent rows into BGRA8 introduces a rounding step
        // before glass filters and blends its edge. Keep the original draws
        // in the sampled bands, including the blur halo. The rest of the
        // viewport still uses the ring, with no copy or reseed at a seam.
        fn flatten(ps: *const PreparedScroll, s: *Scene, a: A) ![]const Item {
            if (ps.before.len == 0 and ps.after.len == 0) return ps.quads;
            var samples: std.ArrayList(Box) = .empty;
            if (!ps.uniform) for (ps.after) |*it| {
                if (it.effect != 1 or it.sample_color != null) continue;
                const bk = backdrop(sampleRect(it), s.clipBounds(it.clip), it.blur);
                var sample = gpu.SampleRegion.compute(&bk, null).input.intersect(ps.view);
                if (sample.empty()) continue;
                sample.left = ps.view.left;
                sample.right = ps.view.right;
                try addArea(a, &samples, sample);
            };
            if (samples.items.len != 0) {
                // The frame borrows the recorded scene's clip storage.
                s.clips = try s.clips.clone(a);
                std.mem.sort(Box, samples.items, {}, struct {
                    fn above(_: void, x: Box, y: Box) bool {
                        return x.top < y.top;
                    }
                }.above);
                var list: std.ArrayList(Item) = .empty;
                try list.appendSlice(a, ps.before);
                var remaining = ps.view;
                for (samples.items) |sample| {
                    var cached = remaining;
                    cached.bottom = sample.top;
                    try appendBand(s, a, &list, ps.quads, cached);
                    try appendBand(s, a, &list, ps.rows, sample.intersect(remaining));
                    remaining.top = @max(remaining.top, sample.bottom);
                }
                try appendBand(s, a, &list, ps.quads, remaining);
                try list.appendSlice(a, ps.after);
                return list.items;
            }
            const out = try a.alloc(Item, ps.before.len + ps.quads.len + ps.after.len);
            @memcpy(out[0..ps.before.len], ps.before);
            @memcpy(out[ps.before.len..][0..ps.quads.len], ps.quads);
            @memcpy(out[ps.before.len + ps.quads.len ..], ps.after);
            return out;
        }
    };

    const LayerCluster = struct {
        items: []const Item = &.{},
        box: Box = std.mem.zeroes(Box),
        tx: f32 = 0,
        ty: f32 = 0,
        content_key: u64 = 0,
        geom_key: u64 = 0,
    };

    const OverlayKeys = struct { geom: u64, sample: u64 };

    fn overlayLayerKeys(s: *const Scene, r: *R, items: []const Item, rect_box: Box, sigs: AtlasSigs) OverlayKeys {
        var geom = hash(0x6f7665726c617901, rect_box);
        var sample_k: u64 = 0;
        for (items) |*it| {
            geom = hash(geom, s.keyWithSigs(r, it, sigs));
            if (it.effect == 1 or it.effect == 2) sample_k = hash(sample_k, it.sample_key);
        }
        return .{ .geom = geom, .sample = sample_k };
    }

    fn clusterKeys(s: *const Scene, r: *R, items: []const Item, rect_box: Box, sigs: AtlasSigs) struct { content: u64, geom: u64 } {
        var content = hash(0x636c757374657201, rect_box);
        const w = rect_box.right - rect_box.left;
        const h = rect_box.bottom - rect_box.top;
        var geom = hash(hash(0x67656f6d6b657901, w), h);
        for (items) |*it| {
            const k = s.keyWithSigs(r, it, sigs);
            content = hash(content, k);
            // Virtual rows often move intact. Compare the exact item and
            // scissor that compileSubLayer would draw in layer coordinates.
            // A rounded edge or a backdrop still depends on screen position.
            if (it.row_top != 0 and it.effect == 0 and s.opaqueClips(it.clip, rect_box)) {
                const sc = s.clipBounds(it.clip).intersect(rect_box);
                var local = it.*;
                translateItem(&local, -rect_box.left, -rect_box.top);
                local.clip = none;
                const relative = Box{ .left = sc.left - rect_box.left, .right = sc.right - rect_box.left, .top = sc.top - rect_box.top, .bottom = sc.bottom - rect_box.top };
                geom = hash(hash(geom, s.keyWithSigs(r, &local, sigs)), relative);
                continue;
            }
            const simple_box = it.effect == 0 and it.flags == 0 and it.image == 0 and it.stops_len == 0 and
                it.classes == 2 and it.i.params[0] == 0 and it.i.params[1] == 0 and it.i.params[2] == 0 and
                it.i.transform0[3] == 0 and
                (it.clip == none or (std.meta.eql(s.clipBounds(it.clip).intersect(rect_box), rect_box) and s.opaqueClips(it.clip, rect_box)));
            if (simple_box) {
                const rel = extern struct {
                    rect: [4]f32,
                    radii: [4]f32,
                    color: [4]f32,
                    opacity: f32,
                }{
                    .rect = .{ it.i.rect[0] - number(rect_box.left), it.i.rect[1] - number(rect_box.top), it.i.rect[2], it.i.rect[3] },
                    .radii = it.i.radii,
                    .color = it.i.color,
                    .opacity = it.i.params[3],
                };
                geom = hash(geom, rel);
            } else {
                geom = hash(hash(geom, k), rect_box);
            }
        }
        return .{ .content = content, .geom = geom };
    }

    const ScrollLayerPlan = struct {
        const title_control = 14;
        const file_start = 29;
        const z_order = [_]f64{ 15, 16, 17, 27, 28, 13, 14, 27.5, 26.5, 27.25, 27.125, 12.5, 27.375, 27.625, 14.5 } ++ blk: {
            var bands: [14]f64 = undefined;
            for (&bands, 1..) |*z, i| z.* = 13 + @as(f64, @floatFromInt(i)) / 16;
            break :blk bands;
        } ++ blk: {
            // File glyphs and icons keep their original order between
            // the hover background and the copy button.
            var bands: [14]f64 = undefined;
            for (&bands, 1..) |*z, i| z.* = 27.5 + @as(f64, @floatFromInt(i)) / 128;
            break :blk bands;
        };
        header_ink: ?*const gpu.Instance = null,
        chrome: [z_order.len]LayerCluster = @splat(.{}),
        chrome_count: usize = 0,
        dock_shadow: ?LayerCluster = null,
        dock_lens: ?LayerCluster = null,
        dock_chrome: ?LayerCluster = null,
        header: ?LayerCluster = null,

        fn setChrome(plan: *ScrollLayerPlan, s: *const Scene, r: *R, sigs: AtlasSigs, ci: usize, items: []const Item, region: Box) void {
            if (region.empty()) return;
            const keys = s.clusterKeys(r, items, region, sigs);
            plan.chrome[ci] = .{ .items = items, .box = region, .content_key = keys.content, .geom_key = keys.geom };
            plan.chrome_count = @max(plan.chrome_count, ci + 1);
        }
    };

    // File tabs span the pane. The tree below them often occupies only a
    // narrow column, or a single centered line. Look for a disjoint cut in
    // paint order without allocating scratch space proportional to the tree.
    const PaneSlices = struct { top: Box, lower: Box, cut: usize };
    fn paneSlices(s: *const Scene, items: []const Item, full: Box, split: bool) PaneSlices {
        var prefix: [128]Box = undefined;
        var whole = std.mem.zeroes(Box);
        for (items, 0..) |it, idx| {
            const vis = it.area.intersect(s.clipBounds(it.clip)).intersect(full);
            if (!vis.empty()) whole = if (whole.empty()) vis else combine(whole, vis);
            if (idx < prefix.len) prefix[idx] = whole;
        }
        const min_saving = 128 * 1024;
        const single = PaneSlices{ .top = whole, .lower = std.mem.zeroes(Box), .cut = items.len };
        if (!split or whole.pixels() < min_saving) return single;
        var best = single;
        var cost = whole.pixels();
        var suffix = std.mem.zeroes(Box);
        var idx = items.len;
        while (idx > 1) {
            idx -= 1;
            const it = items[idx];
            const vis = it.area.intersect(s.clipBounds(it.clip)).intersect(full);
            if (vis.empty()) continue;
            suffix = if (suffix.empty()) vis else combine(suffix, vis);
            if (idx > prefix.len) continue;
            const top = prefix[idx - 1];
            if (top.empty() or top.bottom > suffix.top) continue;
            const total = top.pixels() + suffix.pixels();
            if (total < cost and whole.pixels() - total >= min_saving) {
                best = .{ .top = top, .lower = suffix, .cut = idx };
                cost = total;
            }
        }
        return best;
    }

    // A single hover fill and its copy control can span the full width
    // of an otherwise narrow tree. Keep them on opposite sides of the
    // static glyphs. Validate every crossing before moving any command.
    fn splitFileHover(s: *const Scene, plan: *ScrollLayerPlan, r: *R, a: A, items: []const Item, full: Box, sigs: AtlasSigs) !?i64 {
        const first = for (items, 0..) |it, idx| {
            if (it.island_part == .file_highlight or it.island_part == .file_action) break idx;
        } else return null;
        var middle = first;
        while (middle < items.len and items[middle].island_part == .file_highlight) middle += 1;
        var button = middle;
        while (button < items.len and items[button].island_part == .none) button += 1;
        var last = button;
        while (last < items.len and items[last].island_part == .file_action) last += 1;
        for (items[last..]) |it| if (it.island_part != .none) return null;
        const highlight = items[first..middle];
        const action = items[button..last];
        const bg = s.paneSlices(highlight, full, false).top;
        const fg = s.paneSlices(action, full, false).top;
        for (items[0..first]) |it| if (!it.area.intersect(s.clipBounds(it.clip)).intersect(bg).empty()) return null;
        for (items[last..]) |it| if (!it.area.intersect(s.clipBounds(it.clip)).intersect(fg).empty()) return null;
        const text = try a.alloc(Item, items.len - highlight.len - action.len);
        @memcpy(text[0..first], items[0..first]);
        const cut = first + button - middle;
        @memcpy(text[first..cut], items[middle..button]);
        @memcpy(text[cut..], items[last..]);
        plan.setChrome(s, r, sigs, 12, highlight, bg);
        const tree = s.partitionFileRows(plan, r, sigs, text, full);
        plan.setChrome(s, r, sigs, 13, action, fg);
        return bg.pixels() + tree + fg.pixels();
    }

    // The tree emits labels before color icons. Preserve both passes and
    // never move a highlight or a clipping edge across a text command.
    fn partitionFileRows(s: *const Scene, plan: *ScrollLayerPlan, r: *R, sigs: AtlasSigs, items: []const Item, full: Box) i64 {
        return s.partitionRows(plan, r, sigs, items, full, .{ .first = 7, .next = ScrollLayerPlan.file_start, .limit = plan.chrome.len, .step = @max(192, (s.height + 5) / 6) });
    }

    const RowBands = struct {
        first: usize,
        next: usize,
        limit: usize,
        step: u32,
    };

    fn partitionRows(s: *const Scene, plan: *ScrollLayerPlan, r: *R, sigs: AtlasSigs, items: []const Item, full: Box, bands: RowBands) i64 {
        var slot = bands.first;
        const step = bands.step;
        var index: usize = 0;
        var pixels: i64 = 0;
        while (index < items.len) {
            const start = index;
            const band = listBand(items[index].row_top, step);
            index += 1;
            // Keep the remaining items together if many independent
            // indicators consume the intermediate slots.
            if (slot + 1 == bands.limit) {
                index = items.len;
            } else {
                while (index < items.len and listBand(items[index].row_top, step) == band) index += 1;
            }
            const group = items[start..index];
            const region = s.paneSlices(group, full, false).top;
            pixels += region.pixels();
            plan.setChrome(s, r, sigs, slot, group, region);
            slot = if (slot == bands.first) bands.next else slot + 1;
        }
        return pixels;
    }

    fn simpleLayerBox(s: *const Scene, it: *const Item) bool {
        return it.effect == 0 and it.flags == 0 and it.image == 0 and it.stops_len == 0 and
            it.classes == 2 and it.i.params[0] == 0 and it.i.params[1] == 0 and it.i.params[2] == 0 and
            it.i.transform0[3] == 0 and s.rectInsideClips(it.clip, it.i.rect);
    }

    fn listBand(top: u16, step: u32) u32 {
        return switch (top) {
            0, activity_ink => top,
            else => 1 + (top - 1) / step,
        };
    }

    // Keep each row together. The selection pill is emitted before all
    // rows, and the running indicator keeps its own small region.
    fn partitionThreadList(s: *const Scene, plan: *ScrollLayerPlan, r: *R, sigs: AtlasSigs, items: []const Item, full: Box) void {
        // VirtualList paints the thumb after the last row. Reserve the
        // highest slot for it even when multiple timers consume all the
        // intermediate slots. Otherwise a moving thumb near the top can
        // stretch the last group of rows to the height of the entire list.
        var end = items.len;
        while (end > 0 and items[end - 1].row_top == 0) end -= 1;
        if (end == 0) end = items.len;
        const limit = ScrollLayerPlan.file_start - @as(usize, @intFromBool(end < items.len));
        if (end < items.len) {
            const rail = items[end..];
            plan.setChrome(s, r, sigs, limit, rail, s.paneSlices(rail, full, false).top);
        }
        _ = s.partitionRows(plan, r, sigs, items[0..end], full, .{ .first = 5, .next = ScrollLayerPlan.title_control + 1, .limit = limit, .step = @max(160, (s.height + 9) / 10) });
    }

    fn partitionScrollOverlay(s: *const Scene, r: *R, a: A, after: []const Item, sigs: AtlasSigs) !?ScrollLayerPlan {
        const full_box = Box.full(s.width, s.height);
        var header_ink: ?*const gpu.Instance = null;
        var lens_idx: ?usize = null;
        var header_idx: ?usize = null;
        var lens_box = std.mem.zeroes(Box);
        for (after, 0..) |it, idx| {
            if ((it.flags & 2) != 0 or it.effect == 3) return null;
            if (it.effect != 0) {
                if (header_idx != null or it.effect != 1 or it.i.transform0[3] != 0 or it.region_slot == null) return null;
                const vis = it.area.intersect(s.clipBounds(it.clip)).intersect(full_box);
                if (vis.empty() or vis.pixels() > 3_000_000) return null;
                if (lens_idx) |first| {
                    // A live chat can reuse the same stack for the next
                    // timer tick and the first and last frame of a gesture.
                    const blit = s.scroll_blit.?;
                    if (blit.decoration_tick == null and !blit.scroll_transition and !blit.live) return null;
                    // Only the shared writer can include a simple, earlier
                    // scrollbar in the padded header sample. A shadow, clip,
                    // overlapping controls or dock content require replay.
                    if (after[first].region_slot == it.region_slot) return null;
                    const bk = backdrop(sampleRect(&it), s.clipBounds(it.clip), it.blur);
                    const input = gpu.SampleRegion.compute(&bk, null).input;
                    const can_underlay = r.scroll_writer != null or comptime @hasDecl(R, "supports_header_underlay");
                    for (after[0..idx], 0..) |*prior, j| {
                        if (prior.area.intersect(s.clipBounds(prior.clip)).intersect(input).empty()) continue;
                        if (j >= first or header_ink != null or !can_underlay or !s.simpleLayerBox(prior) or prior.i.transform1[3] != 3) return null;
                        header_ink = &prior.i;
                    }
                    header_idx = idx;
                } else {
                    lens_idx = idx;
                    lens_box = vis;
                }
            }
        }
        var plan = ScrollLayerPlan{};
        var dock_first: ?usize = if (lens_idx) |li| li + 1 else null;
        var pre_end = lens_idx orelse after.len;
        if (lens_idx == null and s.scroll_blit.?.foreground != null) {
            const fg = s.scroll_blit.?.foreground.?;
            if (after.len > s.items.items.len or s.scroll_blit.?.sidebar) return null;
            const offset = s.items.items.len - after.len;
            if (fg.dock < offset or fg.dock > fg.header or fg.header >= s.items.items.len) return null;
            pre_end = fg.dock - offset;
            dock_first = pre_end;
            header_idx = fg.header - offset;
        }
        const activity_len = s.scroll_blit.?.activity_len;
        const activity_end = activity_len + s.scroll_blit.?.activity_shadow_len;
        if (activity_end > pre_end) return null;
        // The title button precedes all scrolling controls. Giving it one
        // of the three general slots can force the thumb into the same
        // surface as the button, growing the surface as the reply grows.
        var title_end = activity_end;
        while (title_end < pre_end and after[title_end].island_part == .title_control) title_end += 1;
        const title = after[activity_end..title_end];
        const pre = after[title_end..pre_end];
        var shadow_items: std.ArrayList(Item) = .empty;
        var shadow_box = std.mem.zeroes(Box);
        var chrome_lists: [3]std.ArrayList(Item) = .{ .empty, .empty, .empty };
        var chrome_boxes: [3]Box = @splat(std.mem.zeroes(Box));
        var chrome_n: usize = 0;

        for (pre) |it| {
            const vis = it.area.intersect(s.clipBounds(it.clip)).intersect(full_box);
            if (vis.empty()) continue;
            if (lens_idx != null) {
                const is_outer_shadow = it.classes == 8 and it.i.params[0] == 1 and it.i.params[1] == 0;
                const cutout_hits_lens = is_outer_shadow and !bounds(it.i.uv, 0).intersect(lens_box).empty();
                if (cutout_hits_lens) {
                    try shadow_items.append(a, it);
                    shadow_box = if (shadow_box.empty()) vis else combine(shadow_box, vis);
                    continue;
                }
                // Allow a disjoint chrome widget's soft outer shadow tail (cutout disjoint from lens_box)
                // to stay in chrome[k] below dock_lens; reject only solid/non-shadow overlap behind the lens.
                if (!is_outer_shadow and !vis.intersect(lens_box).empty()) return null;
            }
            var target: ?usize = null;
            for (0..chrome_n) |ci| {
                // The thumb can move past the pane shadow and the fixed footer without repainting either.
                if (s.scroll_blit.?.sidebar and ci == 0 and pre[0].classes == 2) continue;
                const cb = chrome_boxes[ci];
                const padded = Box{
                    .left = cb.left -| 64,
                    .top = cb.top -| 64,
                    .right = cb.right +| 64,
                    .bottom = cb.bottom +| 64,
                };
                if (!padded.intersect(vis).empty()) {
                    target = ci;
                    break;
                }
            }
            if (target == null) {
                if (chrome_n < 3) {
                    target = chrome_n;
                    chrome_n += 1;
                } else {
                    var best: usize = 0;
                    var best_area: i64 = std.math.maxInt(i64);
                    for (0..3) |ci| {
                        const merged = combine(chrome_boxes[ci], vis);
                        const cost = merged.pixels() - chrome_boxes[ci].pixels();
                        if (cost < best_area) {
                            best_area = cost;
                            best = ci;
                        }
                    }
                    if (combine(chrome_boxes[best], vis).pixels() > 500_000) return null;
                    target = best;
                }
            }
            const ci = target.?;
            try chrome_lists[ci].append(a, it);
            chrome_boxes[ci] = if (chrome_boxes[ci].empty()) vis else combine(chrome_boxes[ci], vis);
        }

        const max_chrome_px: i64 = if (lens_idx != null) 1_000_000 else 2_500_000;
        for (0..chrome_n) |ci| {
            if (chrome_boxes[ci].empty() or chrome_boxes[ci].pixels() > max_chrome_px) return null;
            const cl_items = chrome_lists[ci].items;
            const cbox = chrome_boxes[ci];
            // Single simple rounded box (e.g. scrolling scrollbar thumb): extract subpixel offset into
            // CALayer pose so fractional vertical motion reuses the cached IOSurface with 0 GPU work.
            if (cl_items.len == 1) {
                const it = cl_items[0];
                if (s.simpleLayerBox(&it)) {
                    const ix: i32 = @intFromFloat(@floor(it.i.rect[0]));
                    const iy: i32 = @intFromFloat(@floor(it.i.rect[1]));
                    const fx = it.i.rect[0] - number(ix);
                    const fy = it.i.rect[1] - number(iy);
                    const cw: i32 = @intFromFloat(@ceil(it.i.rect[2]));
                    const ch: i32 = @intFromFloat(@ceil(it.i.rect[3]));
                    const can_box = Box{ .left = ix - 1, .top = iy - 1, .right = ix + cw + 1, .bottom = iy + ch + 1 };
                    if (std.meta.eql(can_box.intersect(full_box), can_box)) {
                        var canon = try a.alloc(Item, 1);
                        canon[0] = it;
                        canon[0].clip = none;
                        canon[0].i.rect[0] = number(ix);
                        canon[0].i.rect[1] = number(iy);
                        canon[0].area = can_box;
                        const gdata = extern struct { w: f32, h: f32, radii: [4]f32, color: [4]f32, op: f32 }{
                            .w = it.i.rect[2],
                            .h = it.i.rect[3],
                            .radii = it.i.radii,
                            .color = it.i.color,
                            .op = it.i.params[3],
                        };
                        const gkey = hash(0x736270697801, gdata);
                        plan.chrome[ci] = .{
                            .items = canon,
                            .box = can_box,
                            .tx = fx,
                            .ty = fy,
                            .content_key = hash(hash(gkey, can_box), .{ fx, fy }),
                            .geom_key = gkey,
                        };
                        continue;
                    }
                }
            }
            const keys = s.clusterKeys(r, cl_items, cbox, sigs);
            plan.chrome[ci] = .{
                .items = cl_items,
                .box = cbox,
                .content_key = keys.content,
                .geom_key = keys.geom,
            };
        }
        plan.chrome_count = chrome_n;
        if (title.len != 0) {
            const region = s.paneSlices(title, full_box, false).top;
            if (region.pixels() > 64 * 1024 or !region.intersect(lens_box).empty()) return null;
            plan.setChrome(s, r, sigs, ScrollLayerPlan.title_control, title, region);
        }

        if (shadow_items.items.len > 0) {
            if (shadow_box.pixels() > 3_500_000) return null;
            const keys = s.clusterKeys(r, shadow_items.items, shadow_box, sigs);
            plan.dock_shadow = .{ .items = shadow_items.items, .box = shadow_box, .content_key = keys.content, .geom_key = keys.geom };
        }
        if (lens_idx) |li| {
            const lit = &after[li];
            const material = s.keyWithSigs(r, lit, sigs);
            const lens_k = hash(hash(material, lit.sample_key), lens_box);
            const sb = s.scroll_blit.?;
            const tick_key = if (sb.decoration_tick) |tick| hash(hash(material, sb.content_key), tick) else 0;
            plan.dock_lens = .{ .items = after[li .. li + 1], .box = lens_box, .content_key = lens_k, .geom_key = tick_key };
        }
        if (dock_first) |first| {
            const post = after[first .. header_idx orelse after.len];
            if (post.len > 0) {
                var dc_box = std.mem.zeroes(Box);
                for (post) |it| {
                    const vis = it.area.intersect(s.clipBounds(it.clip)).intersect(full_box);
                    if (!vis.empty()) dc_box = if (dc_box.empty()) vis else combine(dc_box, vis);
                }
                if (!dc_box.empty()) {
                    if (dc_box.pixels() > 3_000_000) return null;
                    const keys = s.clusterKeys(r, post, dc_box, sigs);
                    plan.dock_chrome = .{ .items = post, .box = dc_box, .content_key = keys.content, .geom_key = keys.geom };
                }
            }
        }
        if (header_idx) |hi| {
            // The file pane and its thumb are painted *after* the header.
            // Including them in the changing glass surface turns a narrow
            // strip into a window-sized texture. Preserve paint order with
            // two independent, cached surfaces for the trailing content.
            var end = after.len;
            var boundary = after.len;
            if (s.scroll_blit.?.workspace) |pane| {
                // prepareScrollBlit only replaces items before this suffix.
                // A reorder or overlapping range gets the ordinary fallback.
                if (after.len > s.items.items.len or s.scroll_blit.?.sidebar) return null;
                const offset = s.items.items.len - after.len;
                if (pane.first <= offset + hi or pane.end <= pane.first or pane.end > s.items.items.len) return null;
                end = pane.first - offset;
                boundary = pane.end - offset;
            }
            var header_box = std.mem.zeroes(Box);
            for (after[hi..end]) |it| {
                const vis = it.area.intersect(s.clipBounds(it.clip)).intersect(full_box);
                if (!vis.empty()) header_box = if (header_box.empty()) vis else combine(header_box, vis);
            }
            if (header_box.empty() or header_box.pixels() > 1_000_000) return null;
            var items = after[hi..end];
            // The running indicator and counters move independently of the
            // header's glass. Lift them only if no later title, menu or
            // decoration can cover their pixels at this window width.
            if (s.scroll_blit.?.header_stats) |stats| lift: {
                if (after.len > s.items.items.len) break :lift;
                const offset = s.items.items.len - after.len;
                if (stats.first <= offset + hi or stats.end <= stats.first or stats.end > offset + end) break :lift;
                const first = stats.first - offset;
                const last = stats.end - offset;
                var stats_box = std.mem.zeroes(Box);
                for (after[first..last]) |it| {
                    const vis = it.area.intersect(s.clipBounds(it.clip)).intersect(full_box);
                    if (!vis.empty()) stats_box = if (stats_box.empty()) vis else combine(stats_box, vis);
                }
                if (stats_box.empty() or stats_box.pixels() * 4 > header_box.pixels()) break :lift;
                for (after[last..end]) |it| {
                    if (!it.area.intersect(s.clipBounds(it.clip)).intersect(stats_box).empty()) break :lift;
                }
                const rest = try a.alloc(Item, items.len - (last - first));
                @memcpy(rest[0 .. first - hi], after[hi..first]);
                @memcpy(rest[first - hi ..], after[last..end]);
                items = rest;
                plan.setChrome(s, r, sigs, 8, after[first..last], stats_box);
            }
            const keys = s.clusterKeys(r, items, header_box, sigs);
            const content = hash(keys.content, items[0].sample_key);
            plan.header_ink = header_ink;
            plan.header = .{ .items = items, .box = header_box, .content_key = if (header_ink) |ink| hash(content, ink.*) else content };
            if (end < after.len) {
                for ([_][]const Item{ after[end..boundary], after[boundary..] }, 3..) |tail, ci| {
                    const limit = @min(@divTrunc(full_box.pixels(), 2), 4_000_000);
                    if (ci == 3) {
                        // Preserve the actual paint order. Filter and progress
                        // antialiasing can overlap the first row by a pixel.
                        // A geometric cut then spans the entire file pane.
                        const button = for (tail, 0..) |it, n| {
                            if (it.island_part == .button or it.island_part == .progress) break n;
                        } else tail.len;
                        if (button < tail.len) {
                            var bar = button;
                            while (bar < tail.len and tail[bar].island_part == .button) bar += 1;
                            var tree = bar;
                            while (tree < tail.len and tail[tree].island_part == .progress) tree += 1;
                            var pixels: i64 = 0;
                            for ([_][]const Item{ tail[0..button], tail[button..bar], tail[bar..tree], tail[tree..] }, [_]usize{ 3, 10, 9, 7 }) |group, slot| {
                                if (slot == 7) {
                                    pixels += try s.splitFileHover(&plan, r, a, group, full_box, sigs) orelse s.partitionFileRows(&plan, r, sigs, group, full_box);
                                    continue;
                                }
                                const extent = s.paneSlices(group, full_box, false).top;
                                pixels += extent.pixels();
                                plan.setChrome(s, r, sigs, slot, group, extent);
                            }
                            if (pixels > limit) return null;
                            continue;
                        }
                    }
                    const parts = s.paneSlices(tail, full_box, ci == 3);
                    if (parts.top.pixels() + parts.lower.pixels() > limit) return null;
                    plan.setChrome(s, r, sigs, ci, tail[0..parts.cut], parts.top);
                    if (s.partitionFileRows(&plan, r, sigs, tail[parts.cut..], full_box) + parts.top.pixels() > limit) return null;
                }
            }
        }
        const nav_len = s.scroll_blit.?.navigation_len;
        if (nav_len > activity_len) return null;
        for ([_][]const Item{ after[0..nav_len], after[nav_len..activity_len], after[activity_len..activity_end] }, [_]usize{ 11, 5, 6 }) |activity, ci| {
            if (ci == 5 and activity.len != 0 and activity[0].island_part == .thread_list) {
                s.partitionThreadList(&plan, r, sigs, activity, full_box);
                continue;
            }
            var activity_box = std.mem.zeroes(Box);
            for (activity) |it| {
                const vis = it.area.intersect(s.clipBounds(it.clip)).intersect(full_box);
                if (!vis.empty()) activity_box = if (activity_box.empty()) vis else activity_box.combine(vis);
            }
            plan.setChrome(s, r, sigs, ci, activity, activity_box);
        }
        return plan;
    }

    fn buildOverlayBasePatch(
        s: *const Scene,
        r: *R,
        a: A,
        split: usize,
        stale_items: []const Box,
        sigs: AtlasSigs,
        list_out: *gpu.DrawList,
        sprite_out: *?R.LayerSlice,
        sprite_list_out: *gpu.DrawList,
    ) !?R.LayerSlice {
        if (stale_items.len == 0) return null;
        const full_box = Box.full(s.width, s.height);
        var patch_box = Box.enclosing(stale_items, full_box);
        if (patch_box.empty() or patch_box.pixels() > 65_536) return null;
        var patch_items: std.ArrayList(Item) = .empty;
        var eff_count: usize = 0;
        for (s.items.items[0..split]) |it| {
            const vis = it.area.intersect(s.clipBounds(it.clip));
            if (vis.intersect(patch_box).empty()) continue;
            if ((it.flags & 2) != 0 or it.effect == 3) return null;
            if (it.effect == 1 or it.effect == 2) {
                eff_count += 1;
                if (eff_count > 1) return null;
                const slot_idx = it.region_slot orelse return null;
                if (slot_idx >= r.samples.items.len or r.samples.items[slot_idx].key != it.sample_key) return null;
            }
            try patch_items.append(a, it);
        }
        // If the topmost item in the tiny patch is a 2D affine-transformed sprite (e.g. rotating trigger chevron),
        // split it onto hardware-transformed chrome[1] (z=26) over a rotation-invariant static chrome[0] (z=25)
        // so the compositor can rotate it without repainting the patch.
        if (patch_items.items.len > 0) {
            const last = patch_items.items[patch_items.items.len - 1];
            const is_affine_sprite = last.effect == 0 and last.flags == 0 and
                last.i.transform0[3] != 0 and
                last.i.transform2[0] == 0 and last.i.transform2[1] == 0 and last.i.transform2[2] == 0 and
                (last.clip == none or (std.meta.eql(s.clipBounds(last.clip).intersect(patch_box), patch_box) and s.opaqueClips(last.clip, patch_box)));
            if (is_affine_sprite) {
                const q = last.i.rect;
                const raw_box = bounds(q, 2).intersect(full_box);
                // Pad static background patch to the rotation-invariant diagonal envelope so chrome[0]
                // never resizes as the icon rotates through 45 degrees.
                const cx = q[0] + q[2] * 0.5;
                const cy = q[1] + q[3] * 0.5;
                const diag = @ceil(@sqrt(q[2] * q[2] + q[3] * q[3]) * 0.5) + 4;
                const rot_env = bounds(.{ cx - diag, cy - diag, diag * 2, diag * 2 }, 0).intersect(full_box);
                const padded_patch = combine(patch_box, rot_env).intersect(full_box);
                if (!raw_box.empty() and padded_patch.pixels() <= 65_536) {
                    // Re-collect static items under padded_patch if it grew.
                    if (!std.meta.eql(padded_patch, patch_box)) {
                        patch_box = padded_patch;
                        patch_items.clearRetainingCapacity();
                        eff_count = 0;
                        for (s.items.items[0..split]) |it| {
                            const vis = it.area.intersect(s.clipBounds(it.clip));
                            if (vis.intersect(patch_box).empty()) continue;
                            if ((it.flags & 2) != 0 or it.effect == 3) return null;
                            if (it.effect == 1 or it.effect == 2) {
                                eff_count += 1;
                                if (eff_count > 1) return null;
                                const slot_idx = it.region_slot orelse return null;
                                if (slot_idx >= r.samples.items.len or r.samples.items[slot_idx].key != it.sample_key) return null;
                            }
                            try patch_items.append(a, it);
                        }
                    }
                    // Pop the rotating sprite from static patch items.
                    const spr = patch_items.pop().?;
                    var raw = spr;
                    raw.clip = none;
                    raw.i.transform0 = .{ 1, 0, 0, 0 };
                    raw.i.transform1 = .{ 0, 1, 0, 3 };
                    raw.area = raw_box;
                    if (raw.i.params[0] == 2) {
                        raw.classes = 16;
                    } else if (raw.i.params[0] == 3 or raw.i.params[0] == 4) {
                        raw.classes = 64;
                    }
                    const raw_slice = try a.alloc(Item, 1);
                    raw_slice[0] = raw;
                    const s_gkey = hash(hash(0x73707269746501, s.keyWithSigs(r, &raw, sigs)), raw_box);
                    const aff = [6]f32{
                        spr.i.transform0[0], spr.i.transform0[1], spr.i.transform0[2],
                        spr.i.transform1[0], spr.i.transform1[1], spr.i.transform1[2],
                    };
                    var sp_spec = R.LayerSlice{
                        .box = raw_box,
                        .pose = .{ .affine = aff, .opacity = 1.0 },
                        .content_key = hash(s_gkey, aff),
                        .geom_key = s_gkey,
                        .z_pos = 26.0,
                    };
                    if (r.needsChromeLayer(1, raw_box, s_gkey)) {
                        if (r.cb == null) try r.begin();
                        sprite_list_out.* = try s.compileSubLayerClear(r, a, raw_slice, raw_box, .{ 0, 0, 0, 0 }, null);
                        sp_spec.list = sprite_list_out;
                    }
                    sprite_out.* = sp_spec;
                }
            }
        }
        const keys = s.clusterKeys(r, patch_items.items, patch_box, sigs);
        var slice_spec = R.LayerSlice{
            .box = patch_box,
            .content_key = keys.content,
            .geom_key = keys.geom,
            .z_pos = 25.0,
        };
        if (r.needsChromeLayer(0, patch_box, keys.geom)) {
            if (r.cb == null) try r.begin();
            list_out.* = try s.compileSubLayerClear(r, a, patch_items.items, patch_box, s.clear, null);
            slice_spec.list = list_out;
        }
        return slice_spec;
    }

    const ScreenBackdrop = struct { shift: [2]i32, bk: gpu.Backdrop };

    fn compileSubLayer(s: *const Scene, r: *R, a: A, sub_items: []const Item, rect_box: Box, lens_out: ?*?R.LensSpec) !gpu.DrawList {
        return s.compileSubLayerClear(r, a, sub_items, rect_box, .{ 0, 0, 0, 0 }, lens_out);
    }

    fn compileSubLayerClear(s: *const Scene, r: *R, a: A, sub_items: []const Item, rect_box: Box, clear_col: Vec4, lens_out: ?*?R.LensSpec) !gpu.DrawList {
        const bw: u32 = @intCast(rect_box.right - rect_box.left);
        const bh: u32 = @intCast(rect_box.bottom - rect_box.top);
        var screen_bk: ?ScreenBackdrop = null;
        for (sub_items) |*it| {
            if (it.effect == 1 or it.effect == 2) {
                const bk = backdrop(sampleRect(it), s.clipBounds(it.clip), it.blur);
                screen_bk = .{ .shift = .{ rect_box.left, rect_box.top }, .bk = bk };
                if (lens_out) |out| {
                    out.* = .{
                        .box = rect_box,
                        .sample_slot = it.region_slot orelse 0,
                        .sample_key = it.sample_key,
                        .bk = bk,
                        .sample_uniform = it.sample_color,
                        .sample_change = it.sample_change,
                    };
                }
                break;
            }
        }
        var local = Scene.init(a, bw, bh, clear_col);
        local.atlases = s.atlases;
        local.stops = s.stops;
        try local.clips.appendSlice(a, s.clips.items);
        try local.items.appendSlice(a, sub_items);
        local.translateInt(-rect_box.left, -rect_box.top);
        return local.compileInternal(r, a, local.items.items, true, null, .{ .screen_backdrop = screen_bk });
    }

    /// Maintain a single-texture ring-buffered offscreen scroll layer (`scroll_handles[0]`)
    /// and replace the scrollable item range with 1 or 2 batched textured quads. On incremental
    /// scroll, zero texture copy (`vkCmdCopyImage` / `scroll_copy`) is needed: only the newly
    /// exposed `|dy|` strip is rasterized into the wrapped band of the ring texture.
    fn prepareScrollBlit(s: *const Scene, a: A, r: *R, c: *Cache, split: usize, item_shift: usize, bands: ?ScrollBands) !?PreparedScroll {
        const sb = s.scroll_blit orelse {
            c.scroll_blit_valid = false;
            return null;
        };
        const blit_first = sb.first + item_shift;
        const blit_end = sb.end + item_shift;
        if ((sb.live and bands == null) or blit_first < split or blit_end <= blit_first or blit_end > s.items.items.len) {
            c.scroll_blit_valid = false;
            return null;
        }
        const sb_clip = if (sb.clip != none and sb.clip < s.clips.items.len) sb.clip else none;
        const view = sb.rect.intersect(s.clipBounds(sb_clip)).intersect(Box.full(s.width, s.height));
        if (view.empty()) {
            c.scroll_blit_valid = false;
            return null;
        }
        const opaque_clip = sb_clip == none or s.opaqueClips(sb_clip, view);
        // Check if the background behind `view` is a single uniform opaque color.
        // When uniform and not intersected by a rounded ancestor clip, clear scroll_buf to
        // that color and blit with BlendMode.none (zero destination readback). When non-uniform
        // (theme gradients, glass glows, wallpaper, or rounded outer island corners), render into
        // a premultiplied transparent scroll_buf ({0,0,0,0}) and composite with BlendMode.over so
        // anti-aliased rounded corners never double-blend with the underlying opaque fill.
        var uniform_color = s.clear;
        var uniform = opaque_clip and s.clear[3] >= 0.9999;
        if (opaque_clip) {
            for (s.items.items[0..blit_first]) |source| {
                const area = source.area.intersect(s.clipBounds(source.clip));
                if (area.intersect(view).empty()) continue;
                const inside = bounds(source.i.rect, -(@abs(source.i.radii[0]) + 1));
                const covers = source.classes == 2 and source.effect == 0 and source.flags == 0 and
                    source.i.params[0] == 0 and source.i.color[3] >= 0.9999 and source.i.params[3] >= 0.9999 and
                    source.i.transform0[3] == 0 and (source.clip == none or std.meta.eql(s.clipBounds(source.clip).intersect(view), view)) and
                    std.meta.eql(inside.intersect(view), view);
                if (covers) {
                    uniform = true;
                    uniform_color = source.i.color;
                } else {
                    uniform = false;
                }
            }
        }
        for (s.items.items[blit_first..blit_end]) |it| {
            if (it.effect != 0 or it.overlay_start != null or (!uniform and (it.flags & 6) != 0)) {
                c.scroll_blit_valid = false;
                return null;
            }
        }
        const layer_clear: Vec4 = if (uniform) uniform_color else .{ 0, 0, 0, 0 };
        const layer_key = hash(hash(sb.content_key, uniform), layer_clear);
        const bw: u32 = @intCast(view.right - view.left);
        const bh: u32 = @intCast(view.bottom - view.top);
        const ring_h = sb.ringHeight(r, view);
        const prefetch = bands != null and bands.?.row_clip != none;
        // A prefetched band is always complete, even at the bottom edge.
        // Growing the viewport only exposes additional bands. Their keys
        // are checked below just like rows revealed by a change in offset.
        var previous = c.scroll_blit_rect;
        var cache_view = view;
        const scroll_y = if (prefetch) sb.ringY(view) else sb.scroll_y_px;
        if (prefetch) cache_view.top = sb.ringTop(view);
        if (prefetch) previous.bottom = view.bottom;
        const same_cache = c.scroll_blit_valid and c.last_renderer == r and r.hasScrollLayer() and c.scroll_blit_key == layer_key and std.meta.eql(previous, cache_view) and c.scroll_blit_ring_h == ring_h;
        const dy_px: i32 = if (same_cache) c.scroll_blit_y -| scroll_y else 0;
        const paint = if (prefetch) bands.?.extent(view) else view;
        const row_clip = if (prefetch) bands.?.row_clip else sb_clip;
        const full_seed = !same_cache or @abs(dy_px) >= bh or (bands != null) != (c.scroll_bands != null) or
            prefetch != (c.scroll_bands != null and c.scroll_bands.?.row_clip != none) or
            (bands != null and c.scroll_bands != null and bands.?.height != c.scroll_bands.?.height);
        var strips: std.ArrayList(Box) = .empty;
        if (!full_seed) {
            const viewport = Box.full(bw, bh);
            if (dy_px != 0 and !prefetch) {
                var exposed = viewport;
                if (dy_px > 0) exposed.bottom = dy_px else exposed.top = exposed.bottom + dy_px;
                try strips.append(a, exposed);
            }
            if (bands) |*b| try b.changes(&c.scroll_bands.?, a, &strips, viewport);
        }

        const ring_y: u32 = if (full_seed) @intCast(view.top - paint.top) else @intCast(@mod(@as(i64, c.scroll_blit_ring_y) - dy_px, @as(i64, ring_h)));
        var ref: R.ScrollLayerRef = undefined;
        const rows = s.items.items[blit_first..blit_end];
        var local = Scene.init(a, bw, ring_h, layer_clear);
        local.atlases = s.atlases;
        local.stops = s.stops;
        if (full_seed) {
            if (r.cb == null) try r.begin();
            const indices = try a.alloc(usize, rows.len);
            var count: usize = 0;
            for (rows, 0..) |*it, idx| {
                if (it.area.intersect(paint).empty()) continue;
                indices[count] = idx;
                count += 1;
            }
            const full_list = try local.compileScroll(r, a, rows, .{ .indices = indices[0..count], .clips = s.clips.items, .row_clip = row_clip, .dx = -view.left, .dy = -paint.top }, null);
            ref = try r.updateScrollLayerRing(bw, ring_h, &full_list, &.{}, true);
        } else if (strips.items.len > 0) {
            if (r.cb == null) try r.begin();
            const indices = try a.alloc(usize, rows.len);

            // All dirty strips on the same side of the ring wrap share a translation
            // and a render pass, even when they are far apart on screen.
            const height: i32 = @intCast(ring_h);
            const offset: i32 = if (ring_y < view.top - paint.top) @intCast(ring_y + ring_h) else @intCast(ring_y);
            const texture = Box.full(bw, ring_h);
            for ([_]i32{ offset, offset - height }) |shift| {
                var areas: [compact_trigger]Box = undefined;
                var n: usize = 0;
                for (strips.items) |strip| {
                    var target = strip;
                    target.top += shift;
                    target.bottom += shift;
                    target = target.intersect(texture);
                    if (target.empty()) continue;
                    if (n < areas.len) {
                        areas[n] = target;
                        n += 1;
                    } else {
                        areas[n - 1] = combine(areas[n - 1], target);
                    }
                }
                if (n == 0) continue;
                var count: usize = 0;
                for (rows, 0..) |*it, idx| {
                    const hit = it.area.intersect(paint);
                    if (hit.empty()) continue;
                    for (areas[0..n]) |area| {
                        if (hit.top + shift - view.top < area.bottom and hit.bottom + shift - view.top > area.top) break;
                    } else continue;
                    indices[count] = idx;
                    count += 1;
                }
                const list = try local.compileScroll(r, a, rows, .{ .indices = indices[0..count], .clips = s.clips.items, .row_clip = row_clip, .dx = -view.left, .dy = shift - view.top }, areas[0..n]);
                ref = try r.updateScrollLayerRing(bw, ring_h, &list, areas[0..n], false);
            }
        } else {
            ref = try r.updateScrollLayerRing(bw, ring_h, null, &.{}, false);
        }
        c.scroll_blit_valid = true;
        c.scroll_bands = bands;
        c.scroll_blit_key = layer_key;
        c.scroll_blit_rect = cache_view;
        c.scroll_blit_y = scroll_y;
        c.scroll_blit_ring_y = ring_y;
        c.scroll_blit_ring_h = ring_h;

        const top_h: u32 = @min(bh, ring_h - ring_y);
        const bot_h: u32 = bh - top_h;
        const quad_count: usize = if (bot_h == 0) 1 else 2;
        const quads = try a.alloc(Item, quad_count);

        const v0 = number(ring_y) / number(ring_h);
        const v1 = number(ring_y + top_h) / number(ring_h);
        var q1 = Item{
            .i = std.mem.zeroes(gpu.Instance),
            .classes = 64,
            // Opaque uniform layer skips destination blend readback (BlendMode.none);
            // transparent layer composites premultiplied rows over the stationary backdrop.
            .flags = if (uniform) 4 else 0,
            .clip = sb_clip,
            .image = ref.handle,
            .revision = ref.revision,
            .area = .{ .left = view.left, .top = view.top, .right = view.right, .bottom = view.top + @as(i32, @intCast(top_h)) },
        };
        q1.i.rect = .{ number(view.left), number(view.top), number(bw), number(top_h) };
        q1.i.color = @splat(1);
        q1.i.params = .{ 4, 0, 0, 1 };
        q1.i.uv = .{ 0, v0, 1, v1 };
        q1.i.transform0[0] = 1;
        q1.i.transform1 = .{ 0, 1, 0, 3 };
        quads[0] = q1;

        if (bot_h > 0) {
            var q2 = q1;
            const y2 = view.top + @as(i32, @intCast(top_h));
            q2.area = .{ .left = view.left, .top = y2, .right = view.right, .bottom = view.bottom };
            q2.i.rect = .{ number(view.left), number(y2), number(bw), number(bot_h) };
            q2.i.uv = .{ 0, 0, 1, number(bot_h) / number(ring_h) };
            quads[1] = q2;
        }
        return .{
            .before = s.items.items[split..blit_first],
            .rows = rows,
            .after = s.items.items[blit_end..],
            .quads = quads,
            .view = view,
            .ring_y = ring_y,
            .ring_h = ring_h,
            .uniform = uniform,
            .dirty_pixels = full_seed or strips.items.len > 0,
        };
    }

    /// Record an uncached reference frame into an already open renderer frame.
    pub fn renderWhole(s: *Scene, r: *R, present: bool) !void {
        s.materializeOverlayPose();
        var arena = std.heap.ArenaAllocator.init(s.a);
        defer arena.deinit();
        try r.submitFrame(0, &try s.compile(r, arena.allocator(), s.items.items, false, null), null, &.{}, present);
    }
    /// Record a retained canvas in the current frame. The high ID bit is reserved for clip masks.
    pub fn captureCanvas(s: *Scene, r: *R, id: u64) !u64 {
        s.materializeOverlayPose();
        var arena = std.heap.ArenaAllocator.init(s.a);
        defer arena.deinit();
        if (id >> 63 != 0) return error.ReservedCanvasId;
        return r.drawCanvas(id, &try s.compile(r, arena.allocator(), s.items.items, false, null));
    }
    /// The returned handle is consumed only by themeWave. A compositor can
    /// keep the background primitives instead of creating a pixel canvas.
    pub fn captureThemeBackdrop(s: *Scene, r: *R, id: u64) !u64 {
        if (comptime !@hasDecl(R, "drawThemeBackdrop")) return s.captureCanvas(r, id);
        s.materializeOverlayPose();
        var arena = std.heap.ArenaAllocator.init(s.a);
        defer arena.deinit();
        return r.drawThemeBackdrop(id, &try s.compile(r, arena.allocator(), s.items.items, false, null));
    }
    fn clipBounds(s: *const Scene, idx: usize) Box {
        return if (idx == none) Box.full(s.width, s.height) else s.clips.items[idx].bounds;
    }
    /// Returns true if `q` lies strictly inside the opaque region of `first` and every ancestor clip
    /// (allowing placement near straight edges as long as it clears rounded corners).
    fn rectInsideClips(s: *const Scene, first: usize, q: Rect) bool {
        var idx = first;
        while (idx != none and idx < s.clips.items.len) {
            const clip = s.clips.items[idx];
            idx = clip.parent;
            if (clip.radius < 0) return false;
            const c = clip.rect;
            const x = @min(q[0] - c[0], (c[0] + c[2]) - (q[0] + q[2]));
            const y = @min(q[1] - c[1], (c[1] + c[3]) - (q[1] + q[3]));
            if (x < 0 or y < 0) return false;
            if (clip.radius > 0 and x < clip.radius and y < clip.radius) return false;
        }
        return true;
    }

    // Rectangular clips are enforced by the scissor. Stay clear of the
    // antialiasing fringe and the entire rounded corner of every ancestor.
    fn opaqueClip(clip: Clip, area: Box) bool {
        if (clip.radius == 0) return true;
        if (clip.radius < 0) return false;
        const q = clip.rect;
        const x = @min(number(area.left) - q[0], q[0] + q[2] - number(area.right));
        const y = @min(number(area.top) - q[1], q[1] + q[3] - number(area.bottom));
        // The corner is circular. Its bounding square can overlap a
        // perfectly interior child (for example the Files tab). Keep two
        // pixels of margin from the actual arc before eliding its mask.
        if (@min(x, y) < 2) return false;
        if (@max(x, y) >= clip.radius + 2) return true;
        // Expand in both axes, including a fractional translation into
        // the diagonal corner of the antialiasing footprint.
        const dx = @max(0, clip.radius + 2 - x);
        const dy = @max(0, clip.radius + 2 - y);
        return dx * dx + dy * dy <= clip.radius * clip.radius;
    }
    fn opaqueClipsUntil(s: *const Scene, first: usize, stop: usize, area: Box) bool {
        var idx = first;
        while (idx != none and idx != stop) {
            const clip = s.clips.items[idx];
            if (!opaqueClip(clip, area)) return false;
            idx = clip.parent;
        }
        return true;
    }
    fn opaqueClips(s: *const Scene, first: usize, area: Box) bool {
        return s.opaqueClipsUntil(first, none, area);
    }
    // The scissor already cuts off a scrolling child at integer pane edges.
    // If its whole visible box misses the corner arcs, only the child's own
    // radius needs evaluation. A fractional parent edge rounds out of bounds
    // and still needs the combined mask.
    fn scissorInsideClips(s: *const Scene, first: usize, visible: Box) bool {
        return !visible.empty() and s.rectInsideClips(first, .{
            number(visible.left),                 number(visible.top),
            number(visible.right - visible.left), number(visible.bottom - visible.top),
        });
    }
    fn insideRoundedShell(clip: Clip, region: Box) bool {
        if (region.empty()) return true;
        const q = clip.rect;
        const x = @min(number(region.left) - q[0], q[0] + q[2] - number(region.right));
        const y = @min(number(region.top) - q[1], q[1] + q[3] - number(region.bottom));
        return @min(x, y) >= 0 and @max(x, y) >= clip.radius + 1;
    }

    // One stationary pane clip can be applied after scrolling. Preserve
    // the original pane coordinates when the view ends above the composer.
    // Multiple intersecting arcs or a fractional edge need the full path.
    fn roundedScrollShell(s: *const Scene, first: usize, view: Box) usize {
        var idx = first;
        var shell: usize = none;
        while (idx != none and idx < s.clips.items.len) {
            const clip = s.clips.items[idx];
            const current = idx;
            idx = clip.parent;
            if (clip.radius == 0 or opaqueClip(clip, view)) continue;
            if (shell != none or !(clip.radius >= 1) or 2 * clip.radius > @min(clip.rect[2], clip.rect[3])) return none;
            for (clip.rect) |v| if (@floor(v) != v) return none;
            if (!std.meta.eql(view.intersect(bounds(clip.rect, 0)), view)) return none;
            shell = current;
        }
        return shell;
    }
    fn layeredClipSafe(s: *const Scene, first: usize, view: Box, coverage: *const ScrollCoverage, rows: []const Item) bool {
        var idx = first;
        while (idx != none and idx < s.clips.items.len) {
            const clip = s.clips.items[idx];
            idx = clip.parent;
            if (clip.radius == 0) continue;
            if (clip.radius < 0) return false;
            // An integer viewport can extend a fraction of a pixel past
            // the pane. Only ink in the transparent ring can cross a clip.
            // Refine a coarse bounding box that combines distant rows.
            for (coverage.boxes[0..coverage.count]) |region| {
                if (insideRoundedShell(clip, region)) continue;
                for (rows) |it| {
                    const ink = it.area.intersect(view).intersect(s.clipBounds(it.clip));
                    if (!insideRoundedShell(clip, ink)) return false;
                }
                break;
            }
        }
        return true;
    }
    fn clipped(s: *Scene, r: *R, idx: usize, i: *gpu.Instance, b: *gpu.DrawBatch, cached: bool) anyerror!void {
        if (idx == none) return;
        const clip = &s.clips.items[idx];
        b.scissor = b.scissor.intersect(bounds(clip.rect, 0));
        if (clip.radius == 0) return s.clipped(r, clip.parent, i, b, cached);
        var ancestor = clip.parent;
        while (ancestor != none and s.clips.items[ancestor].radius == 0) {
            b.scissor = b.scissor.intersect(bounds(s.clips.items[ancestor].rect, 0));
            ancestor = s.clips.items[ancestor].parent;
        }
        // A small item can touch a child's rounded edge while remaining far
        // from every rounded parent edge. Test only the pixels it can cover
        // before allocating a mask the size of the entire clip. Recursive
        // masks have no item bounds. Keep full renders as the reference.
        const visible = s.clipBounds(idx);
        const coverage = if (cached and !b.bounds.empty()) visible.intersect(b.bounds) else visible;
        // Only translations may rely on item bounds. The full scissor is
        // in screen space even when a thumbnail scales inside a fixed clip.
        const translation = i.transform0[0] == 1 and i.transform0[1] == 0 and i.transform1[0] == 0 and i.transform1[1] == 1;
        if (ancestor != none and ((translation and s.opaqueClips(ancestor, coverage)) or
            (cached and !b.bounds.empty() and s.scissorInsideClips(ancestor, visible))))
        {
            b.scissor = b.scissor.intersect(visible);
            ancestor = none;
        }
        if (ancestor == none) {
            if (clip.radius < 0) b.flags |= 1;
            i.transform1[3] = 0;
            i.clip = clip.rect;
            i.clip_radii = @splat(clip.radius);
            return;
        }
        b.scissor = b.scissor.intersect(visible);
        if (b.scissor.empty()) return;
        if (cached and !b.bounds.empty() and s.opaqueClips(idx, b.bounds.intersect(b.scissor))) return;

        // Keep small masks in local coordinates, even at the viewport edge.
        // The scissor handles cropping. Full renders retain the reference path.
        const whole = bounds(clip.rect, 0);
        const local = cached and areaSize(whole) <= 512 * 1024 and
            whole.right - whole.left <= s.width and whole.bottom - whole.top <= s.height and
            s.opaqueClips(clip.parent, visible);
        const area = if (local) whole else visible;
        if (clip.mask == 0) clip.mask = try s.roundedMask(r, idx, area, local, cached);
        b.clip_mask = clip.mask;
        i.transform1[3] = 1;
        i.clip = .{ number(area.left), number(area.top), number(area.right - area.left), number(area.bottom - area.top) };
    }
    fn roundedMask(s: *Scene, r: *R, idx: usize, area: Box, local: bool, cached: bool) !u64 {
        const clip = &s.clips.items[idx];
        const primary = (@as(u64, 1) << 63) | idx;
        var id = primary;
        const q = Rect{ clip.rect[0] - number(area.left), clip.rect[1] - number(area.top), clip.rect[2], clip.rect[3] };
        const size = [2]i32{ area.right - area.left, area.bottom - area.top };
        const mask_key = if (local) hash(hash(hash(0, q), clip.radius), size) else hash(clip.key, area);
        // Fractional DPI can alternate between two exact local origins.
        // Bound the second slot to 1 MiB per scrolling clip and never
        // round away a subpixel difference in the mask key.
        const ids = [_]u64{ primary, primary | (@as(u64, 1) << 62) };
        const count: usize = if (local and s.scroll_base != null and areaSize(area) <= 256 * 1024) 2 else 1;
        var oldest: u64 = std.math.maxInt(u64);
        for (ids[0..count]) |slot| {
            const handle = r.resources.canvases.get(slot) orelse {
                id = slot;
                break;
            };
            const texture = r.resources.textures.getPtr(handle).?;
            if (texture.clip_key == mask_key) return handle;
            if (texture.last_frame < oldest) {
                oldest = texture.last_frame;
                id = slot;
            }
        }
        var mask = std.mem.zeroes(gpu.Instance);
        mask.rect = q;
        mask.radii = @splat(clip.radius);
        mask.color = @splat(1);
        mask.params[3] = 1;
        mask.transform0[0] = 1;
        mask.transform1 = .{ 0, 1, 0, 3 };
        var batch = std.mem.zeroes(gpu.DrawBatch);
        batch.scissor = Box.full(s.width, s.height);
        batch.count = 1;
        batch.classes = 2;
        batch.flags = @intFromBool(clip.radius < 0);
        if (!local) try s.clipped(r, clip.parent, &mask, &batch, cached);
        var list = std.mem.zeroes(gpu.DrawList);
        mask.clip[0] -= number(area.left);
        mask.clip[1] -= number(area.top);
        list.width = @intCast(area.right - area.left);
        list.height = @intCast(area.bottom - area.top);
        batch.scissor = Box.full(list.width, list.height);
        list.instances = @ptrCast(&mask);
        list.instance_count = 1;
        list.batches = @ptrCast(&batch);
        list.batch_count = 1;
        const handle = try r.drawMaskCanvas(id, &list);
        r.resources.textures.getPtr(handle).?.clip_key = mask_key;
        return handle;
    }
    fn itemOpaqueCore(s: *const Scene, it: *const Item, clip_box: Box) ?Box {
        if (it.effect != 0 or (it.flags & 3) != 0 or it.i.transform0[3] != 0 or it.i.params[3] < 0.9999) return null;
        if (it.clip != none and !s.opaqueClips(it.clip, clip_box)) return null;
        const opaque_fill = (it.classes == 2 and it.i.params[0] == 0 and it.i.color[3] >= 0.9999) or
            (it.classes == 4 and (it.i.params[2] == 4 or it.i.params[2] == 5 or it.i.params[2] == 8) and blk: {
                if (it.stops_len == 0) break :blk false;
                for (s.stops.items[it.stops_start..][0..it.stops_len]) |st| {
                    if (st.color[3] < 0.9999) break :blk false;
                }
                break :blk true;
            });
        if (!opaque_fill) return null;
        var radius: f32 = 0;
        for (it.i.radii) |rv| radius = @max(radius, @abs(rv));
        const q = it.i.rect;
        const pad = radius + 2;
        if (q[2] <= 2 * pad or q[3] <= 2 * pad) return null;
        const core = Box{
            .left = @intFromFloat(@ceil(q[0] + pad)),
            .top = @intFromFloat(@ceil(q[1] + pad)),
            .right = @intFromFloat(@floor(q[0] + q[2] - pad)),
            .bottom = @intFromFloat(@floor(q[1] + q[3] - pad)),
        };
        const clipped_core = core.intersect(clip_box);
        return if (areaSize(clipped_core) >= 20_000) clipped_core else null;
    }

    fn isOpaqueBlendNone(s: *const Scene, it: *const Item, i: *const gpu.Instance, b: *const gpu.DrawBatch) bool {
        if (b.effect_id != 0 or (b.flags & 3) != 0 or b.clip_mask != 0) return false;
        if (i.transform0[3] != 0 or i.transform1[3] != 3 or i.params[3] < 0.9999) return false;
        if (i.radii[0] != 0 or i.radii[1] != 0 or i.radii[2] != 0 or i.radii[3] != 0) return false;
        if (areaSize(b.bounds.intersect(b.scissor)) < 20_000) return false;
        const q = i.rect;
        if (@floor(q[0]) != q[0] or @floor(q[1]) != q[1] or @floor(q[0] + q[2]) != q[0] + q[2] or @floor(q[1] + q[3]) != q[1] + q[3]) return false;
        if (b.classes == 2 and i.params[0] == 0 and i.color[3] >= 0.9999) return true;
        if (b.classes == 4 and (i.params[2] == 4 or i.params[2] == 5 or i.params[2] == 8) and it.stops_len > 0) {
            for (s.stops.items[it.stops_start..][0..it.stops_len]) |st| {
                if (st.color[3] < 0.9999) return false;
            }
            return true;
        }
        return false;
    }

    fn compile(s: *Scene, r: *R, a: A, items: []const Item, cached: bool, damage: ?[]const Box) !gpu.DrawList {
        const native_layers = if (comptime @hasDecl(R, "isNativeLayerTree")) cached and r.isNativeLayerTree() else false;
        return s.compileInternal(r, a, items, cached, damage, .{ .native_layers = native_layers });
    }

    fn compileInternal(s: *Scene, r: *R, a: A, items: []const Item, cached: bool, damage: ?[]const Box, options: struct {
        screen_backdrop: ?ScreenBackdrop = null,
        scroll_items: ?ScrollItems = null,
        native_layers: bool = false,
    }) !gpu.DrawList {
        const scroll_items = options.scroll_items;
        const screen_backdrop = options.screen_backdrop;
        // A capture between frames can reuse a scratch canvas ID. Only reuse
        // its mask inside this compilation, while the recorded contents are known.
        for (s.clips.items) |*clip| clip.mask = 0;
        var batches: std.ArrayList(gpu.DrawBatch) = .empty;
        var backs: std.ArrayList(gpu.Backdrop) = .empty;
        var stops: std.ArrayList(Stop) = .empty;
        var uniforms: std.ArrayList(WaveUniforms) = .empty;
        const item_count = if (scroll_items) |src| src.indices.len else items.len;
        const instances = try a.alloc(gpu.Instance, item_count);
        const full_box = Box.full(s.width, s.height);
        const enclosing = if (damage) |areas| Box.enclosing(areas, full_box) else full_box;
        // Exact reverse-order opaque occlusion culling: drop items completely
        // covered by a later large opaque fill (reset across backdrop effects so
        // glass/blur always sees its complete underlay).
        const occluded = try a.alloc(bool, item_count);
        @memset(occluded, false);
        if (item_count > 1) {
            var occluders: [8]Box = undefined;
            var occ_count: usize = 0;
            var rev = item_count;
            while (rev > 0) {
                rev -= 1;
                const shifted = if (scroll_items) |src| src.at(items, rev) else undefined;
                const it = if (scroll_items != null) &shifted else &items[rev];
                if (it.effect != 0) {
                    occ_count = 0;
                    continue;
                }
                // Until the first opaque fill, glyphs and other non-fills
                // can neither hide another item nor be occluded.
                const fill = it.classes == 2 or it.classes == 4;
                if (!fill and occ_count == 0) continue;
                const clip_box = s.clipBounds(it.clip);
                const vis = it.area.intersect(clip_box);
                if (!vis.empty() and occ_count > 0) {
                    for (occluders[0..occ_count]) |occ| {
                        if (std.meta.eql(occ.intersect(vis), vis)) {
                            occluded[rev] = true;
                            break;
                        }
                    }
                }
                if (fill and !occluded[rev] and occ_count < occluders.len) {
                    if (s.itemOpaqueCore(it, clip_box)) |core| {
                        occluders[occ_count] = core;
                        occ_count += 1;
                    }
                }
            }
        }
        var used: usize = 0;
        var prev_hollow = false;
        for (0..item_count) |item_idx| {
            if (occluded[item_idx]) continue;
            const shifted = if (scroll_items) |src| src.at(items, item_idx) else undefined;
            const it = if (scroll_items != null) &shifted else &items[item_idx];
            if (damage) |areas| {
                if (it.area.intersect(enclosing).empty()) continue;
                for (areas) |area| {
                    if (!it.area.intersect(area).empty()) break;
                } else continue;
            }
            const i = &instances[used];
            i.* = it.i;
            var b = std.mem.zeroes(gpu.DrawBatch);
            b.start = @intCast(used);
            b.count = 1;
            b.bounds = it.area;
            b.scissor = Box.full(s.width, s.height);
            // Keep whole renders on the original path for pixel comparisons.
            b.classes = if (!cached and it.classes & 1 != 0) 1 else it.classes;
            b.flags = it.flags;
            b.image = it.image;
            b.effect_id = it.effect;
            // Fold translation and uniform reveal scale into the compiled
            // instance. Keep recorded poses intact for damage and animation.
            // This reuses the ordinary paint pipelines on the very first
            // session switch instead of compiling local-coverage shaders.
            // Only lower thin fills translated by a UI pose. Explicit local
            // geometry (class 1), e.g. diagram strokes, needs supersampling
            // even when a particular segment happens to be horizontal.
            const simple_fill = it.classes != 1 and i.params[0] == 0 and i.params[1] == 0 and i.border[3] == 0 and
                (i.params[2] == 0 or i.params[2] == 4);
            const simple_glyph = it.classes != 1 and (i.params[0] == 2 or i.params[0] == 3);
            const scale = i.transform0[0];
            const kind = i.params[0];
            // Core Animation can scale the layer itself. Keep its local geometry
            // stable so glyph runs, shadow paths and card bounds stay reusable.
            const scalable = !options.native_layers and it.classes != 1 and ((kind == 0 and i.params[1] != 1) or
                kind == 1 or kind == 2 or kind == 3 or kind == 4);
            if (b.effect_id == 0 and i.transform0[3] != 0 and
                (scale == 1 or (scale > 0 and scalable)) and i.transform1[1] == scale and
                i.transform0[1] == 0 and i.transform1[0] == 0 and
                i.transform2[0] == 0 and i.transform2[1] == 0 and i.transform2[2] == 0 and
                (simple_fill or simple_glyph or (i.rect[2] * scale >= 2 and i.rect[3] * scale >= 2)))
            {
                const tx = i.transform0[2];
                const ty = i.transform1[2];
                if (scale != 1) {
                    for (&i.rect) |*v| v.* *= scale;
                    // Glyph radii/inner carry gamma coefficients and flags.
                    // UVs are texture coordinates except on borders and shadows.
                    if (!simple_glyph) {
                        for (&i.radii) |*v| v.* *= scale;
                    }
                    if (kind == 0 or kind == 1) {
                        for (&i.inner) |*v| v.* *= scale;
                        for (&i.uv) |*v| v.* *= scale;
                        if (kind == 1) {
                            i.params[2] *= scale;
                        } else if (i.params[2] != 0) {
                            // Linear endpoints, radial center/radius, or
                            // conic center. Keep the conic angle in radians.
                            const n: usize = if (i.params[2] == 6) 2 else if (i.params[2] == 8) 3 else 4;
                            for (i.grad[0..n]) |*v| v.* *= scale;
                        }
                    }
                }
                i.rect[0] += tx;
                i.rect[1] += ty;
                if (kind == 1) {
                    i.uv[0] += tx;
                    i.uv[1] += ty;
                    b.classes = 8;
                } else if (kind == 0) {
                    if (i.params[2] != 0) {
                        const gmode = i.params[2];
                        if (gmode == 4 or gmode == 5) {
                            i.grad[0] += tx;
                            i.grad[1] += ty;
                            i.grad[2] += tx;
                            i.grad[3] += ty;
                        } else if (gmode == 8 or gmode == 6) {
                            i.grad[0] += tx;
                            i.grad[1] += ty;
                        }
                    }
                    b.classes = if (i.border[3] == 0 and i.params[1] == 0 and i.params[2] == 0) 2 else 4;
                } else if (kind == 2) {
                    b.classes = 16;
                } else if (kind == 7) {
                    b.classes = 256;
                } else {
                    b.classes = 64;
                }
                i.transform0 = .{ 1, 0, 0, 0 };
                i.transform1[0] = 0;
                i.transform1[1] = 1;
                i.transform1[2] = 0;
            }
            try s.clipped(r, it.clip, i, &b, cached);
            // For radial glows with tightened non-zero disk bounds, clip hardware scissor
            // directly so full-screen / full-island radial glows skip 65-88% empty pixels.
            if (it.classes == 4 and i.params[2] == 8 and i.transform0[3] == 0) {
                b.scissor = b.scissor.intersect(b.bounds);
            }
            if (b.scissor.intersect(b.bounds).empty() or (cached and it.uniform_blur)) continue;
            if (s.isOpaqueBlendNone(it, i, &b)) b.flags |= 4;
            used += 1;
            if (it.stops_len > 0) {
                i.color2 = .{ number(stops.items.len), number(it.stops_len), 0, 0 };
                try stops.appendSlice(a, s.stops.items[it.stops_start..][0..it.stops_len]);
            }
            if (i.params[0] == 2 or i.params[0] == 3) {
                const dim = if (i.params[0] == 2) s.atlases.mask_size else s.atlases.color_size;
                for (&i.uv, 0..) |*v, k| v.* /= number(dim[k % 2]);
            }
            if (it.effect != 0) {
                if (comptime @hasDecl(gpu, "theme_wave_shader")) {
                    try r.shaders.register(it.effect, if (it.effect == 3) 0 else @intCast(it.effect), if (it.effect == 3) gpu.theme_wave_shader else &.{});
                }
                if (it.effect == 3) {
                    b.flags |= 8;
                    b.uniform_offset = @intCast(uniforms.items.len * @sizeOf(WaveUniforms));
                    b.uniform_len = @sizeOf(WaveUniforms);
                    try uniforms.append(a, s.waves.items[it.wave]);
                    b.shader_textures = .{ it.textures[0], it.textures[1], 0, 0 };
                } else {
                    const bk = if (screen_backdrop) |sbk| sbk.bk else backdrop(sampleRect(it), b.scissor, it.blur);
                    if (it.effect == 1) i.resolveGlass(&bk);
                    if (cached) if (it.region_slot) |slot| {
                        b.flags |= gpu.retained_sample;
                        b.shader_textures[0] = slot;
                        b.shader_textures[1] = it.sample_key;
                        if (it.sample_color) |solid| {
                            b.flags |= gpu.uniform_sample;
                            b.shader_textures[2..4].* = @bitCast(solid);
                        } else if (it.sample_change) |change| {
                            b.flags |= gpu.partial_sample;
                            b.shader_textures[2..4].* = @bitCast([4]i32{ change.left, change.top, change.right, change.bottom });
                        }
                    };
                    try backs.append(a, bk);
                    b.backdrop_index = @intCast(backs.items.len);
                    i.params[2] = number(bk.down.down);
                    const ox = if (screen_backdrop) |sbk| bk.down.origin[0] - sbk.shift[0] else bk.down.origin[0];
                    const oy = if (screen_backdrop) |sbk| bk.down.origin[1] - sbk.shift[1] else bk.down.origin[1];
                    i.uv = .{ number(ox), number(oy), number(bk.width), number(bk.height) };
                }
            }
            const cur_hollow = blk: {
                const hc = hollowCenter(it);
                break :blk !hc.empty() and areaSize(hc.intersect(b.scissor)) >= 20_000;
            };
            if (batches.items.len > 0 and b.effect_id == 0) {
                const prev = &batches.items[batches.items.len - 1];
                const same_state = prev.start + prev.count == b.start and prev.effect_id == 0 and
                    prev.flags == b.flags and prev.image == b.image and prev.clip_mask == b.clip_mask and
                    std.meta.eql(prev.scissor, b.scissor);
                // Merge adjacent plain-box / fill-border / glyph items in paint order
                // into a single specialized multi-class pipeline (2 | 4 | 16) to slash
                // draw calls and pipeline binds, while keeping large hollow shapes
                // isolated so transparentCenter can skip their empty interiors.
                const mergeable_triad: u32 = 2 | 4 | 16;
                const same_xform = (prev.classes & 1) == (b.classes & 1);
                const triad_compat = !prev_hollow and !cur_hollow and same_xform and
                    prev.classes != 1 and b.classes != 1 and
                    ((prev.classes | b.classes) & ~(mergeable_triad | 1)) == 0;
                if (same_state and (prev.classes == b.classes or triad_compat)) {
                    prev.classes |= b.classes;
                    prev.count += 1;
                    prev.bounds = combine(prev.bounds, b.bounds);
                    prev_hollow = prev_hollow and cur_hollow;
                    continue;
                }
            }
            prev_hollow = cur_hollow;
            try batches.append(a, b);
        }
        // Promote finalized uniform-radius plain-box / uniform-width solid-border /
        // grayscale-glyph batches (no dashed strokes, gradients, shadows, transforms,
        // continuous corners, or clip masks) to the compact 6-location zero-SSBO fast_ui
        // shader without splitting any merged {2, 4, 16} batches.
        for (batches.items) |*b| {
            if (b.effect_id != 0 or (b.flags & 1) != 0 or (b.flags & gpu.liquid_button_batch) != 0 or b.clip_mask != 0) continue;
            if (b.classes == 0 or (b.classes & ~@as(u32, 2 | 4 | 16)) != 0) continue;
            var ok = true;
            for (instances[b.start..][0..b.count]) |inst| {
                if (inst.transform0[3] != 0 or (inst.transform1[3] != 0 and inst.transform1[3] != 3) or
                    inst.transform2[0] != 0 or inst.transform2[1] != 0 or inst.transform2[2] != 0)
                {
                    ok = false;
                    break;
                }
                if (inst.transform1[3] == 0 and (inst.clip_radii[0] != inst.clip_radii[1] or inst.clip_radii[0] != inst.clip_radii[2] or inst.clip_radii[0] != inst.clip_radii[3])) {
                    ok = false;
                    break;
                }
                if (inst.params[0] == 0) {
                    if (inst.params[1] != 0 or inst.params[2] != 0) {
                        ok = false;
                        break;
                    }
                    if (inst.radii[0] != inst.radii[1] or inst.radii[0] != inst.radii[2] or inst.radii[0] != inst.radii[3]) {
                        ok = false;
                        break;
                    }
                    if (inst.border[3] > 0 and (inst.uv[0] != inst.uv[1] or inst.uv[0] != inst.uv[2] or inst.uv[0] != inst.uv[3])) {
                        ok = false;
                        break;
                    }
                } else if (inst.params[0] != 2) {
                    ok = false;
                    break;
                }
            }
            if (ok) {
                b.flags |= gpu.fast_ui_batch;
                continue;
            }
            // Promote finalized pure linear/radial sRGB gradient batches (e.g. theme
            // backdrops, island washes, optical sheen) to the compact -O fast_grad shader.
            if (b.classes == 4) {
                var grad_ok = true;
                for (instances[b.start..][0..b.count]) |inst| {
                    if (inst.transform0[3] != 0 or (inst.transform1[3] != 0 and inst.transform1[3] != 3) or
                        inst.transform2[0] != 0 or inst.transform2[1] != 0 or inst.transform2[2] != 0 or
                        inst.params[0] != 0 or inst.params[1] != 0 or
                        (inst.params[2] != 4 and inst.params[2] != 8) or inst.border[3] != 0)
                    {
                        grad_ok = false;
                        break;
                    }
                    if (inst.radii[0] != inst.radii[1] or inst.radii[0] != inst.radii[2] or inst.radii[0] != inst.radii[3]) {
                        grad_ok = false;
                        break;
                    }
                    if (inst.transform1[3] == 0 and (inst.clip_radii[0] != inst.clip_radii[1] or inst.clip_radii[0] != inst.clip_radii[2] or inst.clip_radii[0] != inst.clip_radii[3])) {
                        grad_ok = false;
                        break;
                    }
                }
                if (grad_ok) b.flags |= gpu.fast_grad_batch;
            }
        }
        // Promote finalized non-transformed, non-continuous, unmasked analytical
        // shadow batches (classes == 8) to the compact -O fast_shadow shader.
        for (batches.items) |*b| {
            if (b.effect_id != 0 or b.classes != 8 or (b.flags & 7) != 0 or b.clip_mask != 0) continue;
            var sh_ok = true;
            for (instances[b.start..][0..b.count]) |inst| {
                if (inst.transform0[3] != 0 or (inst.transform1[3] != 0 and inst.transform1[3] != 3) or
                    inst.transform2[0] != 0 or inst.transform2[1] != 0 or inst.transform2[2] != 0 or
                    inst.params[0] != 1)
                {
                    sh_ok = false;
                    break;
                }
                if (inst.radii[0] != inst.radii[1] or inst.radii[0] != inst.radii[2] or inst.radii[0] != inst.radii[3] or
                    inst.inner[0] != inst.inner[1] or inst.inner[0] != inst.inner[2] or inst.inner[0] != inst.inner[3])
                {
                    sh_ok = false;
                    break;
                }
                if (inst.transform1[3] == 0 and (inst.clip_radii[0] != inst.clip_radii[1] or inst.clip_radii[0] != inst.clip_radii[2] or inst.clip_radii[0] != inst.clip_radii[3])) {
                    sh_ok = false;
                    break;
                }
            }
            if (sh_ok) b.flags |= gpu.fast_shadow_batch;
        }
        var l = std.mem.zeroes(gpu.DrawList);
        l.width = s.width;
        l.height = s.height;
        l.clear_rgba = theme.premul(s.clear);
        l.mask_atlas = s.atlases.mask;
        l.color_atlas = s.atlases.color;
        l.instances = @ptrCast(instances.ptr);
        l.instance_count = @intCast(used);
        l.batches = batches.items.ptr;
        l.batch_count = @intCast(batches.items.len);
        l.backdrops = backs.items.ptr;
        l.backdrop_count = @intCast(backs.items.len);
        l.uniform_data = @ptrCast(uniforms.items.ptr);
        l.uniform_data_len = @intCast(uniforms.items.len * @sizeOf(WaveUniforms));
        l.stops = @ptrCast(stops.items.ptr);
        l.stop_float_count = @intCast(stops.items.len * 8);
        return l;
    }
};

// A newly frozen snapshot may still contain pixels from an older prefix.
// Repair each pixel on its first restore. Keep the rest for future tabs.
fn takeStaleAreas(a: A, c: *Cache, areas: []const Box) ![]const Box {
    var needed: std.ArrayList(Box) = .empty;
    const stale = &c.stale_prefix;
    for (areas) |area| {
        var i = stale.items.len;
        while (i > 0) {
            i -= 1;
            const box = stale.items[i];
            const hit = area.intersect(box);
            if (hit.empty()) continue;
            try addArea(a, &needed, hit);
            _ = stale.swapRemove(i);
            for (box.outside(hit)) |piece| {
                if (!piece.empty()) try stale.append(c.allocator, piece);
            }
        }
    }
    return needed.items;
}

fn hollowCenter(it: *const Item) Box {
    if (it.effect != 0 or (it.flags & ~@as(u32, 1)) != 0 or it.i.transform0[3] != 0) return std.mem.zeroes(Box);
    const shadow = it.classes == 8;
    if (shadow) {
        if (it.i.params[0] != 1 or it.i.params[1] != 0) return std.mem.zeroes(Box);
    } else if (it.classes == 4) {
        const conic = it.i.params[1] == 2 and it.i.params[2] == 6;
        const plain_or_dashed = (it.i.params[1] == 0 or it.i.params[1] == 1) and it.i.params[2] == 0;
        if (it.i.params[0] != 0 or it.i.color[3] != 0 or (!plain_or_dashed and !conic)) return std.mem.zeroes(Box);
    } else return std.mem.zeroes(Box);
    const q = if (shadow) it.i.uv else it.i.rect;
    var radius: f32 = 0;
    var width: f32 = 0;
    for (0..4) |j| {
        radius = @max(radius, @abs(it.i.inner[j]), @abs(it.i.radii[j]));
        if (!shadow) width = @max(width, @abs(it.i.uv[j]));
    }
    const pad = width + radius + 2;
    if (q[2] <= 2 * pad or q[3] <= 2 * pad) return std.mem.zeroes(Box);
    return .{
        .left = @intFromFloat(@ceil(q[0] + pad)),
        .top = @intFromFloat(@ceil(q[1] + pad)),
        .right = @intFromFloat(@floor(q[0] + q[2] - pad)),
        .bottom = @intFromFloat(@floor(q[1] + q[3] - pad)),
    };
}

fn addStampDamage(a: A, damage: *std.ArrayList(Box), st: Stamp) !void {
    if (st.area.empty()) return;
    if (!st.hollow.empty()) {
        const skip = st.area.intersect(st.hollow);
        if (!skip.empty() and areaSize(skip) >= 20_000) {
            for (st.area.outside(skip)) |strip| try addArea(a, damage, strip);
            return;
        }
    }
    try addArea(a, damage, st.area);
}

const StampIndex = struct {
    base: usize,
    head: std.AutoHashMapUnmanaged(u64, usize) = .empty,
    next: []usize = &.{},

    fn deinit(self: *StampIndex, a: A) void {
        self.head.deinit(a);
        if (self.next.len > 0) a.free(self.next);
        self.* = .{ .base = 0 };
    }

    fn build(a: A, stamps: []const Stamp, start: usize, end: usize) !StampIndex {
        const len = end - start;
        const next = try a.alloc(usize, len);
        errdefer a.free(next);
        var head: std.AutoHashMapUnmanaged(u64, usize) = .empty;
        errdefer head.deinit(a);
        try head.ensureTotalCapacity(a, @intCast(@min(len, 65536)));
        // Insert in reverse so head points to the earliest index and next chains forward.
        var idx = len;
        while (idx > 0) {
            idx -= 1;
            const st = stamps[start + idx];
            if (st.key == 0 or st.area.empty()) {
                next[idx] = none;
                continue;
            }
            const gop = try head.getOrPut(a, st.key);
            if (gop.found_existing) {
                next[idx] = gop.value_ptr.*;
                gop.value_ptr.* = start + idx;
            } else {
                next[idx] = none;
                gop.value_ptr.* = start + idx;
            }
        }
        return .{ .base = start, .head = head, .next = next };
    }

    /// Find the earliest matching stamp at index > min_idx (within max_shift).
    /// When possible, require a 2-stamp confirmation to avoid false resync on repeated single items.
    fn findMatch(idx: *StampIndex, haystack: []const Stamp, end: usize, needle: Stamp, needle_next: ?Stamp, min_idx: usize, max_shift: usize) ?usize {
        if (needle.key == 0 or needle.area.empty()) return null;
        const head_ptr = idx.head.getPtr(needle.key) orelse return null;
        var cur = head_ptr.*;
        // Advance list head past indices <= min_idx so repeated queries stay amortized O(1).
        while (cur != none and cur <= min_idx) {
            cur = idx.next[cur - idx.base];
        }
        head_ptr.* = cur;
        var fallback_single: ?usize = null;
        var steps: usize = 0;
        while (cur != none and steps < 16) : (steps += 1) {
            if (cur - min_idx > max_shift) break;
            if (cur < end and std.meta.eql(haystack[cur], needle)) {
                if (needle_next) |nn| {
                    if (cur + 1 < end and std.meta.eql(haystack[cur + 1], nn)) return cur;
                    if (fallback_single == null) fallback_single = cur;
                } else {
                    return cur;
                }
            }
            cur = idx.next[cur - idx.base];
        }
        return fallback_single;
    }
};

fn changedAreas(a: A, damage: *std.ArrayList(Box), old: []const Stamp, new: []const Stamp) !void {
    var i: usize = 0;
    while (i < @min(old.len, new.len) and std.meta.eql(old[i], new[i])) i += 1;
    var j = i;
    var old_end = old.len;
    var new_end = new.len;
    while (old_end > i and new_end > j and std.meta.eql(old[old_end - 1], new[new_end - 1])) {
        old_end -= 1;
        new_end -= 1;
    }
    var old_index: ?StampIndex = null;
    defer if (old_index) |*idx| idx.deinit(a);
    var new_index: ?StampIndex = null;
    defer if (new_index) |*idx| idx.deinit(a);
    // Only skip a subsequence in paint order. Reordered items are emitted
    // as removals/insertions, including when identical stamps occur twice.
    while (i < old_end and j < new_end) {
        if (!std.meta.eql(old[i], new[j])) {
            var synced = false;
            for (1..17) |shift| {
                if (shift < new_end - j and std.meta.eql(old[i], new[j + shift])) {
                    for (new[j..][0..shift]) |st| try addStampDamage(a, damage, st);
                    j += shift;
                    synced = true;
                    break;
                }
                if (shift < old_end - i and std.meta.eql(old[i + shift], new[j])) {
                    for (old[i..][0..shift]) |st| try addStampDamage(a, damage, st);
                    i += shift;
                    synced = true;
                    break;
                }
            }
            if (!synced and (old_end - i > 16 or new_end - j > 16)) {
                if (old_index == null) {
                    old_index = try StampIndex.build(a, old, i, old_end);
                    new_index = try StampIndex.build(a, new, j, new_end);
                }
                const old_next = if (i + 1 < old_end) old[i + 1] else null;
                const new_next = if (j + 1 < new_end) new[j + 1] else null;
                const ins_at = new_index.?.findMatch(new, new_end, old[i], old_next, j, 2048);
                const del_at = old_index.?.findMatch(old, old_end, new[j], new_next, i, 2048);
                const ins_shift = if (ins_at) |pos| pos - j else std.math.maxInt(usize);
                const del_shift = if (del_at) |pos| pos - i else std.math.maxInt(usize);
                if (ins_shift <= del_shift and ins_shift < std.math.maxInt(usize)) {
                    for (new[j..][0..ins_shift]) |st| try addStampDamage(a, damage, st);
                    j += ins_shift;
                    synced = true;
                } else if (del_shift < std.math.maxInt(usize)) {
                    for (old[i..][0..del_shift]) |st| try addStampDamage(a, damage, st);
                    i += del_shift;
                    synced = true;
                }
            }
            if (!synced) {
                try addStampDamage(a, damage, old[i]);
                try addStampDamage(a, damage, new[j]);
            }
        }
        i += 1;
        j += 1;
    }
    for (old[i..old_end]) |st| try addStampDamage(a, damage, st);
    for (new[j..new_end]) |st| try addStampDamage(a, damage, st);
}
fn areaSize(b: Box) i64 {
    return (@as(i64, b.right) - b.left) * (@as(i64, b.bottom) - b.top);
}
const max_damage_rects: usize = 8;
const compact_trigger: usize = 20;

fn compactDamage(damage: *std.ArrayList(Box), limit: usize) void {
    while (damage.items.len > 1) {
        const n = damage.items.len;
        var best_i: usize = 0;
        var best_j: usize = 1;
        var best_waste: i64 = std.math.maxInt(i64);
        for (0..n) |i| {
            const a = damage.items[i];
            for (i + 1..n) |j| {
                const b = damage.items[j];
                const both = combine(a, b);
                const waste = a.mergeWaste(b, both);
                if (waste >= best_waste) continue;
                if (n <= limit) {
                    const gap_x = @max(a.left - b.right, b.left - a.right);
                    const gap_y = @max(a.top - b.bottom, b.top - a.bottom);
                    if (gap_x > 64 or gap_y > 64 or waste > @max(512, @divTrunc(areaSize(both), 5))) continue;
                }
                best_waste = waste;
                best_i = i;
                best_j = j;
                if (waste == 0) break;
            }
            if (best_waste == 0) break;
        }
        if (best_waste == std.math.maxInt(i64)) break;
        damage.items[best_i] = combine(damage.items[best_i], damage.items[best_j]);
        _ = damage.swapRemove(best_j);
    }
}

fn addArea(a: A, damage: *std.ArrayList(Box), box: Box) !void {
    if (box.empty()) return;
    var merged = box;
    // Paint-adjacent glyphs usually coalesce. Bound the search so many
    // widely separated edits still take linear time.
    var j = damage.items.len -| 16;
    while (j < damage.items.len) {
        const other = damage.items[j];
        const both = combine(other, merged);
        // Adjacent text quads share a single scissor and backdrop copy.
        if (other.mergeWaste(merged, both) <= 256) {
            merged = both;
            _ = damage.swapRemove(j);
            j = damage.items.len -| 16;
        } else j += 1;
    }
    try damage.append(a, merged);
    if (damage.items.len >= compact_trigger) {
        compactDamage(damage, max_damage_rects + 4);
    }
}
fn combine(a: Box, b: Box) Box {
    return .{ .left = @min(a.left, b.left), .top = @min(a.top, b.top), .right = @max(a.right, b.right), .bottom = @max(a.bottom, b.bottom) };
}
fn sampleRect(it: *const Item) Rect {
    const q = it.i.rect;
    const frame = it.i.uv;
    if (it.effect == 1 and frame[2] > 0 and q[0] >= frame[0] - 0.001 and q[1] >= frame[1] - 0.001 and
        q[0] + q[2] <= frame[0] + frame[2] + 0.001 and q[1] + q[3] <= frame[1] + frame[3] + 0.001)
        return frame;
    return q;
}

fn backdrop(q: Rect, clip: Box, blur: f32) gpu.Backdrop {
    var b = std.mem.zeroes(gpu.Backdrop);
    var d: u32 = 1;
    // Sigma is in display pixels. At 8 and 16 pixels the Gaussian runs
    // at quarter and eighth resolution, with padding in display pixels.
    while (d < 8 and blur >= 4 * number(d)) d *= 2;
    const ds = number(d);
    const sigma = @sqrt(@max(0, blur * blur - ds * ds / 12)) / ds;
    const radius: i32 = @intFromFloat(@ceil(3 * sigma));
    const area = bounds(q, (number(radius) + 1) * ds).intersect(clip);
    b.width = (@as(u32, @intCast(@max(1, area.right - area.left))) + d - 1) / d;
    b.height = (@as(u32, @intCast(@max(1, area.bottom - area.top))) + d - 1) / d;
    b.down.down = @intCast(d);
    b.down.origin = .{ area.left, area.top };
    b.down.limit = .{ area.right - 1, area.bottom - 1 };
    b.blur_h.limit = .{ @intCast(b.width - 1), @intCast(b.height - 1) };
    b.blur_h.radius = radius;
    b.blur_h.sigma = sigma;
    b.blur_h.dir = .{ 1, 0 };
    b.blur_v = b.blur_h;
    b.blur_v.dir = .{ 0, 1 };
    b.has_blur = @intFromBool(radius > 0);
    return b;
}

test "glyphs in a reused scene keep their own mask, color and clip" {
    const t = std.testing;
    const q: Rect = .{ 4.25, 8.5, 12, 13 };
    const uv: Vec4 = .{ 16, 32, 28, 45 };
    const ink: Vec4 = .{ 0.25, 0.5, 0.75, 1 };
    var s = Scene.init(t.allocator, 80, 80, @splat(0));
    defer s.deinit();
    try s.pushClip(.{ 1, 2, 60, 60 }, 3);
    try s.glyph(q, uv, ink, false);
    try s.popClip();
    const mask = s.items.items[0];
    try t.expect(mask.clip != none);
    try t.expectEqual(16, mask.classes);
    try t.expectEqual(2, mask.i.params[0]);
    try t.expectEqual(1, mask.i.inner[0]);
    try t.expectEqualDeep(uv, mask.i.uv);

    s.reset(80, 80, @splat(0));
    try s.glyph(q, uv, ink, true);
    const color = s.items.items[0];
    try t.expectEqual(none, color.clip);
    try t.expectEqual(64, color.classes);
    try t.expectEqual(3, color.i.params[0]);
    try t.expectEqualDeep(@as(Vec4, @splat(0)), color.i.radii);
    try t.expectEqualDeep(@as(Vec4, @splat(0)), color.i.inner);
    try t.expectEqualDeep(ink, color.i.color);
    try t.expectEqualDeep(q, color.i.rect);
    try t.expectEqualDeep(mask.area, color.area);
}

test "scroll header can share the ring only with a disjoint padded input" {
    if (comptime !@hasDecl(R, "supports_ca_layers")) return error.SkipZigTest;
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const r = try R.open(null, 640, 360, 1);
    defer r.close();
    var s = Scene.init(a, 640, 360, .{ 0, 0, 0, 1 });
    defer s.deinit();
    s.scroll_blit = .{ .first = 0, .end = 1, .rect = Box.full(640, 360), .scroll_y_px = 0, .content_key = 1, .decoration_tick = 0 };
    var glass = theme.regularGlass(theme.palette(.spring_missive, false), 40, 1, .{ 0.3, 0.6, 0.7, 0.56 }, 0.52, @splat(0));
    glass.blur = 8;
    try s.backdropGlassLens(.{ 110, 270, 420, 60 }, 12, glass);
    try s.box(.{ 120, 280, 20, 20 }, 2, .{ 1, 0, 0, 1 });
    try s.backdropGlassLens(.{ 20, 10, 600, 40 }, 0, glass);
    try s.box(.{ 28, 20, 20, 20 }, 2, .{ 0, 1, 0, 1 });
    const items = s.items.items;
    items[0].region_slot = 0;
    items[2].region_slot = 1;
    const sigs = s.computeAtlasSigs();
    const plan = (try s.partitionScrollOverlay(r, arena.allocator(), items, sigs)).?;
    try std.testing.expectEqual(1, plan.dock_chrome.?.items.len);
    try std.testing.expectEqual(2, plan.header.?.items.len);
    items[2].sample_key += 1;
    const moved = (try s.partitionScrollOverlay(r, arena.allocator(), items, sigs)).?;
    try std.testing.expect(plan.header.?.content_key != moved.header.?.content_key);
    s.scroll_blit.?.decoration_tick = null;
    try std.testing.expect(try s.partitionScrollOverlay(r, arena.allocator(), items, sigs) == null);
    s.scroll_blit.?.scroll_transition = true;
    try std.testing.expect(try s.partitionScrollOverlay(r, arena.allocator(), items, sigs) != null);
    s.scroll_blit.?.scroll_transition = false;
    s.scroll_blit.?.decoration_tick = 1;
    items[1].area = .{ .left = 120, .right = 140, .top = 60, .bottom = 70 };
    try std.testing.expect(items[1].area.intersect(items[2].area).empty());
    try std.testing.expect(try s.partitionScrollOverlay(r, arena.allocator(), items, sigs) == null);

    // A change above the docked workspace must not redraw its file rows.
    items[1].area = .{ .left = 120, .right = 140, .top = 280, .bottom = 300 };
    try s.box(.{ 520, 90, 80, 20 }, 2, .{ 1, 0, 0, 1 });
    try s.box(.{ 505, 150, 4, 70 }, 1, .{ 0, 1, 0, 1 });
    s.scroll_blit.?.workspace = .{ .first = 4, .end = 5 };
    const layers = (try s.partitionScrollOverlay(r, arena.allocator(), s.items.items, sigs)).?;
    try std.testing.expectEqual(2, layers.header.?.items.len);
    try std.testing.expectEqual(1, layers.chrome[3].items.len);
    try std.testing.expectEqual(1, layers.chrome[4].items.len);
    s.items.items[2].sample_key += 1;
    s.items.items[5].i.rect[1] += 10;
    const scrolled = (try s.partitionScrollOverlay(r, arena.allocator(), s.items.items, sigs)).?;
    try std.testing.expectEqual(layers.chrome[3].geom_key, scrolled.chrome[3].geom_key);
    try std.testing.expect(layers.header.?.content_key != scrolled.header.?.content_key);
    s.scroll_blit.?.workspace.?.end = 7;
    try std.testing.expect(try s.partitionScrollOverlay(r, arena.allocator(), s.items.items, sigs) == null);
}

test "the shared header takes one unclipped thumb into account at the top of a conversation" {
    if (comptime !@hasDecl(R, "supports_ca_layers")) return error.SkipZigTest;
    const t = std.testing;
    const a = t.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const r = try R.open(null, 640, 360, 1);
    defer r.close();
    var s = Scene.init(a, 640, 360, .{ 0, 0, 0, 1 });
    defer s.deinit();
    s.scroll_blit = .{ .first = 0, .end = 1, .rect = Box.full(640, 360), .scroll_y_px = 0, .content_key = 1, .decoration_tick = 0 };
    var glass = theme.regularGlass(theme.palette(.spring_missive, false), 40, 1, .{ 0.3, 0.6, 0.7, 0.56 }, 0.52, @splat(0));
    glass.blur = 8;
    try s.box(.{ 610.25, 54.5, 4, 56 }, 2, .{ 0, 0, 0, 0.4 });
    try s.backdropGlassLens(.{ 110, 270, 420, 60 }, 12, glass);
    try s.backdropGlassLens(.{ 20, 10, 600, 40 }, 0, glass);
    const items = s.items.items;
    items[1].region_slot = 0;
    items[2].region_slot = 1;
    const sigs = s.computeAtlasSigs();
    const scratch = arena.allocator();
    if (comptime @hasDecl(R, "supports_header_underlay")) {
        const direct_plan = (try s.partitionScrollOverlay(r, scratch, items, sigs)).?;
        try t.expectEqual(&items[0].i, direct_plan.header_ink.?);
    } else {
        try t.expect(try s.partitionScrollOverlay(r, scratch, items, sigs) == null);
    }
    r.scroll_writer = .{ .scratch = scratch, .atlas = .{ .handle = 0, .w = 0, .h = 0, .coverage = &.{} }, .preserve_commands = false };
    defer r.endScrollWrites();
    const plan = (try s.partitionScrollOverlay(r, scratch, items, sigs)).?;
    try t.expectEqual(&items[0].i, plan.header_ink.?);
    try t.expectEqual(1, plan.chrome_count);
    items[0].i.color[3] = 0.3;
    const faded = (try s.partitionScrollOverlay(r, scratch, items, sigs)).?;
    try t.expect(faded.header.?.content_key != plan.header.?.content_key);
    items[0].classes = 8;
    try t.expect(try s.partitionScrollOverlay(r, scratch, items, sigs) == null);
}

test "opaque chat keeps the composer, header and files separate without a blur pass" {
    if (comptime !@hasDecl(R, "supports_ca_layers")) return error.SkipZigTest;
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const r = try R.open(null, 640, 360, 1);
    defer r.close();
    var s = Scene.init(t.allocator, 640, 360, .{ 0, 0, 0, 1 });
    defer s.deinit();
    try s.box(.{ 44, 80, 360, 21 }, 2, @splat(1));
    try s.box(.{ 420, 60, 4, 60 }, 2, @splat(1));
    try s.box(.{ 40, 270, 360, 75 }, 15, @splat(1));
    try s.box(.{ 16, 12, 412, 44 }, 0, @splat(1));
    try s.box(.{ 440, 12, 186, 330 }, 12, @splat(1));
    s.scroll_blit = .{
        .first = 0,
        .end = 1,
        .rect = Box.full(430, 360),
        .scroll_y_px = 10,
        .content_key = 7,
        .foreground = .{ .dock = 2, .header = 3 },
        .workspace = .{ .first = 4, .end = 5 },
    };
    const sigs = s.computeAtlasSigs();
    const after = s.items.items[1..];
    const plan = (try s.partitionScrollOverlay(r, arena.allocator(), after, sigs)).?;
    try t.expect(plan.dock_lens == null);
    try t.expectEqual(1, plan.dock_chrome.?.items.len);
    try t.expectEqual(1, plan.header.?.items.len);
    try t.expectEqual(1, plan.chrome[0].items.len);
    try t.expectEqual(1, plan.chrome[3].items.len);
    s.scroll_blit.?.foreground.?.header = 6;
    try t.expect(try s.partitionScrollOverlay(r, arena.allocator(), after, sigs) == null);
}

test "an animated counter preserves the header until a later control overlaps it" {
    if (comptime !@hasDecl(R, "supports_ca_layers")) return error.SkipZigTest;
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = try R.open(null, 640, 360, 1);
    defer r.close();
    var s = Scene.init(t.allocator, 640, 360, .{ 0, 0, 0, 1 });
    defer s.deinit();
    try s.box(.{ 44, 80, 360, 21 }, 2, @splat(1));
    try s.box(.{ 40, 270, 360, 75 }, 15, @splat(1));
    try s.box(.{ 16, 12, 412, 44 }, 0, @splat(1));
    try s.box(.{ 340, 20, 72, 24 }, 8, @splat(1));
    try s.box(.{ 32, 20, 92, 24 }, 2, @splat(1));
    try s.box(.{ 440, 12, 186, 330 }, 12, @splat(1));
    s.scroll_blit = .{
        .first = 0,
        .end = 1,
        .rect = Box.full(430, 360),
        .scroll_y_px = 10,
        .content_key = 7,
        .live = true,
        .foreground = .{ .dock = 1, .header = 2 },
        .header_stats = .{ .first = 3, .end = 4 },
        .workspace = .{ .first = 5, .end = 6 },
    };
    const sigs = s.computeAtlasSigs();
    const after = s.items.items[1..];
    const before = (try s.partitionScrollOverlay(r, a, after, sigs)).?;
    try t.expectEqual(2, before.header.?.items.len);
    try t.expectEqual(1, before.chrome[8].items.len);
    s.items.items[3].i.color[1] = 0.5;
    const tick = (try s.partitionScrollOverlay(r, a, after, sigs)).?;
    try t.expectEqual(before.header.?.content_key, tick.header.?.content_key);
    try t.expectEqual(before.chrome[3].geom_key, tick.chrome[3].geom_key);
    try t.expect(before.chrome[8].geom_key != tick.chrome[8].geom_key);
    s.items.items[4].area = s.items.items[3].area;
    const overlap = (try s.partitionScrollOverlay(r, a, after, sigs)).?;
    try t.expectEqual(3, overlap.header.?.items.len);
    try t.expectEqual(0, overlap.chrome[8].items.len);
}

test "wide file tabs and a narrow full-height tree fit the pane budget together" {
    const t = std.testing;
    const full = Box.full(5080, 2650);
    var s = Scene.init(t.allocator, 5080, 2650, @splat(0));
    defer s.deinit();
    try s.box(.{ 3300, 32, 1740, 82 }, 0, @splat(1));
    try s.box(.{ 3320, 122, 1700, 52 }, 8, @splat(1));
    for (0..140) |idx| {
        try s.box(.{ 3320, 185 + number(@as(u32, @intCast(idx))) * 17, 312, 16 }, 0, @splat(1));
    }
    const dense = s.paneSlices(s.items.items, full, false);
    try t.expect(dense.top.pixels() > 4_000_000);
    const parts = s.paneSlices(s.items.items, full, true);
    try t.expectEqual(2, parts.cut);
    try t.expect(parts.top.bottom <= parts.lower.top);
    try t.expect(parts.top.pixels() + parts.lower.pixels() < 1_100_000);
}

test "sparse workspace ignores the empty gap and rejoins when a row crosses it" {
    if (comptime !@hasDecl(R, "supports_ca_layers")) return error.SkipZigTest;
    const t = std.testing;
    try t.expectEqual(R.max_chrome_layers, Scene.ScrollLayerPlan.z_order.len);
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const r = try R.open(null, 1600, 1050, 1);
    defer r.close();
    var s = Scene.init(t.allocator, 1600, 1050, .{ 0, 0, 0, 1 });
    defer s.deinit();
    try s.box(.{ 30, 65, 800, 16 }, 2, @splat(1));
    try s.box(.{ 30, 900, 800, 100 }, 15, @splat(1));
    try s.box(.{ 18, 10, 824, 40 }, 0, @splat(1));
    try s.box(.{ 900, 10, 680, 50 }, 0, @splat(1));
    try s.box(.{ 1120, 510, 240, 20 }, 2, @splat(1));
    try s.box(.{ 1578, 72, 4, 90 }, 2, @splat(1));
    s.scroll_blit = .{
        .first = 0,
        .end = 1,
        .rect = Box.full(850, 1050),
        .scroll_y_px = 10,
        .content_key = 7,
        .foreground = .{ .dock = 1, .header = 2 },
        .workspace = .{ .first = 3, .end = 5 },
    };
    const sigs = s.computeAtlasSigs();
    const split = (try s.partitionScrollOverlay(r, arena.allocator(), s.items.items[1..], sigs)).?;
    try t.expectEqual(8, split.chrome_count);
    for ([_]usize{ 3, 4, 7 }) |ci| try t.expectEqual(1, split.chrome[ci].items.len);
    try t.expect(split.chrome[3].box.pixels() + split.chrome[7].box.pixels() < 45_000);
    try s.box(.{ 920, 45, 180, 520 }, 1, @splat(1));
    s.scroll_blit.?.workspace.?.end = s.items.items.len;
    const joined = (try s.partitionScrollOverlay(r, arena.allocator(), s.items.items[1..], sigs)).?;
    try t.expectEqual(4, joined.chrome[3].items.len);
    try t.expectEqual(0, joined.chrome[7].items.len);
}

test "an empty fractional gutter can exceed the panel but visible corner ink cannot" {
    const t = std.testing;
    var s = Scene.init(t.allocator, 320, 200, @splat(0));
    defer s.deinit();
    try s.pushClip(.{ 10.25, 10, 299.5, 180 }, 22);
    const view = s.clipBounds(s.active_clip);
    // The union touches the upper left arc. Neither item itself does.
    try s.box(.{ 47, 8, 100, 28 }, 1, @splat(1));
    try s.box(.{ 14, 80, 120, 28 }, 1, @splat(1));
    var coverage = ScrollCoverage{};
    coverage.boxes[0] = view;
    try t.expect(s.layeredClipSafe(s.active_clip, view, &coverage, s.items.items));
    try s.box(.{ 10, 10, 13, 13 }, 1, @splat(1));
    try t.expect(!s.layeredClipSafe(s.active_clip, view, &coverage, s.items.items));
    try s.popClip();
}

test "disjoint animated damage retains each glass sample and matches a whole GPU render" {
    const a = std.testing.allocator;
    const r = try R.open(null, 320, 96, 1);
    defer r.close();
    var s = Scene.init(a, 320, 96, .{ 0, 0, 0, 1 });
    defer s.deinit();
    var cache = Cache{ .allocator = a };
    defer cache.deinit();
    try s.box(.{ 4, 30, 12, 12 }, 6, .{ 1, 0, 0, 1 });
    try s.box(.{ 115, 20, 9, 55 }, 0, .{ 1, 1, 0, 1 });
    try s.backdropBlur(.{ 100, 10, 70, 70 }, 5, 3);
    try s.box(.{ 245, 20, 10, 55 }, 0, .{ 0, 1, 1, 1 });
    try s.backdropGlass(.{ 230, 10, 70, 70 }, 8, theme.palette(.graphite, false), 1);
    try std.testing.expectEqual(Mode.miss, try s.render(r, &cache, false));
    try std.testing.expect(r.stats.blur_passes > 0 and r.stats.blur_passes <= 4);
    s.items.items[0].i.color = .{ 0, 1, 0, 1 };
    try std.testing.expectEqual(Mode.hit, try s.render(r, &cache, false));
    try std.testing.expectEqual(0, r.stats.blur_passes);
    var pixels: [320 * 96 * 4]u8 = undefined;
    var reference: @TypeOf(pixels) = undefined;
    const whole = try R.open(null, 320, 96, 1);
    defer whole.close();
    try whole.begin();
    try s.renderWhole(whole, false);
    try whole.readback(&reference, 320 * 4);
    try r.readback(&pixels, 320 * 4);
    try std.testing.expectEqualSlices(u8, &reference, &pixels);
    s.items.items[1].i.color = .{ 0, 0, 1, 1 };
    try std.testing.expectEqual(Mode.miss, try s.render(r, &cache, false));
    try std.testing.expect(r.stats.blur_passes > 0 and r.stats.blur_passes <= 2);
    try r.readback(&pixels, 320 * 4);
    try r.begin();
    try s.renderWhole(r, false);
    try r.readback(&reference, 320 * 4);
    try std.testing.expectEqualSlices(u8, &reference, &pixels);
}

test "rectangular clip chains use scissors and uniform opaque backgrounds need no Gaussian passes" {
    const a = std.testing.allocator;
    const r = try R.open(null, 160, 96, 1);
    defer r.close();
    var s = Scene.init(a, 160, 96, .{ 0, 0, 0, 1 });
    defer s.deinit();
    var cache = Cache{ .allocator = a };
    defer cache.deinit();
    try s.pushClip(.{ 20, 10, 110, 70 }, 0);
    try s.pushClip(.{ 40, 20, 90, 40 }, 0);
    try s.backdropBlur(.{ 35, 15, 100, 60 }, 4, 8);
    try s.box(.{ 0, 0, 160, 96 }, 0, @splat(1));
    _ = try s.render(r, &cache, false);
    try std.testing.expectEqual(0, r.stats.blur_passes);
    try std.testing.expectEqual(0, r.resources.canvases.count());
    var pixels: [160 * 96 * 4]u8 = undefined;
    try r.readback(&pixels, 160 * 4);
    try std.testing.expectEqual(0, pixels[(30 * 160 + 39) * 4]);
    try std.testing.expectEqual(255, pixels[(30 * 160 + 40) * 4]);
    try std.testing.expectEqual(0, pixels[(60 * 160 + 40) * 4]);
}

fn expectWholePixels(s: *Scene, r: *R, reference: *R) !void {
    return compareWholePixels(s, r, reference, null);
}

fn compareWholePixels(s: *Scene, r: *R, reference: *R, comptime lens: ?[4]usize) !void {
    const stride = @as(usize, s.width) * 4;
    const pixels = try std.testing.allocator.alloc(u8, stride * s.height);
    defer std.testing.allocator.free(pixels);
    const expected = try std.testing.allocator.alloc(u8, pixels.len);
    defer std.testing.allocator.free(expected);
    try r.readback(pixels, stride);
    try reference.begin();
    try s.renderWhole(reference, false);
    try reference.readback(expected, stride);
    if (lens != null and @import("builtin").os.tag == .macos)
        return expectGlassPixels(expected, pixels, stride, lens.?);
    try std.testing.expectEqualSlices(u8, expected, pixels);
}

/// Different renderers can round a filtered glass sample one level apart
/// between cached and whole draws. Require exact alpha and exact pixels
/// outside the lens, and limit rounding to 0.1% of all frame channels.
pub fn expectGlassPixels(expected: []const u8, pixels: []const u8, stride: usize, lens: [4]usize) !void {
    try std.testing.expectEqual(expected.len, pixels.len);
    var rounded: usize = 0;
    for (expected, pixels, 0..) |want, got, i| {
        if (want == got) continue;
        const x = (i % stride) / 4;
        const y = i / stride;
        const inside = x >= lens[0] and x < lens[0] + lens[2] and y >= lens[1] and y < lens[1] + lens[3];
        if (!inside or i % 4 == 3 or @abs(@as(i16, want) - got) > 1) {
            std.debug.print("Unexpected pixel at ({d}, {d}), channel {d}\n", .{ x, y, i % 4 });
            return std.testing.expectEqual(want, got);
        }
        rounded += 1;
    }
    try std.testing.expect(rounded <= pixels.len / 1000);
}

test "foreground restores translucent pixels in place across disjoint changes and empty lists" {
    const a = std.testing.allocator;
    const r = try R.open(null, 481, 225, 1);
    defer r.close();
    const ref = try R.open(null, 481, 225, 1);
    defer ref.close();
    var c = Cache{ .allocator = a };
    defer c.deinit();
    for (0..6) |frame| {
        var s = Scene.init(a, 481, 225, .{ 0.1, 0.3, 0.6, 0.25 });
        defer s.deinit();
        try s.gradient(.{ 0, 0, 481, 225 }, 0, false, .{ 0, 0, 425, 210 }, &.{
            .{ .at = 0, .color = .{ 0.9, 0.6, 0.3, 0.7 } },
            .{ .at = 1, .color = .{ 0.3, 0.4, 0.7, 0.1 } },
        });
        s.scroll_base = s.items.items.len;
        if (frame != 3) {
            const step = number(frame) * 2.5;
            try s.box(.{ -3, step, 154, 146 }, 8, .{ 1, 0.1, 0.3, 0.38 });
            try s.box(.{ 336 - step, 85, 150, 146 }, 13, .{ 0.1, 0.7, 1, 0.6 });
        } else {
            // Keep the split point while the last visible foreground disappears.
            try s.box(.{ 600, 20, 8, 8 }, 0, @splat(1));
        }
        _ = try s.render(r, &c, false);
        if (frame == 1 or frame == 2) {
            try std.testing.expectEqual(2, r.damage.items.len);
            try std.testing.expectEqual(0, r.copy_regions.items.len);
        }
        try expectWholePixels(&s, r, ref);
    }
}

test "independent animated columns retain their base and split crossing shadows exactly" {
    const a = std.testing.allocator;
    const r = try R.open(null, 320, 200, 1);
    defer r.close();
    const reference = try R.open(null, 320, 200, 1);
    defer reference.close();
    var cache = Cache{ .allocator = a };
    defer cache.deinit();
    var base: ?u64 = null;
    for (0..10) |j| {
        var s = Scene.init(a, 320, 200, .{ 0.1, 0.2, 0.5, 1 });
        defer s.deinit();
        try s.box(.{ 10, 10, 85, 180 }, 13, .{ 0.4, 0.2, 0.5, 1 });
        s.moving_column = .{ .first = s.items.items.len, .right = 94 };
        try s.pushClip(.{ 10, 10, 84, 180 }, 0);
        try s.box(.{ 12, 20 + number(j) * 11.25, 82, 36 }, 11, .{ 1, 0.3, 0.1, 0.75 });
        try s.popClip();
        const stage: Rect = .{ 99, 10, 212, 180 };
        try s.shadow(stage, 11, .{ 0.2, 0.1, 0.4, 0.6 }, 7, stage, false);
        try s.box(stage, 11, .{ 0.6, 0.8, 0.9, 0.7 });
        if (j == 9) try s.backdropBlur(.{ 85, 15, 135, 130 }, 8, 3);
        s.scroll_base = s.items.items.len;
        try s.box(.{ 110, 80 - number(j) * 2.5, 180, 40 }, 8, .{ 0.2, 0.5, 0.4, 0.6 });
        _ = try s.render(r, &cache, false);
        if (j == 0) base = cache.captured_content;
        if (j < 9) {
            try std.testing.expectEqual(base, cache.captured_content);
            try std.testing.expectEqual(3, cache.captured_prefix.items.len);
        } else try std.testing.expectEqual(s.scroll_base.?, cache.captured_prefix.items.len);
        try expectWholePixels(&s, r, reference);
    }
}

test "translated rounded content skips intermediate masks only inside opaque ancestors" {
    const a = std.testing.allocator;
    const r = try R.open(null, 240, 180, 1);
    defer r.close();
    const reference = try R.open(null, 240, 180, 1);
    defer reference.close();
    var cache = Cache{ .allocator = a };
    defer cache.deinit();
    for ([_]f32{ 36.5, 21.125, 4.25, 38.125 }, 0..) |y, j| {
        var s = Scene.init(a, 240, 180, .{ 0.2, 0.3, 0.4, 1 });
        defer s.deinit();
        try s.pushClip(.{ 8, 2, 185, 165 }, 0);
        try s.pushClip(.{ 4, 4, 225, 170 }, 26);
        try s.pushClip(.{ 5, y, 204, 44 }, 9);
        try s.box(.{ 4, y - 3, 216, 50 }, 0, .{ 0.9, 0.1, 0.1, 0.65 });
        s.applyPoseAndOpacity(0, 2, 0, 0.375, 1, 1, 0, 0, 0.75);
        _ = try s.render(r, &cache, false);
        try std.testing.expectEqual(j == 0 or j == 3, s.clips.items[2].mask == 0);
        if (j == 0) try std.testing.expectEqual(0, r.resources.canvases.count());
        try expectWholePixels(&s, r, reference);
    }
}

test "small items along a nested panel edge skip full-panel masks outside parent corners" {
    const a = std.testing.allocator;
    const r = try R.open(null, 240, 180, 1);
    defer r.close();
    const reference = try R.open(null, 240, 180, 1);
    defer reference.close();
    var cache = Cache{ .allocator = a };
    defer cache.deinit();
    for ([_]f32{ 90, 11, 120 }) |x| {
        var s = Scene.init(a, 240, 180, .{ 0.2, 0.3, 0.4, 1 });
        defer s.deinit();
        try s.pushClip(.{ 8, 3, 220, 170 }, 42);
        try s.pushClip(.{ 10, 12, 216, 151 }, 14);
        try s.box(.{ x, 9, 44, 21 }, 0, .{ 0.7, 0.1, 0.2, 0.8 });
        _ = try s.render(r, &cache, false);
        try std.testing.expectEqual(x == 11, s.clips.items[1].mask != 0);
        try expectWholePixels(&s, r, reference);
    }
}

test "rounded rows scroll through straight pane edges without rebuilding masks" {
    const t = std.testing;
    const a = t.allocator;
    const r = try R.open(null, 320, 240, 1);
    defer r.close();
    const reference = try R.open(null, 320, 240, 1);
    defer reference.close();
    var cache = Cache{ .allocator = a };
    defer cache.deinit();
    for ([_]f32{ -20.25, -3.5, 4, 175.25, 205.5, 215, -6 }, 0..) |y, i| {
        // Compare coverage directly. A colored background would round the
        // intermediate R8 mask before blending, unlike the analytic clip.
        var s = Scene.init(a, 320, 240, @splat(0));
        defer s.deinit();
        const top: f32 = if (i == 6) 4.25 else 4;
        const x: f32 = if (i == 5) 6 else 60;
        try s.pushClip(.{ 4, top, 312, 232 }, 26);
        try s.pushClip(.{ 2, 2, 316, 236 }, 0);
        try s.pushClip(.{ x, y, 200, 82 }, 16);
        try s.box(.{ x - 2, y - 2, 204, 86 }, 0, @splat(1));
        if (i == 1 or i == 3 or i == 5) {
            s.applyPoseAndOpacity(0, s.clips.items.len, 0, 0, 1.02, 1.02, x + 100, y + 41, 1);
        }
        _ = try s.render(r, &cache, false);
        // The last two frames touch a curved corner and a subpixel edge.
        try t.expectEqual(i >= 5, s.clips.items[2].mask != 0);
        if (i < 5) try t.expectEqual(0, r.resources.canvases.count());
        try expectWholePixels(&s, r, reference);
    }
}

test "only glyphs fully covered by a later opaque fill are culled" {
    const t = std.testing;
    const r = try R.open(null, 320, 200, 1);
    defer r.close();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var s = Scene.init(t.allocator, 320, 200, @splat(0));
    defer s.deinit();
    const uv: Vec4 = .{ 0, 0, 1, 1 };
    const edge: Rect = .{ 15, 48, 14, 20 };
    const cover: Rect = .{ 20, 16, 270, 168 };
    const front: Rect = .{ 52, 48, 14, 20 };
    try s.glyph(.{ 32, 48, 14, 20 }, uv, @splat(1), false);
    try s.glyph(edge, uv, @splat(1), false);
    try s.box(cover, 0, @splat(1));
    try s.glyph(front, uv, @splat(1), true);
    const list = try s.compile(r, arena.allocator(), s.items.items, true, null);
    try t.expectEqual(3, list.instance_count);
    const out: [*]align(1) const gpu.Instance = @ptrCast(list.instances.?);
    try t.expectEqual(edge, out[0].rect);
    try t.expectEqual(cover, out[1].rect);
    try t.expectEqual(front, out[2].rect);
}

test "translated hairlines move their fill and gradient together while strokes keep local coverage" {
    const a = std.testing.allocator;
    const r = try R.open(null, 128, 64, 1);
    defer r.close();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var s = Scene.init(a, 128, 64, @splat(0));
    defer s.deinit();
    try s.box(.{ 4, 6, 1, 35 }, 0, @splat(1));
    try s.gradient(.{ 8, 12, 90, 0.75 }, 0.375, false, .{ 8, 12, 98, 12 }, &.{
        .{ .at = 0, .color = .{ 1, 0, 0, 1 } },
        .{ .at = 1, .color = .{ 0, 0, 1, 1 } },
    });
    try s.border(.{ 8, 24, 90, 1 }, 0, @splat(0), @splat(1), @splat(0.5), true);
    // Terminal launchpad bands enter vertically inside a horizontal stage slide.
    s.applyPoseAndOpacity(0, 0, 0, 3.5, 1, 1, 0, 0, 1);
    s.applyPoseAndOpacity(0, 0, 0.25, 0, 1, 1, 0, 0, 0.75);
    try s.box(.{ -0.7, -0.7, 90, 1.4 }, 0.7, @splat(1));
    s.transformLast(.{ 1, 0, 8 }, .{ 0, 1, 42 });
    const list = try s.compile(r, arena.allocator(), s.items.items, true, null);
    try std.testing.expectEqual(4, list.instance_count);
    const inst: [*]align(1) const gpu.Instance = @ptrCast(list.instances.?);
    try std.testing.expectEqual(Rect{ 4.25, 9.5, 1, 35 }, inst[0].rect);
    try std.testing.expectEqual(Rect{ 8.25, 15.5, 90, 0.75 }, inst[1].rect);
    try std.testing.expectEqual(Vec4{ 8.25, 15.5, 98.25, 15.5 }, inst[1].grad);
    for (inst[0..2]) |i| {
        try std.testing.expectEqual(0, i.transform0[3]);
        try std.testing.expectEqual(0.75, i.params[3]);
    }
    try std.testing.expect(inst[2].transform0[3] != 0);
    try std.testing.expect(inst[3].transform0[3] != 0);
    try std.testing.expect(s.items.items[1].i.transform0[3] != 0);
}

test "page reveal folds scale for raster targets and preserves native layer geometry" {
    const t = std.testing;
    const r = try R.open(null, 256, 128, 1);
    defer r.close();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var s = Scene.init(t.allocator, 256, 128, @splat(0));
    defer s.deinit();
    const q = Rect{ 8, 12, 120, 40 };
    try s.shadow(q, 8, @splat(0.5), 4, q, false);
    try s.linearOklab(q, 8, .{ 8, 12, 128, 52 }, &.{
        .{ .at = 0, .color = .{ 1, 0, 0, 1 } },
        .{ .at = 1, .color = .{ 0, 0, 1, 1 } },
    });
    try s.glyph(.{ 16, 16, 12, 16 }, .{ 4, 8, 12, 16 }, @splat(1), false);
    const glyph = s.items.items[2].i;
    s.applyPoseAndOpacity(0, 0, 2, 3, 0.875, 0.875, 16, 24, 0.75);
    const list = try s.compile(r, arena.allocator(), s.items.items, true, null);
    try t.expectEqual(3, list.instance_count);
    const inst: [*]align(1) const gpu.Instance = @ptrCast(list.instances.?);
    for (inst[0..3]) |item| {
        try t.expectEqual(0, item.transform0[3]);
        try t.expectEqual(0.75, item.params[3]);
    }
    try t.expectEqual(Rect{ 11, 16.5, 105, 35 }, inst[0].rect);
    try t.expectEqual(inst[0].rect, inst[0].uv);
    try t.expectEqual(3.5, inst[0].params[2]);
    try t.expectEqual(7, inst[1].radii[0]);
    try t.expectEqual(Vec4{ 11, 16.5, 116, 51.5 }, inst[1].grad);
    try t.expectEqual(Rect{ 18, 20, 10.5, 14 }, inst[2].rect);
    try t.expectEqual(glyph.uv, inst[2].uv);
    try t.expectEqual(glyph.radii, inst[2].radii);
    try t.expectEqual(glyph.inner, inst[2].inner);
    try t.expectEqual(0.875, s.items.items[2].i.transform0[0]);

    const native = try s.compileInternal(r, arena.allocator(), s.items.items, true, null, .{ .native_layers = true });
    try t.expectEqual(3, native.instance_count);
    const layers: [*]align(1) const gpu.Instance = @ptrCast(native.instances.?);
    for (layers[0..3], s.items.items) |layer, source| {
        try t.expectEqual(source.i.rect, layer.rect);
        try t.expectEqual(source.i.radii, layer.radii);
        try t.expectEqual(Vec4{ 0.875, 0, 4, 1 }, layer.transform0);
        try t.expectEqual(Vec4{ 0, 0.875, 6, 3 }, layer.transform1);
        try t.expectEqual(0.75, layer.params[3]);
    }
    try t.expectEqual(q, layers[0].uv);
    try t.expectEqual(4, layers[0].params[2]);
    try t.expectEqual(Vec4{ 8, 12, 128, 52 }, layers[1].grad);
}

test "fractional translation preserves rounded clips, shadows, dashed outlines and opacity" {
    const a = std.testing.allocator;
    const r = try R.open(null, 320, 240, 1);
    defer r.close();
    const reference = try R.open(null, 320, 240, 1);
    defer reference.close();
    var cache = Cache{ .allocator = a };
    defer cache.deinit();
    for ([_]f32{ 0.125, 4.5, -9.75, 1.25, 0 }, 0..) |shift, j| {
        var s = Scene.init(a, 320, 240, .{ 0.22, 0.4, 0.48, 1 });
        defer s.deinit();
        try s.box(.{ 8, 5, 185, 160 }, 12, .{ 0.7, 0.3, 0.1, 0.9 });
        s.scroll_base = s.items.items.len;
        try s.pushClip(.{ 10, 10, 290, 215 }, 14);
        const q: Rect = .{ 22.5, 34.25, 271, 154.75 };
        const radius: f32 = if (j % 2 == 0) 15 else -15;
        try s.shadow(.{ 24, 41.75, 271, 154.75 }, radius, .{ 0, 0.2, 0.1, 0.5 }, 8, q, j == 1);
        try s.box(q, radius, .{ 0.8, 0.3, 0.4, 0.6 });
        try s.border(q, radius, @splat(0), .{ 1, 0.9, 0.8, 0.7 }, .{ 1, 2, 3, 4 }, j == 2);
        s.applyPoseAndOpacity(s.scroll_base.?, 0, shift / 2, shift, 1, 1, 0, 0, 0.25 + number(j) * 0.18);
        _ = try s.render(r, &cache, false);
        try expectWholePixels(&s, r, reference);
    }
}

test "hollow foreground skips only transparent centers with asymmetric outlines and offset shadows" {
    const a = std.testing.allocator;
    const r = try R.open(null, 530, 300, 1);
    defer r.close();
    const ref = try R.open(null, 530, 300, 1);
    defer ref.close();
    var c = Cache{ .allocator = a };
    defer c.deinit();
    for (0..9) |frame| {
        var s = Scene.init(a, 530, 300, .{ 0.2, 0.3, 0.5, 1 });
        defer s.deinit();
        try s.box(.{ 30, 22, 265, 238 }, 10, .{ 0.9, 0.4, 0.1, 0.62 });
        s.scroll_base = s.items.items.len;
        const y = 50.5 - number(frame) * 8.25;
        const q: Rect = .{ 18.25, y, 474.5, 185 };
        try s.shadow(.{ 26.5, y + 9.5, 474.5, 185 }, 16, .{ 0.1, 0.2, 0.7, 0.8 }, 12, q, frame == 3);
        try s.border(q, 16, .{ 1, 0.1, 0.4, if (frame == 4) 0.5 else 0 }, .{ 0.1, 0.9, 0.3, 0.9 }, .{ 2, 8, 1.5, 4 }, frame == 5);
        if (frame == 6) s.transformLast(.{ 0.9, 0.1, 1 }, .{ 0, 1, 0 });
        if (frame >= 7) try s.backdropGlass(.{ 30, 155, 420, 100 }, 12, theme.palette(.spring_missive, false), 1);
        _ = try s.render(r, &c, false);
        if (frame == 1) try std.testing.expectEqual(8, r.stats.instances);
        try expectWholePixels(&s, r, ref);
    }
}

test "rounded scroll masks reuse exact pixel phases and respect viewport and ancestor edges" {
    const a = std.testing.allocator;
    const r = try R.open(null, 320, 240, 1);
    defer r.close();
    const reference = try R.open(null, 320, 240, 1);
    defer reference.close();
    var cache = Cache{ .allocator = a };
    defer cache.deinit();
    var phases: [2]u64 = undefined;
    for ([_]f32{ 62.25, 55.75, 48.25, 41.75, 34.25, 27.75, 20.25, 13.75, 6.25, 4.25, 3.25, 2.25 }, 0..) |y, j| {
        var s = Scene.init(a, 320, 240, .{ 0.2, 0.35, 0.44, 1 });
        defer s.deinit();
        try s.box(.{ 0, 0, 320, 240 }, 0, .{ 0.6, 0.8, 0.9, 0.8 });
        s.scroll_base = s.items.items.len;
        try s.pushClip(.{ 4, 4, 312, 232 }, 22);
        try s.pushClip(.{ 0, if (j < 8) 38 else 0, 320, 200 }, 0);
        const x: f32 = if (j < 8) 60.5 else 5.5;
        try s.pushClip(.{ x, y, 124, 54 }, if (j == 10) 5 else 13);
        try s.box(.{ x - 2, y - 2, 128, 58 }, 0, .{ 0.9, 0.12, 0.23, 1 });
        try s.popClip();
        try s.pushClip(.{ 192, y + 36, 112, 76 }, 10);
        try s.box(.{ 222, y + 60, 50, 20 }, 0, .{ 0.18, 0.71, 0.4, 1 });
        try s.popClip();
        try s.popClip();
        try s.popClip();
        _ = try s.render(r, &cache, false);
        const mask = s.clips.items[2].mask;
        // Strictly inside the ancestor's opaque core (j < 8), the clip evaluates
        // analytically in the fragment shader with zero offscreen mask passes;
        // near the ancestor's rounded corner (j >= 8), it allocates an R8 mask.
        if (j < 8) {
            try std.testing.expectEqual(@as(u64, 0), mask);
        } else {
            try std.testing.expect(mask != 0);
        }
        try std.testing.expectEqual(0, s.clips.items[3].mask);
        if (j >= 8 and j < 10) {
            phases[j - 8] = mask;
        }
        try expectWholePixels(&s, r, reference);
    }
    try std.testing.expect(phases[0] != 0 and phases[1] != 0);
}

test "opening and dismissing a menu keeps the retained canvas and live list outside its footprint" {
    if (comptime gpu.tracks_drawables) return;
    const t = std.testing;
    const a = t.allocator;
    const screen = Box.full(720, 480);
    const r = try R.open(null, 720, 480, 1);
    defer r.close();
    const reference = try R.open(null, 720, 480, 1);
    defer reference.close();
    const glass = theme.regularGlass(theme.palette(.spring_missive, false), 120, 1, .{ 0.7, 0.8, 0.9, 0.3 }, 0.44, @splat(0));
    for ([_]bool{ false, true }) |scrolling| {
        var cache = Cache{ .allocator = a };
        defer cache.deinit();
        for (0..7) |frame| {
            var s = Scene.init(a, 720, 480, .{ 0.91, 0.95, 0.95, 1 });
            defer s.deinit();
            try s.box(.{ 8, 10, 56, 440 }, 6, .{ 0.2, 0.3, 0.4, 0.7 });
            if (scrolling) s.scroll_base = s.items.items.len;
            for (0..12) |row| {
                const w: f32 = if (row == 5 and frame >= 3) 280 else 440;
                try s.box(.{ 128, 32 + number(row) * 36, w, 12 }, 0, .{ 0.1, 0.4, 0.8, 1 });
            }
            if (scrolling) s.scroll_blit = .{
                .first = s.scroll_base.?,
                .end = s.items.items.len,
                .rect = .{ .left = 100, .top = 20, .right = 600, .bottom = 460 },
                .content_key = 42,
                .scroll_y_px = 0,
                .live = true,
                .recompose_window = true,
            };
            if (frame >= 2 and frame <= 5) {
                var overlay = Scene.init(a, 720, 480, s.clear);
                defer overlay.deinit();
                try overlay.menuGlass(.{ 330, 162, 160, 120 }, 14, glass, 6);
                try overlay.box(.{ 344, 182, 125, 18 }, 4, .{ 0.7, 0.2, 0.3, 1 });
                try s.appendScene(&overlay);
                if (frame == 4) {
                    var tip = Scene.init(a, 720, 480, s.clear);
                    defer tip.deinit();
                    try tip.menuGlass(.{ 410, 176, 168, 62 }, 10, glass, 5);
                    try s.appendScene(&tip);
                }
            }
            const mode = try s.render(r, &cache, false);
            if (frame >= 2) {
                try t.expect(mode != .whole and mode != .unchanged);
                try t.expect(cache.last_damage_rects > 0);
                if (scrolling) try t.expect(cache.scroll_blit_valid);
                var pixels: i64 = 0;
                for (r.damage.items) |box| pixels += box.pixels();
                try t.expect(pixels > 0 and pixels < @divTrunc(screen.pixels(), 3));
            }
            try expectWholePixels(&s, r, reference);
        }
    }
}

test "a moving menu blurs its underlay once, refreshing only when pixels behind it change" {
    const a = std.testing.allocator;
    const r = try R.open(null, 640, 320, 1);
    defer r.close();
    const reference = try R.open(null, 640, 320, 1);
    defer reference.close();
    var cache = Cache{ .allocator = a };
    defer cache.deinit();
    const q = Rect{ 128, 42, 170, 227 };
    const material = theme.regularGlass(theme.palette(.spring_missive, false), 170, 1, .{ 0.3, 0.6, 0.7, 0.56 }, 0.52, @splat(0));
    for (0..24) |n| {
        var s = Scene.init(a, 640, 320, .{ 0.92, 0.91, 0.96, 1 });
        defer s.deinit();
        try s.box(.{ 106, if (n < 12) 66 else 86, 98, 29 }, 5, .{ 0.2, 0.3, 0.4, 0.87 });
        try s.box(.{ 525, 31 + number(n), 36, 10 }, 3, .{ 0.3, 0.4, 0.95, 1 });
        var overlay = Scene.init(a, 640, 320, s.clear);
        defer overlay.deinit();
        try overlay.menuGlass(q, 14, material, 6);
        try overlay.shadow(.{ 128, 58, 170, 227 }, 14, .{ 0, 0, 0, 0.15 }, 20, q, false);
        try overlay.box(.{ 140, 48 + number(n), 100, 31 }, 3, .{ 0.3, 0.1, 0.2, 0.61 });
        const p = number(@min(n, 23 - n)) / 11;
        const scale = 0.95 + 0.05 * p;
        overlay.applyPoseAndOpacity(0, 0, 0, (p - 1) * 6, scale, scale, q[0], q[1], p);
        try s.appendScene(&overlay);
        _ = try s.render(r, &cache, false);
        if (n == 0 or n == 12) {
            try std.testing.expect(r.stats.blur_passes > 0 and r.stats.blur_passes <= 2);
        } else {
            try std.testing.expectEqual(@as(u32, 0), r.stats.blur_passes);
        }
        // Include the menu's six-pixel travel envelope.
        try compareWholePixels(&s, r, reference, .{ 128, 36, 170, 239 });
    }
}

test "removing a glass tooltip restores the workbench behind a shrinking process popover" {
    if (!gpu.tracks_drawables) return;
    const a = std.testing.allocator;
    const r = try R.open(null, 640, 460, 1);
    defer r.close();
    const reference = try R.open(null, 640, 460, 1);
    defer reference.close();
    var c = Cache{ .allocator = a };
    defer c.deinit();
    const p = theme.palette(.spring_missive, false);
    const glass = theme.regularGlass(p, 320, 1, .{ 0.7, 0.75, 0.82, 0.2 }, 0.44, @splat(0));
    for (0..4) |frame| {
        var s = Scene.init(a, 640, 460, .{ 0.92, 0.91, 0.96, 1 });
        defer s.deinit();
        try s.box(.{ 80, 88, 430, 306 }, 5, .{ 0.2, 0.3, 0.4, 0.87 });
        const base_len = s.items.items.len;
        var panel = Scene.init(a, 640, 460, s.clear);
        defer panel.deinit();
        const rows: usize = if (frame < 3) 6 else 5;
        try panel.menuGlass(.{ 140, 36, 436, 120 + 40 * number(rows) }, 16, glass, 6);
        for (0..rows) |i| try panel.box(.{ 160, 162 + 40 * number(i), 300, 24 }, 4, .{ 0.1, 0.2, 0.3, 1 });
        try s.appendScene(&panel);
        if (frame == 1) {
            var tip = Scene.init(a, 640, 460, s.clear);
            defer tip.deinit();
            try tip.backdropGlass(.{ 130, 242, 194, 28 }, 8, p, 1);
            try s.appendScene(&tip);
        }
        _ = try s.render(r, &c, false);
        if (frame >= 2) {
            // The overlay layer reads this prefix directly. It must
            // contain neither the tooltip nor the old panel and its rows.
            try std.testing.expectEqual(base_len, c.captured_prefix.items.len);
            try std.testing.expect(r.valid_backdrop);
            try compareWholePixels(&s, r, reference, .{ 120, 30, 470, 394 });
        }
    }
}

test "a dismissed menu keeps stationary rows and gives the scroll layer back on movement" {
    if (!gpu.tracks_drawables) return;
    const a = std.testing.allocator;
    const r = try R.open(null, 720, 480, 1);
    defer r.close();
    const reference = try R.open(null, 720, 480, 1);
    defer reference.close();
    var c = Cache{ .allocator = a };
    defer c.deinit();
    const menu = Rect{ 230, 90, 360, 280 };
    const glass = theme.regularGlass(theme.palette(.spring_missive, false), menu[3], 1, .{ 0.7, 0.75, 0.82, 0.2 }, 0.44, @splat(0));
    for (0..9) |frame| {
        var s = Scene.init(a, 720, 480, .{ 0.9, 0.9, 0.85, 1 });
        defer s.deinit();
        try s.box(.{ 20, 16, 28, 20 }, 4, .{ if (frame < 4) 0.1 else 0.9, 0.1, 0.6, 1 });
        s.scroll_base = s.items.items.len;
        const offset = if (frame < 7) 0 else (frame - 6) * 5;
        for (0..12) |row| {
            try s.box(.{ 112, 52 + number(row * 30) - number(offset), 482, 16 }, 6, .{ 0.1, 0.4, 0.8, 0.6 });
        }
        if (frame >= 7) s.scroll_blit = .{
            .first = s.scroll_base.?,
            .end = s.items.items.len,
            .rect = .{ .left = 90, .top = 40, .right = 620, .bottom = 434 },
            .content_key = 23,
            .scroll_y_px = @intCast(offset),
            .recompose_window = true,
        };
        try s.backdropGlassLens(.{ 124, 354, 472, 92 }, 16, glass);
        const open = frame == 1 or frame == 2 or frame == 5;
        if (open) {
            var layer = Scene.init(a, 720, 480, s.clear);
            defer layer.deinit();
            try layer.menuGlass(menu, 14, glass, 6);
            try layer.shadow(.{ 230, 106, 360, 280 }, 14, .{ 0, 0, 0, 0.14 }, 20, menu, false);
            try layer.border(menu, 14, @splat(0), .{ 1, 1, 1, 0.86 }, @splat(1), false);
            try layer.opticalSheen(menu, 14, .{ 1, 1, 1, 0.2 }, .{ 1, 1, 1, 0.6 }, 1);
            const scale: f32 = if (frame == 2) 0.995 else 0.958;
            layer.applyPoseAndOpacity(0, 0, 0, -2, scale, scale, menu[0], menu[1], 0.75);
            try s.appendScene(&layer);
        }
        _ = try s.render(r, &c, false);
        if (frame == 3 or frame == 4 or frame == 6) {
            try std.testing.expect(c.menu_base);
            try std.testing.expectEqual(s.items.items.len, c.captured_prefix.items.len);
            try std.testing.expectEqual(@as(u32, 0), r.stats.blur_passes);
        }
        if (frame >= 7) {
            try std.testing.expect(!c.menu_base);
            try std.testing.expect(c.scroll_blit_valid);
        }
        try expectWholePixels(&s, r, reference);
    }
}

test "scrolling short runs under a stationary lens redraws only affected samples and preserves full BGRA" {
    const a = std.testing.allocator;
    const r = try R.open(null, 867, 269, 1);
    defer r.close();
    const reference = try R.open(null, 867, 269, 1);
    defer reference.close();
    var cache = Cache{ .allocator = a };
    defer cache.deinit();
    var partial: usize = 0;
    for (0..28) |n| {
        var s = Scene.init(a, 867, 269, .{ 0.94, 0.95, 0.93, 1 });
        defer s.deinit();
        try s.gradient(.{ 0, 0, 867, 269 }, 0, false, .{ 0, 0, 853, 218 }, &.{
            .{ .at = 0, .color = s.clear },
            .{ .at = 1, .color = .{ 0.25, 0.35, 0.46, 1 } },
        });
        s.scroll_base = s.items.items.len;
        const x: f32 = if (n < 9) 13 else if (n < 18) 478 else 805;
        const y = 109.25 + number(n % 9) * 11.25;
        if (n % 6 != 3) try s.box(.{ x, y, 53, 13 }, 4, .{ 0.2, 0.22, 0.26, 0.91 });
        try s.box(.{ 37, y - 98, 113, 17 }, 3, .{ 0.25, 0.4, 0.22, 0.84 });
        const q = Rect{ 12.5, 130, 838, 99 };
        var glass = theme.regularGlass(theme.palette(.spring_missive, false), 99, 1, .{ 0.3, 0.6, 0.7, 0.56 }, 0.68, @splat(0));
        glass.blur = ([_]f32{ 3.25, 5.25, 9.5, 17 })[n / 7];
        try s.backdropGlassLens(q, 13, glass);
        try s.box(.{ 660, 153, 93, 19 }, 5, .{ 0.1, 0.4, 0.3, 0.6 });
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        _ = try s.renderCached(arena.allocator(), r, &cache, false);
        if (s.sample_change) |change| {
            const bk = backdrop(q, Box.full(867, 269), glass.blur);
            const clipped = gpu.SampleRegion.compute(&bk, change);
            if (clipped.output.pixels() < bk.width * bk.height / 2) partial += 1;
        }
        try expectWholePixels(&s, r, reference);
    }
    try std.testing.expect(partial >= 10);
}

test "scroll reuse keeps moving rows under live glass pixel-identical across stops, overlays and resize" {
    const a = std.testing.allocator;
    const r = try R.open(null, 384, 256, 1);
    defer r.close();
    const reference = try R.open(null, 384, 256, 1);
    defer reference.close();
    var c = Cache{ .allocator = a };
    defer c.deinit();
    for (0..16) |frame| {
        const width: u32 = if (frame < 10) 384 else 420;
        if (frame == 10) {
            try r.resize(width, 256, 1);
            try reference.resize(width, 256, 1);
        }
        var s = Scene.init(a, width, 256, if (frame < 12) .{ 0.11, 0.12, 0.14, 1 } else .{ 0.95, 0.96, 0.97, 1 });
        defer s.deinit();
        const screen: Rect = .{ 0, 0, number(width), 256 };
        try s.gradient(screen, 0, false, .{ 0, 0, 360, 160 }, &.{
            .{ .at = 0, .color = s.clear },
            .{ .at = 1, .color = .{ 0.3, 0.6, 0.9, 1 } },
        });
        try s.box(.{ 20, 60, 24, 40 }, 4, .{ 1, if (frame < 3) 0 else 0.8, 0, 1 });
        if (frame < 13) try s.backdropBlur(.{ 10, 20, 70, 184 }, 10, 6);
        for (0..8) |_| try s.box(screen, 12, .{ 0.15, 0.17, 0.19, 0.08 });
        const overlay = frame == 7 or frame == 8;
        const paused = frame == 4 or frame == 5 or overlay;
        if (frame > 0 and !paused) s.scroll_base = s.items.items.len;
        const step = if (paused) frame - frame % 3 else frame;
        try s.box(.{ 112, 148 + number(step) * 3, 175, 18 }, 3, .{ 0.96, 0.86, 0.3, 1 });
        if (frame < 13) try s.backdropGlass(.{ 100, 140, 220, 92 }, 14, theme.palette(.spring_missive, false), 1);
        try s.box(.{ 116, 164, 48, 14 }, 6, .{ number(frame % 2), 0.2, 0.3, 0.75 });
        if (overlay) {
            var layer = Scene.init(a, width, 256, s.clear);
            defer layer.deinit();
            try layer.backdropBlur(.{ 70, 60, 240, 128 }, 16, 9);
            try layer.box(.{ 160, 122, 40, 32 }, 4, .{ 0.4, 0.7, 0.5, 0.6 });
            try s.appendScene(&layer);
        }
        _ = try s.render(r, &c, false);
        if (frame == 2 or frame == 11 or frame == 14) {
            try std.testing.expectEqual(s.scroll_base.?, c.captured_prefix.items.len);
            // A batch can intersect two disjoint dirty rectangles.
            const moving_count = s.items.items.len - s.scroll_base.?;
            try std.testing.expect(r.stats.instances <= moving_count * r.damage.items.len);
            if (frame == 14) {
                try std.testing.expectEqual(@as(u32, 0), r.stats.blur_passes);
            } else {
                try std.testing.expect(r.stats.blur_passes > 0 and r.stats.blur_passes <= 2);
            }
        }
        try expectWholePixels(&s, r, reference);
    }
}

test "disjoint animation reuses glass samples after trimming the stale backdrop" {
    if (comptime gpu.tracks_drawables) return error.SkipZigTest;
    const a = std.testing.allocator;
    const r = try R.open(null, 320, 200, 1);
    defer r.close();
    const reference = try R.open(null, 320, 200, 1);
    defer reference.close();
    var c = Cache{ .allocator = a };
    defer c.deinit();
    var s = Scene.init(a, 320, 200, .{ 0.13, 0.18, 0.24, 1 });
    defer s.deinit();
    try s.box(.{ 8, 8, 16, 16 }, 8, .{ 1, 0, 0, 1 });
    try s.box(.{ 170, 90, 60, 80 }, 6, .{ 1, 0.5, 0, 1 });
    try s.backdropBlur(.{ 120, 100, 160, 64 }, 12, 8);
    try s.box(.{ 140, 120, 60, 24 }, 12, .{ 1, 1, 1, 0.45 });
    try std.testing.expectEqual(Mode.miss, try s.render(r, &c, false));
    s.items.items[0].i.color[1] = 1;
    try std.testing.expectEqual(Mode.hit, try s.render(r, &c, false));
    r.trimIdle(30, true);
    try std.testing.expect(!r.hasBackdropImage());

    s.items.items[0].i.color[1] = 0;
    try std.testing.expectEqual(Mode.hit, try s.render(r, &c, false));
    try std.testing.expectEqual(0, r.stats.blur_passes);
    try std.testing.expect(!r.hasBackdropImage());
    try expectWholePixels(&s, r, reference);

    // Changes inside the sampled area must still refresh the glass.
    s.items.items[1].i.color[1] = 0;
    try std.testing.expectEqual(Mode.miss, try s.render(r, &c, false));
    try std.testing.expect(r.stats.blur_passes > 0);
    try expectWholePixels(&s, r, reference);
}

test "1080p active Workbench prefix with cached Composer glass and disjoint animation" {
    try checkComposerFrame(1440, 900);
    try checkComposerFrame(1920, 1080);
}

fn checkComposerFrame(w: u32, h: u32) !void {
    const r = try R.open(null, w, h, 1);
    defer r.close();
    const reference = try R.open(null, w, h, 1);
    defer reference.close();
    var c = Cache{ .allocator = std.testing.allocator };
    defer c.deinit();
    var s = Scene.init(std.testing.allocator, w, h, .{ 0.13, 0.18, 0.24, 1 });
    defer s.deinit();
    try s.box(.{ 16, 16, 16, 16 }, 8, .{ 1, 0, 0, 1 });
    try s.box(.{ number(w / 2) - 160, number(h) - 200, 200, 120 }, 6, .{ 0.92, 0.48, 0.17, 1 });
    try s.backdropBlur(.{ number(w / 2) - 480, number(h) - 180, 960, 100 }, 18, 12);
    try s.box(.{ number(w / 2) - 440, number(h) - 160, 120, 28 }, 14, .{ 1, 1, 1, 0.45 });
    try s.box(.{ number(w) - 60, number(h) - 60, 16, 16 }, 8, .{ 0, 0, 1, 1 });
    try std.testing.expectEqual(Mode.miss, try s.render(r, &c, false));
    var times: [31]u64 = undefined;
    for (0..times.len + 8) |i| {
        const value = number((i + 1) % 2);
        s.items.items[0].i.color[1] = value;
        s.items.items[4].i.color[0] = value;
        const timer = gpu.FrameTimer.start();
        try std.testing.expectEqual(Mode.hit, try s.render(r, &c, false));
        try std.testing.expectEqual(0, r.stats.blur_passes);
        const elapsed = try timer.finish(r);
        if (i >= 8) times[i - 8] = elapsed;
    }
    std.mem.sort(u64, &times, {}, std.sort.asc(u64));
    try expectWholePixels(&s, r, reference);
    std.debug.print("{s} | {d}x{d} cached Composer, two disjoint animations | {s} median of {d}: {d} ns | {d}/{d} BGRA bytes\n", .{
        std.mem.sliceTo(&r.stats.adapter_name, 0), w, h, gpu.FrameTimer.source, times.len, times[times.len / 2], w * h * 4, w * h * 4,
    });
    try std.testing.expectEqual(0, r.copy_regions.items.len);
    try std.testing.expectEqual(2, r.damage.items.len);

    // Repaint *through* cached glass as well as changing the active prefix.
    s.items.items[0].i.color[1] = 0;
    s.items.items[3].i.color[1] = 0;
    try std.testing.expectEqual(Mode.hit, try s.render(r, &c, false));
    try std.testing.expectEqual(0, r.stats.blur_passes);
    try std.testing.expectEqual(0, r.copy_regions.items.len);
    try expectWholePixels(&s, r, reference);

    // A scroll behind the Composer requires the entire Gaussian input,
    // including the opaque stripe outside the lens and below its suffix.
    s.items.items[1].i.rect[0] += 7;
    s.items.items[1].area = bounds(s.items.items[1].i.rect, 1);
    try std.testing.expectEqual(Mode.miss, try s.render(r, &c, false));
    try std.testing.expect(r.stats.blur_passes > 0 and r.stats.blur_passes <= 2);
    try std.testing.expectEqual(0, r.copy_regions.items.len);
    try expectWholePixels(&s, r, reference);

    // Only the suffix changes after the scroll. The old snapshot needs
    // repair solely where the suffix reads it for the first time.
    for (0..2) |i| {
        s.items.items[3].i.color[1] = number(1 - i);
        try std.testing.expectEqual(Mode.hit, try s.render(r, &c, false));
        try std.testing.expectEqual(0, r.stats.blur_passes);
        if (i == 1) try std.testing.expectEqual(1, r.stats.instances);
        try expectWholePixels(&s, r, reference);
    }

    // Run an overlay entry transition above frozen content, then hover it.
    var overlay = Scene.init(s.a, w, h, s.clear);
    defer overlay.deinit();
    try overlay.backdropGlassLens(.{ 120, 100, 1040, 680 }, 22, theme.settingsGlass(theme.palette(.graphite, false), 680, 1));
    try overlay.box(.{ 160, 140, 120, 28 }, 10, .{ 1, 1, 1, 0.65 });
    try s.appendScene(&overlay);
    try std.testing.expectEqual(Mode.miss, try s.render(r, &c, false));
    s.items.items[5].i.rect[0] += 8;
    s.items.items[5].area = bounds(s.items.items[5].i.rect, 1);
    _ = try s.render(r, &c, false);
    try std.testing.expect(r.valid_backdrop);
    try expectWholePixels(&s, r, reference);
    for (0..2) |i| {
        s.items.items[6].i.color[0] = number(i);
        try std.testing.expectEqual(Mode.hit, try s.render(r, &c, false));
        try std.testing.expectEqual(0, r.stats.blur_passes);
        try std.testing.expectEqual(1, r.copy_regions.items.len);
        try std.testing.expectEqual(1, r.stats.instances);
        try expectWholePixels(&s, r, reference);
    }
}

test "middle insertions and removals preserve 650 stationary siblings and overlapping paint order" {
    const a = std.testing.allocator;
    var damage: std.ArrayList(Box) = .empty;
    defer damage.deinit(a);
    var old: [704]Stamp = undefined;
    for (&old, 0..) |*st, i| {
        const x: i32 = @intCast(i * 10);
        st.* = .{ .key = i, .area = .{ .left = x, .right = x + 8, .top = 0, .bottom = 8 } };
    }
    var new: [old.len + 1]Stamp = undefined;
    new[0..50].* = old[0..50].*;
    new[50] = .{ .key = 900, .area = .{ .left = 8, .right = 24, .top = 90, .bottom = 106 } };
    new[51..].* = old[50..].*;
    new[701].key += 99;
    for (0..2) |reverse| {
        damage.clearRetainingCapacity();
        if (reverse == 0) try changedAreas(a, &damage, &old, &new) else try changedAreas(a, &damage, &new, &old);
        try std.testing.expectEqualSlices(Box, &.{ new[50].area, old[700].area }, damage.items);
    }
    const red = Stamp{ .key = 1, .area = Box.full(28, 20) };
    const blue = Stamp{ .key = 2, .area = .{ .left = 8, .right = 30, .top = 6, .bottom = 25 } };
    damage.clearRetainingCapacity();
    try changedAreas(a, &damage, &.{ red, blue, red }, &.{ red, red, blue });
    try std.testing.expectEqual(1, damage.items.len);
    const overlap = red.area.intersect(blue.area);
    try std.testing.expectEqual(overlap, damage.items[0].intersect(overlap));
}

test "regional blur downsampling preserves padded and clipped sampling bounds" {
    const clip = Box.full(1920, 1080);
    for ([_]f32{ 3, 4, 8, 16, 32 }, [_]u32{ 1, 2, 4, 8, 8 }) |sigma, down| {
        const bk = backdrop(.{ 0, 900, 720, 180 }, clip, sigma);
        try std.testing.expectEqual(@as(i32, @intCast(down)), bk.down.down);
        try std.testing.expectEqual(0, bk.down.origin[0]);
        try std.testing.expectEqual(1079, bk.down.limit[1]);
        try std.testing.expect(bk.down.origin[1] < 900 and bk.down.limit[0] > 720);
        try std.testing.expect(bk.width * down < 1000 and bk.height * down < 320);
    }
}

test "direct regional replay rebuilds stacked glass inputs in paint order" {
    const a = std.testing.allocator;
    const r = try R.open(null, 256, 160, 1);
    defer r.close();
    const reference = try R.open(null, 256, 160, 1);
    defer reference.close();
    var s = Scene.init(a, 256, 160, .{ 0.12, 0.16, 0.2, 1 });
    defer s.deinit();
    var c = Cache{ .allocator = a };
    defer c.deinit();
    try s.box(.{ 34, 16, 40, 112 }, 8, .{ 1, 0.1, 0.2, 1 });
    try s.backdropBlur(.{ 60, 18, 100, 108 }, 8, 8);
    try s.box(.{ 128, 20, 28, 112 }, 3, .{ 0, 0.8, 0.2, 0.7 });
    try s.backdropBlur(.{ 142, 36, 74, 88 }, 12, 16);
    try s.box(.{ 52, 90, 162, 24 }, 12, .{ 1, 1, 1, 0.5 });
    _ = try s.render(r, &c, false);
    s.items.items[0].i.color[2] = 1;
    try std.testing.expectEqual(Mode.miss, try s.render(r, &c, false));
    try std.testing.expect(r.stats.blur_passes > 0 and r.stats.blur_passes <= 4);
    try std.testing.expectEqual(0, r.copy_regions.items.len);
    try expectWholePixels(&s, r, reference);
}

test "1080p inserted and removed hover pill matches a whole render across a distant edit" {
    const a = std.testing.allocator;
    const w = 1920;
    const h = 1080;
    const r = try R.open(null, w, h, 1);
    defer r.close();
    const reference = try R.open(null, w, h, 1);
    defer reference.close();
    var s = Scene.init(a, w, h, .{ 0.1, 0.2, 0.3, 1 });
    defer s.deinit();
    var c = Cache{ .allocator = a };
    defer c.deinit();
    for (0..704) |i| {
        try s.box(.{ number(i % 40) * 44, number(i / 40) * 50, 24, 17 }, 4, .{ 1, 0.3, 0.4, 0.65 });
    }
    _ = try s.render(r, &c, false);
    try s.box(.{ 445, 55, 40, 24 }, 12, .{ 0, 1, 1, 0.7 });
    const pill = s.items.pop().?;
    try s.items.insert(a, 50, pill);
    s.items.items[701].i.color[2] = 1;
    const distant = s.items.items[701].area;
    for (0..2) |i| {
        if (i == 1) {
            _ = s.items.orderedRemove(50);
            s.items.items[700].i.color[2] = 0;
        }
        try std.testing.expectEqual(Mode.partial, try s.render(r, &c, false));
        try std.testing.expectEqualSlices(Box, &.{ pill.area, distant }, r.damage.items);
        try expectWholePixels(&s, r, reference);
    }
}

test "scrolling thousands of text quads compacts damage while keeping distant animations disjoint" {
    const a = std.testing.allocator;
    const w = 1440;
    const h = 900;
    const r = try R.open(null, w, h, 1);
    defer r.close();
    const reference = try R.open(null, w, h, 1);
    defer reference.close();
    var s = Scene.init(a, w, h, .{ 0.96, 0.95, 0.93, 1 });
    defer s.deinit();
    var c = Cache{ .allocator = a };
    defer c.deinit();
    // Distant sidebar indicator at left edge
    try s.box(.{ 20, 120, 14, 14 }, 7, .{ 0.14, 0.56, 0.51, 1 });
    // 600 text-sized quads in the chat column (x = 420..1100)
    for (0..600) |i| {
        const col = i % 30;
        const row = i / 30;
        try s.box(.{ 420 + number(col) * 22, 80 + number(row) * 34, 14, 18 }, 0, .{ 0.1, 0.12, 0.16, 1 });
    }
    _ = try s.render(r, &c, false);
    // Scroll the 600 chat quads by 12px and animate the distant sidebar dot.
    s.items.items[0].i.color[1] = 0.85;
    for (s.items.items[1..]) |*it| {
        it.i.rect[1] -= 12;
        it.area = bounds(it.i.rect, 1);
    }
    try std.testing.expectEqual(Mode.partial, try s.render(r, &c, false));
    // Damage stays tightly bounded (<= max_damage_rects) instead of exploding into hundreds of rects,
    // and the distant sidebar dot does not merge into the chat column.
    try std.testing.expect(r.damage.items.len >= 2 and r.damage.items.len <= max_damage_rects);
    try expectWholePixels(&s, r, reference);
}

test "static prefix blurs (wallpaper + islands) preserve partial-sample scrolling under live glass" {
    const a = std.testing.allocator;
    const w = 960;
    const h = 420;
    const r = try R.open(null, w, h, 1);
    defer r.close();
    const reference = try R.open(null, w, h, 1);
    defer reference.close();
    var c = Cache{ .allocator = a };
    defer c.deinit();
    var partial_hits: usize = 0;
    for (0..8) |frame| {
        var s = Scene.init(a, w, h, .{ 0.10, 0.14, 0.22, 1 });
        defer s.deinit();
        // Simulated wallpaper + full-viewport blur + sidebar & stage island blurs in prefix
        try s.gradient(.{ 0, 0, w, h }, 0, true, .{ 180, 90, 420, 0 }, &.{
            .{ .at = 0, .color = .{ 0.2, 0.6, 0.55, 0.45 } },
            .{ .at = 0.72, .color = .{ 0.2, 0.6, 0.55, 0 } },
        });
        try s.backdropBlur(.{ 0, 0, w, h }, 0, 10);
        try s.backdropBlur(.{ 10, 10, 220, 400 }, 14, 8);
        try s.backdropBlur(.{ 240, 10, 710, 400 }, 14, 8);
        try s.box(.{ 240, 10, 710, 400 }, 14, .{ 0.12, 0.15, 0.24, 0.78 });
        s.scroll_base = s.items.items.len;
        // Narrow scrolling run crossing the left side of the stationary composer lens
        try s.box(.{ 270, 255 + number(frame) * 7.5, 64, 16 }, 4, .{ 0.95, 0.78, 0.32, 1 });
        const lens_rect = Rect{ 260, 260, 670, 120 };
        var glass = theme.regularGlass(theme.palette(.spring_missive, true), 120, 1, .{ 0.12, 0.16, 0.24, 0.35 }, 0.68, @splat(0));
        glass.blur = 5.5;
        try s.backdropGlassLens(lens_rect, 14, glass);
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        _ = try s.renderCached(arena.allocator(), r, &c, false);
        if (frame >= 2) {
            try std.testing.expect(s.sample_change != null);
            const bk = backdrop(lens_rect, Box.full(w, h), glass.blur);
            const clipped = gpu.SampleRegion.compute(&bk, s.sample_change);
            if (clipped.output.pixels() < bk.width * bk.height / 2) partial_hits += 1;
            // Only the 1 composer lens blurs; all 3 prefix wallpaper/island blurs remain cached!
            try std.testing.expect(r.stats.blur_passes > 0 and r.stats.blur_passes <= 2);
        }
        try expectWholePixels(&s, r, reference);
    }
    try std.testing.expect(partial_hits >= 4);
}

test "stacked hollow conic borders damage only perimeter strips and skip interior pixels" {
    const a = std.testing.allocator;
    const w = 960;
    const h = 240;
    const r = try R.open(null, w, h, 1);
    defer r.close();
    const reference = try R.open(null, w, h, 1);
    defer reference.close();
    var c = Cache{ .allocator = a };
    defer c.deinit();
    const card = Rect{ 60, 40, 840, 150 };
    for (0..4) |frame| {
        var s = Scene.init(a, w, h, .{ 0.10, 0.12, 0.18, 1 });
        defer s.deinit();
        try s.box(card, 14, .{ 0.16, 0.20, 0.28, 1 });
        // Interior widgets inside the composer that should NOT be touched by the rotating border
        try s.box(.{ 160, 80, 620, 60 }, 8, .{ 0.24, 0.28, 0.36, 1 });
        const angle = number(frame) * 0.45;
        const stops = [_]Stop{
            .{ .at = 0.0, .color = .{ 0.14, 0.56, 0.51, 0.9 } },
            .{ .at = 0.5, .color = .{ 0.89, 0.76, 0.48, 0.9 } },
            .{ .at = 1.0, .color = .{ 0.14, 0.56, 0.51, 0.9 } },
        };
        for ([_]f32{ 6.0, 3.0, 1.5 }) |bw| {
            try s.conicBorder(card, 14, bw, angle, &stops);
        }
        _ = try s.render(r, &c, false);
        if (frame >= 1) {
            var damaged_px: i64 = 0;
            for (r.damage.items) |d| damaged_px += d.pixels();
            // Perimeter strips cover well under 45% of the full 840x150 = 126,000 px card area.
            try std.testing.expect(damaged_px < 55_000);
        }
        try expectWholePixels(&s, r, reference);
    }
}

test "GPU scroll-blit translates preserved rows under live glass and matches whole render bit-for-bit" {
    const a = std.testing.allocator;
    const w = 480;
    const h = 360;
    const r = try R.open(null, w, h, 1);
    defer r.close();
    const reference = try R.open(null, w, h, 1);
    defer reference.close();
    var c = Cache{ .allocator = a };
    defer c.deinit();
    const view_box = Box{ .left = 40, .top = 20, .right = 440, .bottom = 340 };
    const offsets = [_]i32{ 0, 18, 42, 66, 30, 12, 13, 328, 335, 4, 21 };
    for (offsets, 0..) |scroll_y, frame| {
        var s = Scene.init(a, w, h, .{ 0.96, 0.96, 0.97, 1 });
        defer s.deinit();
        // Stationary uniform opaque backdrop behind the scroll viewport.
        try s.box(.{ 20, 10, 440, 340 }, 0, .{ 0.94, 0.95, 0.96, 1 });
        const list_first = s.items.items.len;
        if (frame > 0) s.scroll_base = list_first;
        try s.pushClip(.{ 40, 20, 400, 320 }, 0);
        for (0..18) |row| {
            const y = 24 + number(row) * 30 - number(scroll_y);
            if (y + 22 < 20 or y > 340) continue;
            const tint: f32 = 0.2 + 0.04 * number(row % 10);
            try s.box(.{ 56, y, 360, 22 }, 6, .{ tint, 0.4, 0.7 - tint * 0.5, 1 });
        }
        const rows_end = s.items.items.len;
        try s.popClip();
        if (frame > 0) {
            s.scroll_blit = .{
                .first = list_first,
                .end = rows_end,
                .rect = view_box,
                .scroll_y_px = scroll_y,
                .content_key = 0x12345678,
            };
        }
        // Stationary liquid glass composer lens overlapping the bottom of the scroll viewport.
        try s.backdropGlass(.{ 70, 250, 340, 72 }, 14, theme.palette(.spring_missive, false), 1);
        _ = try s.render(r, &c, false);
        if (frame > 0) try std.testing.expect(c.scroll_blit_valid);
        try expectWholePixels(&s, r, reference);
    }
}

test "prefetched scroll bands survive small moves, repair removals and wrap in reverse" {
    const a = std.testing.allocator;
    var damage: std.ArrayList(Box) = .empty;
    defer damage.deinit(a);
    const view = Box.full(320, 400);
    const old = ScrollBands.init(view, 4, 0);
    var same = ScrollBands.init(view, 40, 0);
    try same.changes(&old, a, &damage, view);
    try std.testing.expectEqual(0, damage.items.len);
    same.keys[1] = 12;
    try old.changes(&same, a, &damage, view);
    try std.testing.expectEqualSlices(Box, &.{.{ .left = 0, .top = 252, .right = 320, .bottom = 508 }}, damage.items);
    damage.clearRetainingCapacity();
    const reverse = ScrollBands.init(view, -4, 0);
    try reverse.changes(&old, a, &damage, view);
    try std.testing.expectEqualSlices(Box, &.{.{ .left = 0, .top = -252, .right = 320, .bottom = 4 }}, damage.items);
}

test "prefetch ignores the outer rounded shell but keeps the row clip" {
    if (!gpu.tracks_drawables) return;
    const a = std.testing.allocator;
    const r = try R.open(null, 200, 260, 1);
    defer r.close();
    const view = Box{ .left = 20, .top = 40, .right = 180, .bottom = 220 };
    var keys: [3]u64 = undefined;
    for ([_]i32{ 32, 96, 96 }, 0..) |y, j| {
        var s = Scene.init(a, 200, 260, @splat(0));
        defer s.deinit();
        try s.pushClip(.{ 0, 20, 200, 220 }, 10);
        try s.pushClip(.{ 20, 40, 160, 180 }, 0);
        var bands = ScrollBands.init(view, y, s.active_clip);
        const top = 103 - number(y);
        try s.pushClip(.{ 40, top - 12, if (j == 2) 30 else 120, 44 }, 5);
        try s.box(.{ 60, top, 40, 16 }, 4, .{ 1, 0.4, 0.2, 1 });
        bands.include(&s, r, s.computeAtlasSigs(), y, view, s.items.items[0], null);
        keys[j] = bands.keys[0];
    }
    try std.testing.expect(keys[0] != 0 and keys[0] == keys[1] and keys[1] != keys[2]);
}

test "running sidebar ink and the crossing pane shadow keep independent scroll layers" {
    if (!gpu.tracks_drawables) return;
    const t = std.testing;
    const a = t.allocator;
    const r = try R.open(null, 320, 200, 1);
    defer r.close();
    for (0..7) |j| {
        var s = Scene.init(a, 320, 200, .{ 0.1, 0.2, 0.5, 1 });
        defer s.deinit();
        try s.box(.{ 10, 10, 85, 180 }, 13, .{ 0.4, 0.2, 0.6, 1 });
        const nav = s.items.items.len;
        if (j >= 4) {
            try s.box(.{ 20, 18, 70, 14 }, 3, @splat(1));
            s.markNavigation(nav);
            try s.box(.{ 18, if (j == 5) 20 else 39, 76, 2 }, 0, @splat(0.5));
        }
        const timer = s.items.items.len;
        try s.box(.{ 60, 50, 30, 15 }, 4, .{ 1, 1, 1, 1 });
        s.recordSidebarActivity(timer);
        const pane: Rect = .{ 101, 10, 150, 180 };
        if (j == 1) try s.box(.{ 80, 54, 40, 20 }, 1, .{ 1, 0, 0, 1 });
        if (j != 2) try s.shadow(pane, 11, .{ 0.2, 0.1, 0.4, 0.6 }, 7, pane, false);
        // The alignment padding on the strip crosses the main pane here.
        if (j == 6) try s.box(.{ 94, 10, 156, 180 }, 0, @splat(1));
        s.scroll_base = s.items.items.len;
        try s.box(.{ 108, 60, 100, 40 }, 9, .{ 0.2, 0.6, 0.8, 1 });
        const end = s.items.items.len;
        try s.box(.{ 265, 15, 45, 170 }, 5, .{ 1, 1, 1, 1 });
        s.scroll_blit = .{
            .first = s.scroll_base.?,
            .end = end,
            .rect = .{ .left = 105, .top = 10, .right = 245, .bottom = 190 },
            .scroll_y_px = 1,
            .content_key = 23,
            .live = true,
            .recompose_window = true,
            .workspace = .{ .first = end, .end = end + 1 },
        };
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        // Test both spare capacity and a tightly sized caller-owned list.
        try s.items.ensureUnusedCapacity(a, 1);
        const original = try scratch.allocator().dupe(Item, s.items.items);
        var frame = s;
        if (j == 3 or j == 6) frame.items.capacity = frame.items.items.len;
        var move: Scene.ActivityMove = .{};
        try frame.liftSidebarActivity(scratch.allocator(), &move);
        const blit = frame.scroll_blit.?;
        try t.expectEqual(0, s.scroll_blit.?.activity_len);
        try t.expectEqual(end, s.scroll_blit.?.workspace.?.first);
        if (j == 1) {
            // Solid overlap cannot be reordered.
            try t.expectEqual(0, blit.activity_len);
            try t.expectEqual(s.items.items.ptr, frame.items.items.ptr);
            continue;
        }
        const strip: usize = @intFromBool(j != 2);
        const moved_nav: usize = @intFromBool(j == 4 or j == 6);
        try t.expectEqual(j != 3 and j != 6, frame.items.items.ptr == s.items.items.ptr);
        try t.expectEqual(1 + moved_nav, blit.activity_len);
        try t.expectEqual(moved_nav, blit.navigation_len);
        try t.expectEqual(strip, blit.activity_shadow_len);
        try t.expectEqual(end + strip, blit.workspace.?.first);
        try t.expectEqual(end + strip + 1, blit.workspace.?.end);
        try t.expectEqual(s.scroll_base.? - 1 - moved_nav, frame.scroll_base.?);
        try t.expectEqual(original[timer].i.rect, frame.items.items[blit.end + moved_nav].i.rect);
        if (moved_nav != 0) try t.expectEqual(original[nav].i.rect, frame.items.items[blit.end].i.rect);
        const plan = (try frame.partitionScrollOverlay(r, scratch.allocator(), frame.items.items[blit.end..], frame.computeAtlasSigs())).?;
        try t.expectEqual(if (moved_nav == 0) 6 + strip else 12, plan.chrome_count);
        try t.expectEqual(moved_nav, plan.chrome[11].items.len);
        try t.expectEqual(1, plan.chrome[5].items.len);
        try t.expectEqual(strip, plan.chrome[6].items.len);
        if (strip != 0) {
            const right = frame.items.items[blit.first - @as(usize, if (j == 6) 2 else 1)];
            try t.expectEqual(frame.clipBounds(right.clip).left, plan.chrome[6].box.right);
        }
        move.restore(frame.items.items);
        try t.expectEqualDeep(original, s.items.items);
    }
}

test "scrolling sidebar preserves crossing shadows and defers to a glass sample across the boundary" {
    if (!gpu.tracks_drawables) return;
    const a = std.testing.allocator;
    const r = try R.open(null, 320, 200, 1);
    defer r.close();
    const reference = try R.open(null, 320, 200, 1);
    defer reference.close();
    var cache = Cache{ .allocator = a };
    defer cache.deinit();
    for (0..7) |j| {
        var s = Scene.init(a, 320, 200, .{ 0.1, 0.2, 0.5, 1 });
        defer s.deinit();
        try s.box(.{ 10, 10, 85, 180 }, 13, .{ 0.4, 0.2, 0.6, 1 });
        s.scroll_base = s.items.items.len;
        s.moving_column = .{ .first = s.scroll_base.?, .right = 94 };
        try s.pushClip(.{ 10, 10, 84, 180 }, 0);
        try s.box(.{ 22, 50 - number(j) * 4, 76, 36 }, 9, .{ 1, 0.4, 0.2, 1 });
        try s.popClip();
        s.scroll_blit = .{
            .first = s.scroll_base.?,
            .end = s.items.items.len,
            .rect = .{ .left = 10, .top = 10, .right = 94, .bottom = 190 },
            .scroll_y_px = @intCast(j * 4),
            .content_key = 23,
            .live = true,
            .sidebar = true,
        };
        const pane: Rect = .{ 99, 10, 212, 180 };
        try s.shadow(pane, 11, .{ 0.2, 0.1, 0.4, 0.6 }, 7, pane, false);
        try s.box(.{ 122, 74 + number(j) * 2, 160, 56 }, 9, .{ 0.2, 0.6, 0.8, 1 });
        try s.backdropBlur(.{ if (j == 5) 96 else 128, 80, 135, 50 }, 8, 5);
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        var frame = s;
        try frame.liftSidebar(scratch.allocator());
        try std.testing.expectEqual(j != 5, frame.scroll_blit.?.recompose_window);
        _ = try frame.render(r, &cache, false);
        // The transparent ring rounds the row's antialiased edges before compositing.
        try compareWholePixels(&s, r, reference, .{ 22, 26, 72, 60 });
    }
}

test "sidebar thumb keeps its layer next to the fixed footer" {
    if (!gpu.tracks_drawables) return;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = try R.open(null, 320, 200, 1);
    defer r.close();
    var keys: ?[2]u64 = null;
    for ([_]f32{ 20, 129.5 }) |y| {
        var s = Scene.init(a, 320, 200, .{ 0, 0, 0, 1 });
        s.scroll_blit = .{ .first = 0, .end = 1, .rect = Box.full(100, 160), .scroll_y_px = 0, .content_key = 1, .sidebar = true };
        try s.box(.{ 92, y, 4, 28 }, 2, .{ 1, 1, 1, 0.5 });
        try s.box(.{ 10, 162, 90, 30 }, 4, .{ 1, 1, 1, 1 });
        const plan = (try s.partitionScrollOverlay(r, a, s.items.items, s.computeAtlasSigs())).?;
        try std.testing.expectEqual(2, plan.chrome_count);
        const current = [2]u64{ plan.chrome[0].geom_key, plan.chrome[1].geom_key };
        if (keys) |prev| try std.testing.expectEqual(prev, current);
        keys = current;
    }
}

test "live scroll repairs edits and removals across ring wrap with a moving sidebar" {
    if (!gpu.tracks_drawables) return;
    const a = std.testing.allocator;
    const r = try R.open(null, 320, 240, 1);
    defer r.close();
    const reference = try R.open(null, 320, 240, 1);
    defer reference.close();
    var cache = Cache{ .allocator = a };
    defer cache.deinit();
    var sheen: u64 = 0;
    for ([_]i32{ 0, 12, 6, 6, 6, -8, 40, 200, 178, 8 }, 0..) |y, frame| {
        var s = Scene.init(a, 320, 240, .{ 0.1, 0.2, 0.5, 1 });
        defer s.deinit();
        s.moving_column = .{ .first = 0, .right = 72 };
        try s.box(.{ 30, 18 + number(@min(frame, 2)), 12, 12 }, 6, .{ 1, 0.3, 0.1, 1 });
        s.scroll_base = s.items.items.len;
        try s.pushClip(.{ 80, 10, 220, 220 }, 0);
        try s.pushClip(.{ 82, 14, 216, 204 }, 10);
        for (0..14) |row| {
            if (row == 3 and frame == 4) continue;
            const tint: f32 = if (row == 3 and frame >= 3) 0.8 else 0.2;
            const top = 14 + number(row) * 30 - number(y);
            try s.pushClip(.{ 96, top, 160, 18 }, 4);
            try s.box(.{ 90, top, 190, 20 }, 5, .{ tint, 0.4, 0.6, 1 });
            if (row == 4) try s.gradient(.{ 110, top + 6, 120, 3 }, 0, false, .{ 110, 0, 230, 0 }, &.{
                .{ .at = 0, .color = .{ 1, 0, 0, 1 } },
                .{ .at = 1, .color = .{ 0, if (frame == 3) 1 else 0, 1, 1 } },
            });
            try s.popClip();
        }
        try s.popClip();
        try s.popClip();
        s.scroll_blit = .{
            .first = s.scroll_base.?,
            .end = s.items.items.len,
            .rect = .{ .left = 80, .top = 10, .right = 300, .bottom = 230 },
            .scroll_y_px = y,
            .content_key = 42,
            .recompose_window = true,
            .live = true,
        };
        try s.backdropGlass(.{ 98, 176, 182, 48 }, 12, theme.palette(.spring_missive, false), 1);
        _ = try s.render(r, &cache, false);
        if (frame > 0) try std.testing.expect(cache.scroll_blit_valid and cache.scroll_bands != null);
        if (frame == 1) sheen = cache.scroll_bands.?.keys[4];
        if (frame == 2) {
            try std.testing.expect(cache.scroll_blit_ring_y > 0);
            try std.testing.expectEqual(sheen, cache.scroll_bands.?.keys[4]);
        }
        if (frame == 3) try std.testing.expect(sheen != cache.scroll_bands.?.keys[4]);
        try expectWholePixels(&s, r, reference);
    }
}

test "live streaming scroll-blit skips distant top header blur on stationary bottom edits and matches whole render" {
    const a = std.testing.allocator;
    const r = try R.open(null, 360, 320, 1);
    defer r.close();
    const reference = try R.open(null, 360, 320, 1);
    defer reference.close();
    var cache = Cache{ .allocator = a };
    defer cache.deinit();
    const pal = theme.palette(.spring_missive, true);

    // Frames 0..1: seed at scroll_y=20. Frames 2..4: bottom streaming line grows with dy=0 (top header must NOT re-blur!).
    // Frame 5: auto-follow scrolls by 8px (top header MUST update and match renderWhole bit-for-bit).
    const scroll_ys = [_]i32{ 20, 20, 20, 20, 20, 28 };
    for (scroll_ys, 0..) |sy, frame| {
        var s = Scene.init(a, 360, 320, .{ 0.08, 0.09, 0.12, 1 });
        defer s.deinit();
        // Rotating sidebar spinner in prefix before scroll_base.
        s.moving_column = .{ .first = 0, .right = 64 };
        try s.box(.{ 18, 24 + number(frame % 3), 10, 10 }, 5, .{ 0.9, 0.4, 0.2, 1 });

        s.scroll_base = s.items.items.len;
        try s.pushClip(.{ 72, 10, 276, 296 }, 0);
        for (0..10) |row| {
            const top = 16 + number(row) * 28 - number(sy);
            const w: f32 = if (row == 8) 90 + number(frame) * 18 else 180;
            try s.box(.{ 84, top, w, 16 }, 4, .{ 0.3, 0.55, 0.85, 1 });
        }
        try s.popClip();
        s.scroll_blit = .{
            .first = s.scroll_base.?,
            .end = s.items.items.len,
            .rect = .{ .left = 72, .top = 10, .right = 348, .bottom = 306 },
            .scroll_y_px = sy,
            .content_key = 99,
            .recompose_window = true,
            .live = true,
        };
        // Top translucent header glass over the top of the scroll area.
        try s.backdropGlass(.{ 72, 10, 276, 36 }, 8, pal, 1);
        _ = try s.render(r, &cache, false);
        if (frame > 0) try std.testing.expect(cache.scroll_blit_valid and cache.scroll_bands != null);
        // Frames 2..4 only mutated row 8 near y=220 with dy=0: top header glass (y=10..46) must reuse cached blur!
        if (frame >= 2 and frame <= 4) {
            try std.testing.expectEqual(@as(u32, 0), r.stats.blur_passes);
            if (!gpu.tracks_drawables) {
                for (r.damage.items) |box| try std.testing.expect(box.right <= 72 or box.top > 160);
            }
        }
        // Frame 5 scrolled by 8px: top header glass must refresh and match whole render!
        if (frame == 5) {
            try std.testing.expect(r.stats.blur_passes > 0);
        }
        try expectWholePixels(&s, r, reference);
    }
}

test "scroll coverage skips empty bands and coalesces dense text across odd boundaries" {
    const view = Box{ .left = 40, .top = 13, .right = 840, .bottom = 1014 };
    var sparse = ScrollCoverage{};
    sparse.include(view, .{ .left = 20, .top = 12, .right = 140, .bottom = 70 });
    sparse.include(view, .{ .left = 640, .top = 900, .right = 992, .bottom = 1080 });
    sparse.finish();
    try std.testing.expectEqual(2, sparse.count);
    try std.testing.expectEqual(Box{ .left = 40, .top = 13, .right = 140, .bottom = 70 }, sparse.boxes[0]);
    try std.testing.expectEqual(Box{ .left = 640, .top = 900, .right = 840, .bottom = 1014 }, sparse.boxes[1]);
    var dense = ScrollCoverage{};
    dense.include(view, view);
    dense.finish();
    try std.testing.expectEqual(1, dense.count);
    try std.testing.expectEqual(view, dense.boxes[0]);

    var glass = ScrollCoverage{ .sample_top = 800 };
    glass.include(view, .{ .left = 30, .top = 0, .right = 860, .bottom = 786 });
    glass.include(view, .{ .left = 100, .top = 760, .right = 150, .bottom = 846 });
    glass.finish();
    try std.testing.expectEqual(2, glass.count);
    try std.testing.expectEqual(@as(i32, 800), glass.boxes[0].bottom);
    try std.testing.expectEqual(Box{ .left = 100, .top = 800, .right = 150, .bottom = 846 }, glass.boxes[1]);

    var under = ScrollCoverage{ .sample_top = 800 };
    under.include(view, .{ .left = 600, .top = 923, .right = 900, .bottom = 1080 });
    under.finish();
    try std.testing.expectEqual(1, under.count);
    try std.testing.expectEqual(Box{ .left = 600, .top = 923, .right = 840, .bottom = 1014 }, under.boxes[0]);
}

test "scroll damage follows populated rows and leaves a distant glass sample intact" {
    const a = std.testing.allocator;
    const w = 480;
    const h = 360;
    const r = try R.open(null, w, h, 1);
    defer r.close();
    const reference = try R.open(null, w, h, 1);
    defer reference.close();
    var c = Cache{ .allocator = a };
    defer c.deinit();
    for ([_]i32{ 0, 3, 14, 19, 17, 2 }, 0..) |scroll_y, frame| {
        var s = Scene.init(a, w, h, .{ 0.96, 0.96, 0.97, 1 });
        defer s.deinit();
        try s.box(.{ 90, 208, 120, 130 }, 6, .{ 0.2, 0.5, 0.8, 1 });
        s.scroll_base = s.items.items.len;
        try s.box(.{ 132, 76 - number(scroll_y), 86, 24 }, 0, .{ 0.2, 0.6, 0.8, 1 });
        s.scroll_blit = .{
            .first = s.scroll_base.?,
            .end = s.items.items.len,
            .rect = .{ .left = 38, .top = 20, .right = 439, .bottom = 339 },
            .scroll_y_px = scroll_y,
            .content_key = 42,
            .recompose_window = true,
        };
        try s.backdropGlass(.{ 70, 250, 340, 62 }, 14, theme.palette(.spring_missive, false), 1);
        _ = try s.render(r, &c, false);
        if (frame > 1) {
            try std.testing.expect(c.scroll_blit_valid);
            try std.testing.expectEqual(0, r.stats.blur_passes);
            var pixels: i64 = 0;
            for (r.damage.items) |area| pixels += area.pixels();
            try std.testing.expect(pixels > 0 and pixels < 5000);
        }
        try expectWholePixels(&s, r, reference);
    }
}

test "stationary glass overlay over a small live indicator uses partial blur and matches whole render" {
    const a = std.testing.allocator;
    const w = 960;
    const h = 640;
    const r = try R.open(null, w, h, 1);
    defer r.close();
    const reference = try R.open(null, w, h, 1);
    defer reference.close();
    var c = Cache{ .allocator = a };
    defer c.deinit();
    const pop_rect = Rect{ 500, 40, 420, 460 };
    var partial_hits: usize = 0;
    for (0..5) |frame| {
        var s = Scene.init(a, w, h, .{ 0.94, 0.93, 0.90, 1 });
        defer s.deinit();
        // Rich workbench background + stationary composer glass + small animating top-right orb.
        try s.gradient(.{ 0, 0, w, h }, 0, false, .{ 0, 0, w, h }, &.{
            .{ .at = 0, .color = .{ 0.96, 0.95, 0.92, 1 } },
            .{ .at = 1, .color = .{ 0.85, 0.88, 0.91, 1 } },
        });
        try s.box(.{ 24, 180 + number(frame % 2) * 2, 18, 18 }, 9, .{ 0.2, 0.6, 0.5, 1 }); // disjoint sidebar spinner
        try s.box(.{ 860, 72, 24, 24 }, 12, .{ 0.15 + 0.12 * number(frame), 0.55, 0.72, 1 }); // live orb under popover
        try s.backdropGlass(.{ 160, 520, 620, 96 }, 14, theme.palette(.spring_missive, false), 1);

        // Append stationary menuGlass popover overlay directly over the live top-right orb.
        var overlay = Scene.init(a, w, h, .{ 0, 0, 0, 0 });
        defer overlay.deinit();
        const glass = theme.regularGlass(theme.palette(.spring_missive, false), pop_rect[3], 1, .{ 0.95, 0.96, 0.98, 0.52 }, 0.65, @splat(0));
        try overlay.menuGlass(pop_rect, 14, glass, 8);
        try overlay.box(.{ pop_rect[0] + 20, pop_rect[1] + 24, 180, 16 }, 4, .{ 0.2, 0.24, 0.28, 0.85 });
        try s.appendScene(&overlay);

        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        _ = try s.renderCached(arena.allocator(), r, &c, false);
        if (frame >= 2) {
            try std.testing.expect(s.sample_change != null);
            const sample_rect = Rect{ pop_rect[0], pop_rect[1] - 8, pop_rect[2], pop_rect[3] + 16 };
            const bk = backdrop(sample_rect, Box.full(w, h), glass.blur);
            const clipped = gpu.SampleRegion.compute(&bk, s.sample_change);
            if (clipped.output.pixels() < bk.width * bk.height / 2) partial_hits += 1;
            var dmg_px: i64 = 0;
            for (r.damage.items) |d| dmg_px += d.pixels();
            // Partial backdrop blur avoids damaging the entire 420x460 (193,200 px) popover.
            try std.testing.expect(dmg_px < 95_000);
        }
        try expectWholePixels(&s, r, reference);
    }
    try std.testing.expect(partial_hits >= 3);
}

test "overlapping glass samples partition the ring without double drawing or losing the cached middle" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s = Scene.init(a, 400, 640, @splat(0));
    const full = Box.full(400, 640);
    try s.pushClip(.{ 0, 0, 400, 640 }, 0);
    try s.box(.{ 0, 0, 400, 640 }, 0, .{ 1, 1, 1, 0.7 });
    try s.popClip();
    var quad = s.items.items[0];
    quad.image = 99;
    const glass = theme.settingsGlass(theme.palette(.spring_missive, false), 42, 1);
    for ([_]f32{ 550, 10, 578 }) |y| try s.backdropGlassLens(.{ 0, y, 400, 42 }, 12, glass);
    const ps = Scene.PreparedScroll{
        .before = &.{},
        .rows = s.items.items[0..1],
        .after = s.items.items[1..],
        .quads = &.{quad},
        .view = full,
        .ring_y = 0,
        .ring_h = 640,
        .uniform = false,
        .dirty_pixels = true,
    };
    var frame = s;
    const flat = try ps.flatten(&frame, a);
    try t.expectEqual(1, s.clips.items.len);
    for (0..640) |y| {
        var hits: usize = 0;
        for (flat) |it| {
            if (it.effect != 0) continue;
            const area = it.area.intersect(frame.clipBounds(it.clip));
            if (y < area.top or y >= area.bottom) continue;
            hits += 1;
            if (y == 320) try t.expectEqual(99, it.image);
            if (y == 20 or y == 580) try t.expectEqual(0, it.image);
        }
        try t.expectEqual(1, hits);
    }
}

test "transparent premultiplied scroll-blit works over radial gradient glass backdrops within 1 LSB" {
    const a = std.testing.allocator;
    const w = 480;
    const h = 360;
    const r = try R.open(null, w, h, 1);
    defer r.close();
    const reference = try R.open(null, w, h, 1);
    defer reference.close();
    var c = Cache{ .allocator = a };
    defer c.deinit();
    const view_box = Box{ .left = 40, .top = 40, .right = 440, .bottom = 320 };
    for (0..5) |frame| {
        var s = Scene.init(a, w, h, .{ 0.95, 0.94, 0.91, 1 });
        defer s.deinit();
        // Non-uniform atmospheric linear + radial backdrop (same structure as Spring Missive / Nebula glass).
        try s.gradient(.{ 0, 0, w, h }, 0, false, .{ 0, 0, w, h }, &.{
            .{ .at = 0, .color = .{ 0.96, 0.94, 0.90, 1 } },
            .{ .at = 1, .color = .{ 0.87, 0.90, 0.95, 1 } },
        });
        try s.gradient(.{ 0, 0, w, h }, 0, true, .{ 80, 40, 260, 0 }, &.{
            .{ .at = 0, .color = .{ 0.32, 0.87, 0.78, 0.16 } },
            .{ .at = 0.76, .color = .{ 0.32, 0.87, 0.78, 0 } },
        });
        const list_first = s.items.items.len;
        s.scroll_base = list_first;
        try s.pushClip(.{ 40, 40, 400, 280 }, 0);
        const scroll_y: i32 = @intCast(frame * 18);
        for (0..12) |row_i| {
            const ry = 48 + @as(f32, @floatFromInt(row_i * 42)) - @as(f32, @floatFromInt(scroll_y));
            if (ry + 34 < 40 or ry > 320) continue;
            try s.border(.{ 52, ry, 376, 32 }, 8, .{ 1, 1, 1, 0.72 }, .{ 0.2, 0.25, 0.32, 0.25 }, @splat(1), false);
            try s.box(.{ 64, ry + 10, 120, 12 }, 3, .{ 0.14, 0.18, 0.24, 0.9 });
        }
        try s.popClip();
        const rows_end = s.items.items.len;
        s.scroll_blit = .{
            .first = list_first,
            .end = rows_end,
            .rect = view_box,
            .scroll_y_px = scroll_y,
            .content_key = 0x55aa1234,
        };
        try s.backdropGlass(.{ 70, 250, 340, 62 }, 14, theme.palette(.spring_missive, false), 1);
        _ = try s.render(r, &c, false);
        if (frame > 0) try std.testing.expect(c.scroll_blit_valid);

        const actual = try a.alloc(u8, w * h * 4);
        defer a.free(actual);
        try r.readback(actual, w * 4);
        try reference.begin();
        try s.renderWhole(reference, false);
        const expected = try a.alloc(u8, w * h * 4);
        defer a.free(expected);
        try reference.readback(expected, w * 4);
        var max_diff: u8 = 0;
        for (actual, expected) |av, ev| {
            const d: u8 = if (av > ev) av - ev else ev - av;
            if (d > max_diff) max_diff = d;
        }
        try std.testing.expect(max_diff <= 1);
    }
}

test "scroll-blit inside a 1px-inset rounded island clip leaves no horizontal strip seams" {
    const a = std.testing.allocator;
    const w = 480;
    const h = 360;
    const r = try R.open(null, w, h, 1);
    defer r.close();
    const reference = try R.open(null, w, h, 1);
    defer reference.close();
    var c = Cache{ .allocator = a };
    defer c.deinit();
    const offsets = [_]i32{ 0, 22, 41, 58, 73, 86, 97, 106, 113, 118, 95, 60 };
    for (offsets, 0..) |scroll_y, frame| {
        var s = Scene.init(a, w, h, .{ 0.96, 0.95, 0.92, 1 });
        defer s.deinit();
        // Non-uniform atmospheric backdrop so the scroll layer is premultiplied transparent.
        try s.gradient(.{ 0, 0, w, h }, 0, false, .{ 0, 0, w, h }, &.{
            .{ .at = 0, .color = .{ 0.97, 0.96, 0.93, 1 } },
            .{ .at = 1, .color = .{ 0.92, 0.93, 0.96, 1 } },
        });
        // Outer rounded island clip (inset 1.25px from the 20..340 pane, simulating fractional DPI).
        try s.pushClip(.{ 21.25, 21.25, 437.5, 317.5 }, 16.25);
        const island_clip = s.active_clip;
        const list_first = s.items.items.len;
        s.scroll_base = list_first;
        // Row list clip extends 1.25px below the rounded island clip (matching paint_below = bottom_inset).
        try s.pushClip(.{ 20, 60, 440, 280 }, 0);
        const row_clip = s.active_clip;
        // Tall solid bubble spanning multiple scroll frames (like a long Bot reply).
        try s.box(.{ 44, 72 - number(scroll_y), 320, 420 }, 16, .{ 0.87, 0.87, 0.86, 1 });
        for (0..18) |line| {
            const ly = 92 + number(line * 22) - number(scroll_y);
            try s.box(.{ 64, ly, 240, 8 }, 2, .{ 0.16, 0.18, 0.22, 1 });
        }
        try s.popClip();
        const rows_end = s.items.items.len;
        s.scroll_blit = .{
            .first = list_first,
            .end = rows_end,
            .rect = .{ .left = 20, .top = 60, .right = 460, .bottom = 340 },
            .clip = island_clip,
            .row_clip = row_clip,
            .recompose_window = true,
            .scroll_y_px = scroll_y,
            .content_key = 0x77bb4321,
        };
        try s.popClip();
        _ = try s.render(r, &c, false);
        if (frame > 0) try std.testing.expect(c.scroll_blit_valid);
        const actual = try a.alloc(u8, w * h * 4);
        defer a.free(actual);
        try r.readback(actual, w * 4);
        try reference.begin();
        try s.renderWhole(reference, false);
        const expected = try a.alloc(u8, w * h * 4);
        defer a.free(expected);
        try reference.readback(expected, w * 4);
        var max_interior_diff: u8 = 0;
        var max_fringe_diff: u8 = 0;
        for (0..h) |py| {
            for (0..w) |px| {
                const off = (py * w + px) * 4;
                for (0..4) |ch| {
                    const av = actual[off + ch];
                    const ev = expected[off + ch];
                    const d: u8 = if (av > ev) av - ev else ev - av;
                    // On the single fractional AA boundary pixel of `island_clip` (y=338, bottom=338.75),
                    // group-composited scroll_blit avoids double-blending overlapping items (differing by a few LSB).
                    // Everywhere inside the island (0..338), scroll_blit must match whole render within 1 LSB.
                    if (py == 338) {
                        if (d > max_fringe_diff) max_fringe_diff = d;
                    } else if (d > max_interior_diff) {
                        max_interior_diff = d;
                    }
                }
            }
        }
        try std.testing.expect(max_interior_diff <= 1);
        try std.testing.expect(max_fringe_diff <= 8);
    }
}

test "large middle insertion resynchronizes damage across distant edits without damaging untouched middle" {
    const a = std.testing.allocator;
    var old_stamps: std.ArrayList(Stamp) = .empty;
    defer old_stamps.deinit(a);
    var new_stamps: std.ArrayList(Stamp) = .empty;
    defer new_stamps.deinit(a);

    // 1. Top region (y = 0..40): new frame inserts 48 extra glyphs here (> 16 lookahead).
    for (0..10) |idx| {
        const st = Stamp{ .key = 100 + idx, .area = .{ .left = @intCast(idx * 8), .top = 0, .right = @intCast(idx * 8 + 8), .bottom = 20 } };
        try old_stamps.append(a, st);
        try new_stamps.append(a, st);
    }
    for (0..48) |idx| {
        try new_stamps.append(a, .{ .key = 9000 + idx, .area = .{ .left = @intCast(80 + idx * 4), .top = 10, .right = @intCast(84 + idx * 4), .bottom = 28 } });
    }
    // 2. Large untouched middle region (y = 100..600): 400 identical stamps.
    for (0..400) |idx| {
        const y: i32 = 100 + @as(i32, @intCast(idx));
        const st = Stamp{ .key = 2000 + idx, .area = .{ .left = 20, .top = y, .right = 300, .bottom = y + 1 } };
        try old_stamps.append(a, st);
        try new_stamps.append(a, st);
    }
    // 3. Distant edited caret at bottom (y = 760..780): breaks common suffix trimming.
    try old_stamps.append(a, .{ .key = 50001, .area = .{ .left = 40, .top = 760, .right = 42, .bottom = 780 } });
    try new_stamps.append(a, .{ .key = 50002, .area = .{ .left = 40, .top = 760, .right = 42, .bottom = 780 } });

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var damage: std.ArrayList(Box) = .empty;
    try changedAreas(arena.allocator(), &damage, old_stamps.items, new_stamps.items);

    const middle = Box{ .left = 20, .top = 100, .right = 300, .bottom = 500 };
    for (damage.items) |box| {
        try std.testing.expect(box.intersect(middle).empty());
    }
    try std.testing.expect(damage.items.len >= 2);
}

test "showing the header at the scroll boundary changes the clip but preserves the line in the ring" {
    const t = std.testing;
    const original = Box{ .left = 10, .top = 122, .right = 330, .bottom = 480 };
    var at_top = original;
    at_top.top += 84;
    var sb = ScrollBlit{ .first = 0, .end = 1, .rect = at_top, .scroll_y_px = 0, .content_key = 1, .min_top = 120, .max_bottom = 500 };
    const top_y = sb.ringY(at_top);
    const top = ScrollBands.init(at_top, top_y, 1);
    const screen_y = at_top.top + 32;
    const height = 900;
    const origin = at_top.top - top.extent(at_top).top;
    for ([_]i32{ 1, 72, 83, 85, 90, 40, 2 }) |delta| {
        sb.scroll_y_px = delta;
        const next_y = sb.ringY(original);
        const moved = ScrollBands.init(original, next_y, 1);
        const shift = next_y - top_y;
        const ring_y = @mod(origin + shift, height);
        try t.expectEqual(origin + screen_y - at_top.top, @mod(ring_y + screen_y - delta - original.top, height));
        try t.expectEqual(sb.ringTop(at_top), sb.ringTop(original));
        try t.expectEqual(@mod(top.phase + shift, top.height), moved.phase);
    }
    sb.min_top = null;
    try t.expectEqual(sb.scroll_y_px, sb.ringY(at_top));
}

test "workspace progress can animate without repainting the navigation or file list" {
    if (comptime !@hasDecl(R, "supports_ca_layers")) return error.SkipZigTest;
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const r = try R.open(null, 1600, 1050, 1);
    defer r.close();
    var s = Scene.init(t.allocator, 1600, 1050, .{ 0, 0, 0, 1 });
    defer s.deinit();
    try s.box(.{ 30, 65, 800, 16 }, 2, @splat(1));
    try s.box(.{ 30, 900, 800, 100 }, 15, @splat(1));
    try s.box(.{ 18, 10, 824, 40 }, 0, @splat(1));
    try s.box(.{ 900, 10, 680, 50 }, 0, @splat(1));
    try s.box(.{ 1540, 10, 40, 42 }, 4, @splat(1));
    try s.box(.{ 900, 63, 680, 2 }, 1, @splat(1));
    try s.box(.{ 920, 63, 186, 2 }, 1, @splat(0.3));
    s.markFileRefresh(4, 5);
    try s.box(.{ 940, 64, 200, 860 }, 2, @splat(1));
    s.scroll_blit = .{ .first = 0, .end = 1, .rect = Box.full(850, 1050), .scroll_y_px = 10, .content_key = 7, .foreground = .{ .dock = 1, .header = 2 }, .workspace = .{ .first = 3, .end = 8 } };
    const a = arena.allocator();
    const sigs = s.computeAtlasSigs();
    const before = (try s.partitionScrollOverlay(r, a, s.items.items[1..], sigs)).?;
    try t.expectEqual(2, before.chrome[9].items.len);
    try t.expect(before.chrome[9].box.pixels() < 3000);
    try t.expectEqual(1, before.chrome[10].items.len);
    try t.expectEqual(1, before.chrome[7].items.len);
    s.items.items[4].i.color[3] = 0.5;
    s.items.items[6].i.color[3] = 0.5;
    const changed = (try s.partitionScrollOverlay(r, a, s.items.items[1..], sigs)).?;
    try t.expect(before.chrome[9].content_key != changed.chrome[9].content_key);
    for ([_]usize{ 3, 7 }) |idx| try t.expectEqual(before.chrome[idx].geom_key, changed.chrome[idx].geom_key);
    try t.expect(before.chrome[10].content_key != changed.chrome[10].content_key);
    var data = (try s.captureIsland(t.allocator, 3, 0, 0, 0, none)).?;
    defer data.deinit(t.allocator);
    s.items.shrinkRetainingCapacity(3);
    try s.replayIsland(t.allocator, &data);
    const replay = (try s.partitionScrollOverlay(r, a, s.items.items[1..], sigs)).?;
    for ([_]usize{ 3, 7, 9, 10 }) |idx| try t.expectEqual(changed.chrome[idx].content_key, replay.chrome[idx].content_key);
}

test "file highlight and copy control can move without replacing tree glyphs" {
    if (comptime !@hasDecl(R, "supports_ca_layers")) return error.SkipZigTest;
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = try R.open(null, 800, 600, 1);
    defer r.close();
    var s = Scene.init(t.allocator, 800, 600, @splat(1));
    defer s.deinit();
    const full = Box.full(800, 600);
    try s.box(.{ 60, 20, 120, 20 }, 1, @splat(1));
    try s.box(.{ 10, 50, 770, 38 }, 7, @splat(0.25));
    s.markFileOverlay(1, false);
    try s.box(.{ 60, 58, 139, 20 }, 1, @splat(1));
    try s.box(.{ 720, 58, 20, 20 }, 2, @splat(1));
    s.markFileOverlay(3, true);
    try s.box(.{ 60, 102, 177, 20 }, 1, @splat(1));
    const sigs = s.computeAtlasSigs();
    var before: Scene.ScrollLayerPlan = .{};
    const items = s.items.items;
    _ = (try s.splitFileHover(&before, r, a, items, full, sigs)).?;
    try t.expectEqual(3, before.chrome[7].items.len);
    try t.expect(before.chrome[7].box.right < 300);
    try t.expectEqual(1, before.chrome[12].items.len);
    try t.expectEqual(1, before.chrome[13].items.len);
    try t.expect(Scene.ScrollLayerPlan.z_order[12] < Scene.ScrollLayerPlan.z_order[7] and Scene.ScrollLayerPlan.z_order[7] < Scene.ScrollLayerPlan.z_order[13]);
    items[1].i.color[3] = 0.5;
    items[3].i.color[3] = 0.7;
    var next: Scene.ScrollLayerPlan = .{};
    _ = (try s.splitFileHover(&next, r, a, items, full, sigs)).?;
    try t.expectEqual(before.chrome[7].content_key, next.chrome[7].content_key);
    for ([_]usize{ 12, 13 }) |i| try t.expect(before.chrome[i].content_key != next.chrome[i].content_key);
    const saved = items[0].area;
    items[0].area = items[1].area;
    try t.expect(try s.splitFileHover(&next, r, a, items, full, sigs) == null);
    items[0].area = saved;
    items[4].area = items[3].area;
    try t.expect(try s.splitFileHover(&next, r, a, items, full, sigs) == null);
}

test "a large thread list reuses rows while the indicator, hover and scroll thumb change" {
    if (comptime !@hasDecl(R, "supports_ca_layers")) return error.SkipZigTest;
    const t = std.testing;
    const r = try R.open(null, 1300, 2300, 1);
    defer r.close();
    var a = std.heap.ArenaAllocator.init(t.allocator);
    defer a.deinit();
    var s = Scene.init(t.allocator, 1300, 2300, .{ 0, 0, 0, 1 });
    defer s.deinit();
    // The selected row's background is painted before the virtual list.
    try s.box(.{ 28, 580, 456, 72 }, 10, @splat(0.2));
    var hot: usize = 0;
    var timer: usize = 0;
    for (0..27) |i| {
        const y = 32 + @as(f32, @floatFromInt(i)) * 80;
        const start = s.items.items.len;
        if (i == 1) hot = start;
        try s.box(.{ 24, y, 478, 74 }, 8, @splat(0.6));
        try s.box(.{ 40, y + 22, 207, 23 }, 4, @splat(0.8));
        if (i == 7 or i == 18) {
            if (i == 7) timer = s.items.items.len;
            try s.box(.{ 380, y + 20, 100, 27 }, 0, @splat(0.75));
            s.recordSidebarActivity(s.items.items.len - 1);
        }
        s.markListRow(start, y);
    }
    const thumb = s.items.items.len;
    try s.box(.{ 492, 937, 8, 129 }, 4, @splat(0.23));
    const list_end = s.items.items.len;
    s.markThreadList(0, list_end);
    s.scroll_base = list_end;
    try s.box(.{ 560, 200, 650, 1700 }, 1, @splat(1));
    s.scroll_blit = .{ .first = list_end, .end = list_end + 1, .rect = .{ .left = 545, .top = 0, .right = 1275, .bottom = 2200 }, .scroll_y_px = 40, .content_key = 8, .live = true, .recompose_window = true };
    const orig = try a.allocator().dupe(Item, s.items.items);
    var frame = s;
    var moved: Scene.ActivityMove = .{};
    try frame.liftSidebarActivity(a.allocator(), &moved);
    const sb = frame.scroll_blit.?;
    try t.expectEqual(list_end, sb.activity_len);
    const items = frame.items.items[sb.end..];
    const sigs = frame.computeAtlasSigs();
    const before = (try frame.partitionScrollOverlay(r, a.allocator(), items, sigs)).?;
    items[hot].i.color[3] = 0.5;
    items[timer].i.color[3] = 0.5;
    items[thumb].i.color[3] = 0.18;
    const after = (try frame.partitionScrollOverlay(r, a.allocator(), items, sigs)).?;
    try t.expectEqual(1, after.chrome[Scene.ScrollLayerPlan.file_start - 1].items.len);
    var changed: usize = 0;
    var count: usize = 0;
    var last_z: f64 = 12.5;
    for (before.chrome, after.chrome, 0..) |b1, b2, idx| {
        if (b1.items.len == 0) continue;
        const z = Scene.ScrollLayerPlan.z_order[idx];
        try t.expect(z > last_z and z < 14);
        last_z = z;
        count += b1.items.len;
        if (b1.content_key != b2.content_key) {
            try t.expect(b1.box.pixels() < 180000);
            changed += 1;
        }
    }
    try t.expectEqual(3, changed);
    try t.expectEqual(list_end, count);
    moved.restore(frame.items.items);
    try t.expectEqualDeep(orig, s.items.items);
}

test "only a single integral stationary shell can clip the scrolling layers" {
    const t = std.testing;
    var s = Scene.init(t.allocator, 1920, 1200, @splat(0));
    defer s.deinit();
    try s.pushClip(.{ 570, 122, 1328, 1056 }, 26);
    const shell = s.active_clip;
    const view = Box{ .left = 570, .right = 1898, .top = 122, .bottom = 840 };
    try t.expectEqual(shell, s.roundedScrollShell(s.active_clip, view));
    try s.pushClip(.{ 570, 122, 1328, 718 }, 0);
    try t.expectEqual(shell, s.roundedScrollShell(s.active_clip, view));
    try s.pushClip(.{ 570, 122, 1328, 718 }, 10);
    try t.expectEqual(none, s.roundedScrollShell(s.active_clip, view));
    try s.popClip();
    try s.popClip();
    try s.popClip();
    try s.pushClip(.{ 570, 122, 1328, 1056 }, 0.5);
    try t.expectEqual(none, s.roundedScrollShell(s.active_clip, view));
    try s.popClip();
    try s.pushClip(.{ 570, 121.75, 1328, 1056 }, 26);
    try t.expectEqual(none, s.roundedScrollShell(s.active_clip, view));
    try s.popClip();
}

test "a fixed sidebar divider can touch the moving list but must not paint over it" {
    const t = std.testing;
    for ([_]f32{ 2108, 2107, 2107.75 }) |y| {
        var scene = Scene.init(t.allocator, 3696, 2216, @splat(0));
        defer scene.deinit();
        try scene.pushClip(.{ 22, 586, 524, 1522 }, 0);
        try scene.box(.{ 26, 2076, 516, 60 }, 7, @splat(1));
        scene.markThreadList(0, 1);
        try scene.popClip();
        try scene.box(.{ 20, y, 528, 2 }, 0, @splat(0.15));
        scene.scroll_base = scene.items.items.len;
        try scene.box(.{ 601, 610, 220, 90 }, 0, @splat(1));
        scene.scroll_blit = .{ .first = scene.scroll_base.?, .end = scene.items.items.len, .rect = .{ .left = 570, .right = 1900, .top = 122, .bottom = 2110 }, .content_key = 11, .scroll_y_px = 2, .live = true, .recompose_window = true };
        var scratch = std.heap.ArenaAllocator.init(t.allocator);
        defer scratch.deinit();
        var frame = scene;
        var move: Scene.ActivityMove = .{};
        defer move.restore(frame.items.items);
        try frame.liftSidebarActivity(scratch.allocator(), &move);
        try t.expectEqual(@as(usize, @intFromBool(y == 2108)), frame.scroll_blit.?.activity_len);
    }
}

test "borrowed scroll rows preserve clips, bounds and paint order on both sides of a wrap" {
    const t = std.testing;
    const r = try R.open(null, 448, 384, 1);
    defer r.close();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var scene = Scene.init(t.allocator, 640, 512, @splat(0));
    defer scene.deinit();
    try scene.pushClip(.{ 30, 20, 560, 448 }, 0);
    const clip = scene.active_clip;
    try scene.box(.{ 137, 113, 6, 6 }, 1, @splat(1)); // occluded
    try scene.box(.{ 106, 92, 281, 172 }, 0, @splat(1));
    try scene.pushClip(.{ 50, 31, 420, 330 }, 0);
    try scene.box(.{ 64, 45, 72, 40 }, 3, @splat(0.5)); // deliberately omitted
    try scene.gradient(.{ 60, 59, 104, 60 }, 4, false, .{ 60, 75, 164, 75 }, &.{ .{ .at = 0, .color = .{ 1, 0, 0, 1 } }, .{ .at = 1, .color = .{ 0, 0, 1, 1 } } });
    try scene.shadow(.{ 206, 125, 114, 88 }, 8, @splat(0.5), 7, .{ 210, 130, 106, 81 }, false);
    try scene.popClip();
    try scene.popClip();
    const rows = scene.items.items;
    const original = try a.dupe(Item, rows);
    const selected = [_]usize{ 0, 1, 3, 4 };
    var local = Scene.init(a, 448, 384, @splat(0));
    local.stops = scene.stops;
    for ([_]i32{ 23, -45, 0 }) |dy| {
        const source = Scene.ScrollItems{ .indices = &selected, .clips = scene.clips.items, .row_clip = clip, .dx = -33, .dy = dy };
        const borrowed = try local.compileScroll(r, a, rows, source, null);
        var copy = Scene.init(a, 448, 384, @splat(0));
        copy.stops = scene.stops;
        try copy.clips.appendSlice(a, scene.clips.items);
        for (selected) |idx| {
            var it = rows[idx];
            if (it.clip == clip) it.clip = none;
            try copy.items.append(a, it);
        }
        Scene.stripScrollAncestorClips(&copy, scene.clips.items, clip);
        copy.translateInt(-33, dy);
        const expected = try copy.compile(r, a, copy.items.items, false, null);
        try t.expectEqual(3, expected.instance_count);
        try t.expectEqual(expected.instance_count, borrowed.instance_count);
        try t.expectEqual(expected.batch_count, borrowed.batch_count);
        try t.expectEqual(expected.stop_float_count, borrowed.stop_float_count);
        const bytes = expected.instance_count * @sizeOf(gpu.Instance);
        try t.expectEqualSlices(u8, expected.instances.?[0..bytes], borrowed.instances.?[0..bytes]);
        try t.expectEqualSlices(f32, expected.stops.?[0..expected.stop_float_count], borrowed.stops.?[0..borrowed.stop_float_count]);
        try t.expectEqualDeep(expected.batches.?[0..expected.batch_count], borrowed.batches.?[0..borrowed.batch_count]);
        try t.expectEqualDeep(original, rows);
    }
}

test "title controls cross only the outer shadow tail and restore the caller's packets" {
    if (!gpu.tracks_drawables) return;
    const t = std.testing;
    const a = t.allocator;
    const r = try R.open(null, 320, 200, 1);
    defer r.close();
    const ref = try R.open(null, 320, 200, 1);
    defer ref.close();
    for ([_]bool{ false, true }) |dark| for ([_]bool{ false, true }) |right| for (0..4) |k| {
        var sc = Scene.init(a, 320, 200, if (dark) .{ 0.10, 0.12, 0.17, 1 } else .{ 0.91, 0.94, 0.98, 1 });
        defer sc.deinit();
        try sc.box(.{ 12, 34, 52, 52 }, 16, .{ 0.4, 0.6, 0.7, 1 });
        const first = sc.items.items.len;
        if (k != 0) try sc.border(.{ 226, 34, 52, 52 }, 16, .{ 0.3, 0.85, 0.64, if (k == 1) 0.18 else 0.08 }, .{ 0.3, 0.85, 0.64, 0.34 }, @splat(2), false);
        try sc.box(.{ 237.5, 45.5, 29, 29 }, 6, .{ 0.39, 0.8, 0.64, 1 });
        sc.markTitleControl(first);
        const pane: Rect = .{ 20, 120, 290, 128 };
        const lower: f32 = if (right) 132 else 128;
        try sc.shadow(.{ 20, if (k == 2) 100 else lower, 290, 128 }, 28, if (dark) .{ 0, 0, 0, 0.48 } else .{ 0.3, 0.22, 0.45, 0.09 }, if (right) 22 else 18, pane, false);
        if (k == 3) try sc.box(.{ 248, 38, 18, 18 }, 1, @splat(0.3));
        try sc.box(pane, 28, .{ 0.2, 0.3, 0.4, 0.6 });
        sc.scroll_base = sc.items.items.len;
        try sc.box(.{ 50, 140, 160, 28 }, 4, @splat(0.6));
        sc.scroll_blit = .{ .first = sc.scroll_base.?, .end = sc.items.items.len, .rect = .{ .left = 30, .right = 270, .top = 125, .bottom = 186 }, .content_key = 10, .scroll_y_px = 2, .live = true, .recompose_window = true };
        const original = try a.dupe(Item, sc.items.items);
        defer a.free(original);
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        var moved: Scene.ActivityMove = .{};
        var frame = sc;
        try frame.liftTitleControl(scratch.allocator(), &moved);
        try t.expectEqual(k < 2, moved.row.len > 0);
        try r.begin();
        try frame.renderWhole(r, false);
        moved.restore(frame.items.items);
        try t.expectEqualDeep(original, sc.items.items);
        try compareWholePixels(&sc, r, ref, .{ 224, 32, 56, 56 });
    };
}

test "a clipped popover list keeps its local keys and does not absorb an independent tooltip" {
    if (comptime !@hasDecl(R, "supports_ca_layers")) return error.SkipZigTest;
    const t = std.testing;
    const a = t.allocator;
    const r = try R.open(null, 480, 360, 1);
    defer r.close();
    const p = theme.palette(.spring_missive, false);
    const body: Rect = .{ 128, 44, 268, 278 };
    const area: Rect = .{ 140, 136, 244, 162 };
    var panel = Scene.init(a, 480, 360, @splat(0));
    defer panel.deinit();
    try panel.menuGlass(body, 14, theme.regularGlass(p, body[3], 1, .{ 0.95, 0.96, 0.98, 0.52 }, 0.65, @splat(0)), 6);
    try panel.shadow(.{ 128, 52, 268, 278 }, 14, .{ 0, 0, 0, 0.13 }, 18, body, false);
    try panel.box(.{ 140, 84, 108, 20 }, 3, @splat(0.3));
    const first = panel.items.items.len;
    try panel.pushClip(area, 0);
    try panel.box(.{ 144, 118, 100, 36 }, 4, @splat(0.9));
    try panel.box(.{ 144, 262, 100, 44 }, 4, @splat(0.2));
    try panel.popClip();
    panel.markOverlayRows(first, area);
    var tip = Scene.init(a, 480, 360, @splat(0));
    defer tip.deinit();
    const q: Rect = .{ 152, 250, 136, 32 };
    try tip.shadow(.{ 152, 252, 136, 32 }, 8, .{ 0, 0, 0, 0.1 }, 4, q, false);
    try tip.backdropGlass(q, 8, p, 1);
    var root = Scene.init(a, 480, 360, @splat(0));
    defer root.deinit();
    try root.box(.{ 0, 0, 480, 360 }, 0, @splat(1));
    try root.appendScene(&panel);
    const end = root.items.items.len;
    try root.appendSceneWithPose(&tip, 0, 0, 1, 1, 0, 0, 1);
    try t.expectEqual(1 + first, root.overlay_rows.?.first);
    try t.expectEqual(end, root.overlay_rows.?.end);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    const original = try scratch.dupe(Item, root.items.items);
    const displayed = (try root.compileFloating(scratch, r, 1, end)).?;
    const bubble = (try root.compileFloating(scratch, r, end, root.items.items.len)).?;
    try t.expectEqualDeep(original, root.items.items);
    try t.expect(bubble.rows == null and displayed.rows != null);
    try t.expectEqual(bounds(area, 0), displayed.rows.?.area);
    try t.expectEqual(@as(u32, 244), displayed.rows.?.list.width);
    root.items.items[first + 1].i.color[0] = 0.25;
    const changed = (try root.compileFloating(scratch, r, 1, end)).?;
    try t.expectEqual(displayed.geom, changed.geom);
    try t.expect(displayed.lens.band_keys.len >= 2);
    try t.expectEqualSlices(u64, displayed.lens.band_keys, changed.lens.band_keys);
    root.items.items[first].i.color[1] = 0.75;
    const new_label = (try root.compileFloating(scratch, r, 1, end)).?;
    try t.expect(!std.mem.eql(u64, displayed.lens.band_keys, new_label.lens.band_keys));
    try t.expectEqual(displayed.lens.band_keys[displayed.lens.band_keys.len - 1], new_label.lens.band_keys[new_label.lens.band_keys.len - 1]);
    try t.expect(displayed.rows.?.key != changed.rows.?.key);
    root.overlay_rows.?.viewport.top += 20;
    try t.expect((try root.compileFloating(scratch, r, 1, end)).?.rows == null);
}

test "title control never consumes a scrollbar or jump button slot as replies grow" {
    if (comptime !@hasDecl(R, "supports_ca_layers")) return error.SkipZigTest;
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = try R.open(null, 160, 100, 1);
    defer r.close();
    var initial: ?[4]u64 = null;
    for ([_]f32{ 131, 378.5, 760, 1823, 2250.25 }) |y| {
        var s = Scene.init(a, 5080, 2650, .{ 0, 0, 0, 1 });
        s.scroll_blit = .{ .first = 0, .end = 1, .rect = Box.full(3300, 2580), .scroll_y_px = 0, .content_key = 1 };
        try s.box(.{ 4776, 20, 52, 52 }, 12, @splat(0.5));
        try s.box(.{ 4782, 26, 40, 40 }, 10, @splat(0.8));
        s.markTitleControl(0);
        try s.box(.{ 3368, y, 8, 68 }, 4, @splat(0.43));
        try s.box(.{ 1420, 2160, 230, 47 }, 23, @splat(0.86));
        try s.box(.{ 824, 1800, 296, 112 }, 20, @splat(0.77));
        const plan = (try s.partitionScrollOverlay(r, a, s.items.items, s.computeAtlasSigs())).?;
        const title = plan.chrome[Scene.ScrollLayerPlan.title_control];
        try t.expectEqual(2, title.items.len);
        try t.expect(title.box.pixels() < 3200);
        try t.expect(plan.chrome[0].box.pixels() < 1024);
        const keys = [4]u64{ title.geom_key, plan.chrome[0].geom_key, plan.chrome[1].geom_key, plan.chrome[2].geom_key };
        if (initial) |earlier| try t.expectEqual(earlier, keys);
        initial = keys;
    }
}

test "file labels and icons move as bands and include the scissor in their key" {
    if (comptime !@hasDecl(R, "supports_ca_layers")) return error.SkipZigTest;
    const t = std.testing;
    const r = try R.open(null, 1200, 1500, 1);
    defer r.close();
    const full = Box.full(1200, 1500);
    var s = Scene.init(t.allocator, 1200, 1500, @splat(0));
    defer s.deinit();
    try s.pushClip(.{ 200, 100, 650, 1300 }, 0);
    for (0..2) |pass| {
        for (0..13) |idx| {
            const y = number(@as(u32, @intCast(idx))) * 76;
            const first = s.items.items.len;
            try s.box(.{ if (pass == 0) 260 else 225, y + 170, if (pass == 0) 450 else 24, 22 }, 2, @splat(0.5));
            s.markListRow(first, y);
        }
    }
    try s.popClip();
    const sigs = s.computeAtlasSigs();
    var first = Scene.ScrollLayerPlan{};
    const all = s.items.items;
    _ = s.partitionFileRows(&first, r, sigs, all, full);
    for (all) |*it| Scene.translateItem(it, 0, -38);
    var moved = Scene.ScrollLayerPlan{};
    _ = s.partitionFileRows(&moved, r, sigs, all, full);
    var count: usize = 0;
    var layers: usize = 0;
    var z: f64 = 27.375;
    for (first.chrome, moved.chrome, 0..) |old, new, idx| {
        if (old.items.len == 0) continue;
        try t.expectEqual(old.geom_key, new.geom_key);
        try t.expect(old.content_key != new.content_key);
        try t.expectEqual(old.box.top - 38, new.box.top);
        try t.expectEqual(all[count..].ptr, new.items.ptr);
        const nz = Scene.ScrollLayerPlan.z_order[idx];
        try t.expect(nz > z and nz < 27.625);
        z = nz;
        count += new.items.len;
        layers += 1;
    }
    try t.expectEqual(all.len, count);
    try t.expect(layers > 4);
    s.updateClipRect(0, .{ 200, 140, 650, 1260 });
    const first_group = moved.chrome[7];
    const clipped = s.clusterKeys(r, first_group.items, first_group.box, sigs);
    try t.expect(clipped.geom != first_group.geom_key);
}

test "changing modal glass transparency and switching tabs leaves zero stale previous-tab pixels" {
    const t = std.testing;
    const r = try R.open(null, 320, 240, 1);
    defer r.close();
    r.direct_window = true;
    var cache = Cache{ .allocator = t.allocator };
    defer cache.deinit();

    const buildFrame = struct {
        fn f(s: *Scene, glass_level: f32, tab_b: bool) !void {
            s.reset(320, 240, .{ 0.94, 0.93, 0.90, 1 });
            // Workbench background
            try s.box(.{ 0, 0, 320, 240 }, 0, .{ 0.92, 0.91, 0.88, 1 });
            try s.box(.{ 20, 20, 120, 80 }, 8, .{ 0.2, 0.6, 0.5, 1 });
            // Settings modal glass sheet (changes tint when glass_level changes 60% -> 75%)
            var pal = theme.palette(.spring_missive, false);
            pal.glass_level = glass_level;
            try s.backdropGlassLens(.{ 16, 16, 288, 208 }, 12, theme.settingsGlass(pal, 208, 1));
            if (!tab_b) {
                // Tab A (Appearance): bright red block in lower-right area
                try s.box(.{ 160, 130, 100, 60 }, 4, .{ 0.95, 0.1, 0.1, 1 });
            } else {
                // Tab B (About): bright blue block in upper-right area ONLY (lower-right must be clean glass!)
                try s.box(.{ 160, 40, 100, 50 }, 4, .{ 0.1, 0.2, 0.95, 1 });
            }
        }
    }.f;

    var s = Scene.init(t.allocator, 320, 240, .{ 0.94, 0.93, 0.90, 1 });
    defer s.deinit();

    // Frame 1: Tab A at 60% glass (mode 2 capture)
    try buildFrame(&s, 0.60, false);
    _ = try s.render(r, &cache, false);

    // Frame 2: Drag glass slider to 75% on Tab A (triggers mode 1 full-scene partial)
    try buildFrame(&s, 0.75, false);
    _ = try s.render(r, &cache, false);

    // Frame 3: Switch to Tab B (About) at 75% glass -> Tab A's red block at (200, 150) MUST be completely gone!
    try buildFrame(&s, 0.75, true);
    _ = try s.render(r, &cache, false);

    var out: [320 * 240 * 4]u8 = undefined;
    try r.readback(&out, 320 * 4);
    // Pixel (200, 60) inside Tab B's blue card -> blue dominant
    const blue_off = (60 * 320 + 200) * 4;
    try t.expect(out[blue_off + 0] > 200 and out[blue_off + 2] < 60);
    // Pixel (200, 150) where Tab A's red card USED to be -> MUST NOT be red!
    const old_red_off = (150 * 320 + 200) * 4;
    try t.expect(@abs(@as(i32, out[old_red_off + 2]) - @as(i32, out[old_red_off + 0])) < 30);
}
