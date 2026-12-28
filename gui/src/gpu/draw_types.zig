//! CPU draw lists shared by Core Animation, Direct3D 11 and Vulkan. Only plain values
//! and renderer-owned texture IDs cross the backend boundary.
const std = @import("std");
pub const UploadRect = extern struct { x: u32, y: u32, w: u32, h: u32 };
pub const Instance = extern struct {
    rect: [4]f32,
    radii: [4]f32,
    inner: [4]f32,
    color: [4]f32,
    color2: [4]f32,
    border: [4]f32,
    grad: [4]f32,
    uv: [4]f32,
    clip: [4]f32,
    clip_radii: [4]f32,
    params: [4]f32,
    transform0: [4]f32,
    transform1: [4]f32,
    transform2: [4]f32,

    /// Resolve a crystal lens once on the compiled copy, after choosing the
    /// blur tier. All backends consume the same device-pixel geometry.
    /// For glass, grad.xy carries pixels per point and the edge mix.
    pub fn resolveGlass(i: *Instance, bk: *const Backdrop) void {
        if (i.border[2] <= 0.5 or i.inner[0] <= 0 or i.inner[1] <= 0) return;
        const scale = if (i.grad[0] > 0) i.grad[0] else 1;
        const frost = std.math.clamp(bk.blurPoints(scale) / 4, 0, 1);
        const short = @min(i.rect[2], i.rect[3]);
        // The normal changes discontinuously past a corner's centre.
        // Square headers still bend along the straight sides.
        var height = @min(i.inner[0], short * 0.45);
        for (i.radii) |r| {
            if (@abs(r) > 0.05) height = @min(height, @abs(r));
        }
        const depth = @min(i.inner[1] / i.inner[0] * std.math.lerp(@as(f32, 1), 0.85, frost), 1.72);
        const amount = @min(height * depth, short * 0.48);
        const spread = std.math.clamp(amount * i.border[3] * 0.16, 0, @min(scale, height * 0.07)) * (1 - frost);
        i.inner[0] = height;
        i.inner[1] = amount;
        i.border[3] = if (amount > 0) spread / amount else 0;
        i.grad[1] = if (i.color[3] > 0.005 and frost > 0.01) 0.62 * @min(1, frost * 2.5) else 0;
    }
};
pub const Scissor = extern struct {
    left: i32,
    top: i32,
    right: i32,
    bottom: i32,
    pub fn full(w: u32, h: u32) Scissor {
        return .{ .left = 0, .top = 0, .right = @intCast(w), .bottom = @intCast(h) };
    }
    pub fn intersect(a: Scissor, b: Scissor) Scissor {
        return .{
            .left = @max(a.left, b.left),
            .top = @max(a.top, b.top),
            .right = @min(a.right, b.right),
            .bottom = @min(a.bottom, b.bottom),
        };
    }
    pub fn empty(a: Scissor) bool {
        return a.left >= a.right or a.top >= a.bottom;
    }
    pub fn pixels(a: Scissor) i64 {
        if (a.empty()) return 0;
        return (@as(i64, a.right) - a.left) * (@as(i64, a.bottom) - a.top);
    }
    pub fn mergeWaste(a: Scissor, b: Scissor, both: Scissor) i64 {
        return both.pixels() - a.pixels() - b.pixels() + a.intersect(b).pixels();
    }
    pub fn large(a: Scissor) bool {
        return !a.empty() and @as(i64, a.right - a.left) * (a.bottom - a.top) >= 20_000;
    }
    pub fn combine(a: Scissor, b: Scissor) Scissor {
        return .{ .left = @min(a.left, b.left), .top = @min(a.top, b.top), .right = @max(a.right, b.right), .bottom = @max(a.bottom, b.bottom) };
    }
    pub fn enclosing(boxes: []const Scissor, limit: Scissor) Scissor {
        var bounds = std.mem.zeroes(Scissor);
        for (boxes) |box| {
            const clipped = box.intersect(limit);
            if (!clipped.empty()) bounds = if (bounds.empty()) clipped else bounds.combine(clipped);
        }
        return bounds;
    }
    // hit is the nonempty intersection to remove. The strips are disjoint.
    pub fn outside(a: Scissor, hit: Scissor) [4]Scissor {
        return .{
            .{ .left = a.left, .right = a.right, .top = a.top, .bottom = hit.top },
            .{ .left = a.left, .right = a.right, .top = hit.bottom, .bottom = a.bottom },
            .{ .left = a.left, .right = hit.left, .top = hit.top, .bottom = hit.bottom },
            .{ .left = hit.right, .right = a.right, .top = hit.top, .bottom = hit.bottom },
        };
    }
};
pub const FilterPass = extern struct { origin: [2]i32, limit: [2]i32, shift: [2]i32, dir: [2]i32, down: i32, radius: i32, sigma: f32, mode: i32 };
pub const Backdrop = extern struct {
    down: FilterPass,
    blur_h: FilterPass,
    blur_v: FilterPass,
    width: u32,
    height: u32,
    has_blur: u32,

    pub fn blurPoints(bk: *const Backdrop, scale: f32) f32 {
        if (bk.has_blur == 0) return 0;
        const down: f32 = @floatFromInt(@max(1, bk.down.down));
        return std.math.clamp(bk.blur_h.sigma * down / scale, 0.5, 42);
    }
};
pub fn backdropSig(bk: *const Backdrop) u64 {
    const key = struct {
        width: u32,
        height: u32,
        has_blur: u32,
        origin: [2]i32,
        limit: [2]i32,
        down: i32,
        radius: i32,
        sigma_bits: u32,
    }{
        .width = bk.width,
        .height = bk.height,
        .has_blur = bk.has_blur,
        .origin = bk.down.origin,
        .limit = bk.down.limit,
        .down = bk.down.down,
        .radius = bk.blur_h.radius,
        .sigma_bits = @bitCast(bk.blur_h.sigma),
    };
    return std.hash.Wyhash.hash(0xb4c4d209, std.mem.asBytes(&key));
}
// Work backwards from the changed output texels. The vertical pass reads
// neighbouring rows, and the horizontal pass reads neighbouring columns.
// Keep the original viewport, texel phase and clamp limits for all passes.
pub const SampleRegion = struct {
    input: Scissor,
    down: Scissor,
    horizontal: Scissor,
    output: Scissor,

    pub fn compute(bk: *const Backdrop, changed: ?Scissor) SampleRegion {
        const full = Scissor.full(bk.width, bk.height);
        const src = Scissor{ .left = bk.down.origin[0], .top = bk.down.origin[1], .right = bk.down.limit[0] + 1, .bottom = bk.down.limit[1] + 1 };
        const whole = SampleRegion{ .input = src, .down = full, .horizontal = full, .output = full };
        const box = (changed orelse return whole).intersect(src);
        const d = bk.down.down;
        if (box.empty() or d <= 0) return whole;
        const radius = bk.blur_h.radius + 1;
        const output = full.intersect(.{
            .left = @divFloor(box.left - src.left, d) - radius - 1,
            .top = @divFloor(box.top - src.top, d) - radius - 1,
            .right = @divFloor(box.right - src.left + d - 1, d) + radius + 1,
            .bottom = @divFloor(box.bottom - src.top + d - 1, d) + radius + 1,
        });
        const horizontal = full.intersect(.{ .left = output.left, .top = output.top - radius, .right = output.right, .bottom = output.bottom + radius });
        const down = full.intersect(.{ .left = horizontal.left - radius, .top = horizontal.top, .right = horizontal.right + radius, .bottom = horizontal.bottom });
        const input = src.intersect(.{ .left = src.left + (down.left - 1) * d, .top = src.top + (down.top - 1) * d, .right = src.left + (down.right + 1) * d, .bottom = src.top + (down.bottom + 1) * d });
        return .{ .input = input, .down = down, .horizontal = horizontal, .output = output };
    }
};

