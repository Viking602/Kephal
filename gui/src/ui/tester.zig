//! Deterministic offscreen host. Bind a view and render once to publish its
//! hit tree. Input methods queue events in order. frame() delivers them, and
//! advance(ms) advances the clock and renders exactly one frame.
const std = @import("std");
const core = @import("core");
const w = @import("widgets.zig");
const draw = @import("scene.zig");
pub const FrameStats = draw.vk.FrameStats;
pub const Tester = struct {
    a: std.mem.Allocator,
    ctx: *w.UiContext,
    width: u32,
    height: u32,
    scale: f32 = 1,
    clock: core.motion.TestClock = .{},
    view: ?w.View = null,
    mode: draw.Mode = .unchanged,
    stats: FrameStats = std.mem.zeroes(FrameStats),
    // Keep the test clock separate from the renderer's raw GPU statistics.
    frame_ns: u64 = 0,
    clipboard: std.ArrayList(u8) = .empty,
    pub fn init(a: std.mem.Allocator, width: u32, height: u32, use_vulkan_gpu: bool) !*Tester {
        if (width == 0 or height == 0) return error.InvalidViewport;
        const t = try a.create(Tester);
        errdefer a.destroy(t);
        const gpu = if (use_vulkan_gpu) try draw.vk.Renderer.open(null, width, height, 1) else null;
        errdefer if (gpu) |r| r.close();
        t.* = .{ .a = a, .ctx = try w.UiContext.init(a, gpu), .width = width, .height = height };
        t.ctx.clipboard = .{ .context = t, .read = readClipboard, .write = writeClipboard };
        return t;
    }
    fn readClipboard(ptr: *anyopaque, a: std.mem.Allocator) ![]u8 {
        const t: *Tester = @ptrCast(@alignCast(ptr));
        return a.dupe(u8, t.clipboard.items);
    }
    fn writeClipboard(ptr: *anyopaque, s: []const u8) !void {
        const t: *Tester = @ptrCast(@alignCast(ptr));
        try t.clipboard.ensureTotalCapacity(t.a, s.len);
        t.clipboard.clearRetainingCapacity();
        t.clipboard.appendSliceAssumeCapacity(s);
    }
    pub fn deinit(t: *Tester) void {
        const gpu = t.ctx.renderer;
        t.ctx.deinit();
        if (gpu) |r| r.close();
        t.clipboard.deinit(t.a);
        t.a.destroy(t);
    }
    /// Accepts void or fallible views. Their optional state is ctx.user_data.
    pub fn setView(t: *Tester, comptime view: anytype, data: ?*anyopaque) void {
        t.view = w.viewFn(view);
        t.ctx.user_data = data;
        t.ctx.requestFrame();
    }
    pub fn frame(t: *Tester) !void {
        const view = t.view orelse return error.MissingView;
        const timer = draw.vk.FrameTimer.start();
        t.mode = try t.ctx.paintFrame(t.width, t.height, t.scale, t.clock.now(), view, false);
        t.frame_ns = 0;
        t.stats = std.mem.zeroes(FrameStats);
        t.stats.mode = @backingInt(t.mode);
        if (t.ctx.renderer) |r| {
            t.stats.adapter_name = r.stats.adapter_name;
            if (t.mode != .unchanged) {
                t.frame_ns = if (@import("builtin").os.tag == .macos) try timer.finish(r) else r.gpuTime(true);
                t.stats = r.stats;
            }
        }
    }
    pub fn advance(t: *Tester, ms: f64) !void {
        _ = t.clock.advance(ms / 1000);
        try t.frame();
    }
    pub fn moveMouse(t: *Tester, x: f32, y: f32) !void {
        try t.ctx.feed(.{ .move = .{ .x = x, .y = y } });
    }
    pub fn mouseDown(t: *Tester, x: f32, y: f32) !void {
        try t.ctx.feed(.{ .down = .{ .x = x, .y = y } });
    }
    pub fn mouseUp(t: *Tester, x: f32, y: f32) !void {
        try t.ctx.feed(.{ .up = .{ .x = x, .y = y } });
    }
    pub fn click(t: *Tester, x: f32, y: f32) !void {
        try t.mouseDown(x, y);
        try t.mouseUp(x, y);
    }
    pub fn wheel(t: *Tester, x: f32, y: f32, dy: f32) !void {
        try t.ctx.feed(.{ .scroll = .{ .at = .{ .x = x, .y = y }, .dy = dy } });
    }
    pub fn trackpad(t: *Tester, x: f32, y: f32, dy: f32) !void {
        try t.ctx.feed(.{ .scroll = .{ .at = .{ .x = x, .y = y }, .dy = dy, .source = .trackpad } });
    }
    pub fn endTrackpad(t: *Tester, momentum: bool) !void {
        try t.ctx.feed(.{ .end_trackpad = momentum });
    }
    pub fn keyDown(t: *Tester, key: w.Key, mods: w.Mods) !void {
        try t.ctx.feed(.{ .key = .{ .code = key, .mods = mods } });
    }
    pub fn textInput(t: *Tester, utf8: []const u8) !void {
        try t.ctx.feed(.{ .text = utf8 });
    }
    pub fn imeUpdate(t: *Tester, preedit: []const u8, caret: usize) !void {
        try t.ctx.feed(.{ .preedit = .{ .bytes = preedit, .caret = caret } });
    }
    pub fn imeCommit(t: *Tester, utf8: []const u8) !void {
        try t.ctx.feed(.{ .commit = utf8 });
    }
    pub fn frameRequested(t: *const Tester) bool {
        return t.ctx.needsFrame();
    }
    pub fn hitIdAt(t: *const Tester, x: f32, y: f32) ?u64 {
        return t.ctx.hitIdAt(x, y);
    }
    pub fn lastStats(t: *const Tester) FrameStats {
        return t.stats;
    }
    /// The caller owns width * height * 4 bytes, top-left origin, BGRA8.
    pub fn readbackBGRA(t: *Tester, a: std.mem.Allocator) ![]u8 {
        const r = t.ctx.renderer orelse return error.GpuDisabled;
        const stride = @as(usize, t.width) * 4;
        const pixels = try a.alloc(u8, stride * t.height);
        errdefer a.free(pixels);
        try r.readback(pixels, stride);
        return pixels;
    }
};