pub const DrawBatch = extern struct {
    start: u32,
    count: u32,
    scissor: Scissor,
    bounds: Scissor,
    image: u64,
    chroma: u64,
    clip_mask: u64,
    effect_id: u64,
    backdrop_index: u32,
    classes: u32,
    flags: u32,
    uniform_offset: u32,
    uniform_len: u32,
    shader_textures: [4]u64,
};
pub const DrawList = extern struct {
    width: u32,
    height: u32,
    clear_rgba: [4]f32,
    mask_atlas: u64,
    color_atlas: u64,
    instances: ?[*]const u8,
    instance_count: u32,
    stops: ?[*]const f32,
    stop_float_count: u32,
    batches: ?[*]const DrawBatch,
    batch_count: u32,
    backdrops: ?[*]const Backdrop,
    backdrop_count: u32,
    uniform_data: ?[*]const u8,
    uniform_data_len: u32,
};
pub const FrameStats = extern struct { gpu_ns: u64, draw_calls: u32, instances: u32, blur_passes: u32, mode: u32, adapter_name: [128]u8 };
comptime {
    if (@sizeOf(Instance) != 224 or @sizeOf(Scissor) != 16 or @sizeOf(FilterPass) != 48 or @sizeOf(Backdrop) != 156 or
        @sizeOf(UploadRect) != 16 or @sizeOf(DrawBatch) != 128 or @offsetOf(DrawBatch, "shader_textures") != 96 or @sizeOf(FrameStats) != 152)
        @compileError("unexpected draw list ABI layout");
    if (@sizeOf(usize) == 8 and (@sizeOf(DrawList) != 120 or @offsetOf(DrawList, "instances") != 40)) @compileError("unexpected draw list ABI layout");
}
pub fn slice(comptime T: type, ptr: ?[*]const T, n: usize) ![]const T {
    if (n == 0) return &.{};
    return (ptr orelse return error.NullData)[0..n];
}

pub const retained_sample: u32 = 16;
pub const uniform_sample: u32 = 32;
pub const partial_sample: u32 = 64;
pub const fast_ui_batch: u32 = 128;
pub const fast_grad_batch: u32 = 256;
pub const fast_shadow_batch: u32 = 512;
pub const liquid_button_batch: u32 = 1024;

pub fn sampleRegion(bk: *const Backdrop, b: *const DrawBatch) SampleRegion {
    if (b.flags & partial_sample == 0) return SampleRegion.compute(bk, null);
    const rect: [4]i32 = @bitCast(b.shader_textures[2..4].*);
    return SampleRegion.compute(bk, .{ .left = rect[0], .top = rect[1], .right = rect[2], .bottom = rect[3] });
}
// The fully hollow interior in local coordinates. Callers add their AA
// margin in device pixels after applying the transform.
pub fn transparentInset(i: *align(1) const Instance, shadow: bool) ?f32 {
    if (shadow) {
        if (i.params[0] != 1 or i.params[1] != 0) return null;
    } else {
        // Unfilled solid, dashed (params[1]=1), or Oklab conic (params[1]=2, params[2]=6) borders.
        const conic = i.params[1] == 2 and i.params[2] == 6;
        const plain_or_dashed = (i.params[1] == 0 or i.params[1] == 1) and i.params[2] == 0;
        if (i.params[0] != 0 or i.color[3] != 0 or (!plain_or_dashed and !conic)) return null;
    }
    var radius: f32 = 0;
    var width: f32 = 0;
    for (0..4) |j| {
        radius = @max(radius, @abs(i.inner[j]), @abs(i.radii[j]));
        if (!shadow) width = @max(width, @abs(i.uv[j]));
    }
    return width + radius;
}
fn instanceTransparentCenter(i: *align(1) const Instance, shadow: bool) ?Scissor {
    if (i.transform0[3] != 0) return null;
    const q = if (shadow) i.uv else i.rect;
    const pad = (transparentInset(i, shadow) orelse return null) + 2;
    if (q[2] <= 2 * pad or q[3] <= 2 * pad) return null;
    return .{
        .left = @intFromFloat(@ceil(q[0] + pad)),
        .top = @intFromFloat(@ceil(q[1] + pad)),
        .right = @intFromFloat(@floor(q[0] + q[2] - pad)),
        .bottom = @intFromFloat(@floor(q[1] + q[3] - pad)),
    };
}

// The cutout of an outer shadow, and the unfilled center of an outline (including
// stacked concentric conic marquee rings), contribute zero under source-over.
pub fn transparentCenter(list: *const DrawList, b: *const DrawBatch) ?Scissor {
    if (b.count == 0 or b.effect_id != 0 or (b.flags & ~@as(u32, 1 | fast_ui_batch | fast_grad_batch | fast_shadow_batch)) != 0 or (b.classes != 8 and b.classes != 4)) return null;
    const shadow = b.classes == 8;
    const instances = @as([*]align(1) const Instance, @ptrCast(list.instances.?));
    var common = instanceTransparentCenter(&instances[b.start], shadow) orelse return null;
    for (1..b.count) |offset| {
        const next = instanceTransparentCenter(&instances[b.start + offset], shadow) orelse return null;
        common = common.intersect(next);
        if (common.empty()) return null;
    }
    return common;
}
pub fn isScrollBatch(scroll_handle: u64, list: *const DrawList, b: *const DrawBatch) bool {
    if (b.image == 0 or b.image != scroll_handle or b.classes != 64 or
        b.clip_mask != 0 or (b.flags & ~@as(u32, 4)) != 0 or b.effect_id != 0 or
        b.count == 0 or b.count > 2 or b.start > list.instance_count or b.count > list.instance_count - b.start) return false;
    // Ancestor rectangles are enforced by the scissor. Rounded clips still
    // need the normal image pipeline's analytic coverage or mask.
    const instances: [*]align(1) const Instance = @ptrCast(list.instances.?);
    for (instances[b.start..][0..b.count]) |i| {
        if (i.transform1[3] != 3 or i.transform0[3] != 0) return false;
    }
    return true;
}

test "glass optics stay in points across scales and follow the effective blur tier" {
    const t = std.testing;
    for ([_]f32{ 1, 1.5, 2 }) |scale| {
        var raw = std.mem.zeroes(Instance);
        raw.rect = .{ 0, 0, 180 * scale, 80 * scale };
        raw.radii = @splat(-14 * scale);
        raw.inner = .{ 20 * scale, 36 * scale, 0, 0 };
        raw.border = .{ 0, 1, 1, 0.28 };
        raw.grad[0] = scale;
        var bk = std.mem.zeroes(Backdrop);
        bk.down.down = 2;
        bk.blur_h.sigma = 2 * scale;
        var clear = raw;
        clear.resolveGlass(&bk);
        try t.expectApproxEqAbs(14 * scale, clear.inner[0], 0.001);
        try t.expectApproxEqAbs(14 * 1.72 * scale, clear.inner[1], 0.001);
        try t.expectApproxEqAbs(0.98 * scale, clear.inner[1] * clear.border[3], 0.001);
        try t.expectEqual(@as(f32, 0), clear.grad[1]);

        bk.has_blur = 1;
        raw.color[3] = 0.5;
        var frosted = raw;
        frosted.resolveGlass(&bk);
        try t.expectApproxEqAbs(14 * 1.8 * 0.85 * scale, frosted.inner[1], 0.001);
        try t.expectEqual(@as(f32, 0), frosted.border[3]);
        try t.expectEqual(@as(f32, 0.62), frosted.grad[1]);

        bk.blur_h.sigma = 0.375 * scale;
        var partial = raw;
        partial.resolveGlass(&bk);
        try t.expect(partial.grad[1] > 0 and partial.grad[1] < frosted.grad[1]);
        try t.expect(partial.border[3] > 0 and partial.border[3] < clear.border[3]);
    }
}
