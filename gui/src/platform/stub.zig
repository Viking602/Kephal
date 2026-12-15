const std = @import("std");
const ui = @import("mod.zig");

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

pub fn now() i64 {
    return @intCast(std.Io.Clock.awake.now(io()).nanoseconds);
}

pub const Window = struct {
    frame_start: i64 = 0,
    wake_deadline: ?i64 = null,
    wake_event: std.Io.Event = .unset,
    dpi: u32 = 96,
    frequency: i64 = 1_000_000_000,
    refresh_hz: u32 = 60,
    title_height: i32 = 48,
    caption_buttons_width: i32 = 138,
    caption_exclusions: []const @import("core").geometry.Rect = &.{},
    modal: bool = false,
    timer_fired: bool = false,

    pub fn openConfigured(self: *Window, ctx: *anyopaque, cb: ui.Handler, smoke: bool, _: ui.InitialWindow) !void {
        return self.open(ctx, cb, smoke);
    }
    pub fn open(_: *Window, _: *anyopaque, _: ui.Handler, _: bool) !void {
        return error.UnsupportedPlatform;
    }
    pub fn close(_: *Window) void {}
    pub fn size(_: *const Window) ui.Size {
        return .{ .w = 0, .h = 0 };
    }
    pub fn surface(_: *Window) @import("zui").Surface {
        return .{ .display = @ptrFromInt(1), .window = @ptrFromInt(1) };
    }
    pub fn resize(_: *Window, _: u32, _: u32) void {}
    pub fn caption(_: *Window, _: ui.CaptionAction) void {}
    pub fn bringToFront(_: *Window) void {}
    pub fn titlebarInsets(_: *const Window) ui.TitlebarInsets {
        return .{};
    }
    pub fn isMinimized(_: *const Window) bool {
        return false;
    }
    pub fn isMaximized(_: *const Window) bool {
        return false;
    }
    pub fn bounds(_: *const Window) ?ui.Bounds {
        return null;
    }
    pub fn setPosition(_: *Window, _: i32, _: i32) void {}
    pub fn inLiveResize(_: *const Window) bool {
        return false;
    }
    pub fn setBackgroundDark(_: *Window, _: bool) void {}
    pub fn setAppIcon(_: *Window, _: []const u8, _: u32, _: u32) void {}
    pub fn needsInitialPresent(_: *const Window) bool {
        return false;
    }
    pub fn drawable(_: *const Window) bool {
        return false;
    }
    pub fn focused(_: *const Window) bool {
        return false;
    }
    pub fn takeAppearanceChanged(_: *Window) bool {
        return false;
    }
    pub fn hasSurfaceInvalidated(_: *const Window) bool {
        return false;
    }
    pub fn takeSurfaceInvalidated(_: *Window) bool {
        return false;
    }
    pub fn refreshRate(self: *const Window) u32 {
        return self.refresh_hz;
    }
    pub fn beginFrame(self: *Window, ts: i64) void {
        self.frame_start = ts;
    }
    fn scheduleWakeAt(self: *Window, at: i64) void {
        self.wake_deadline = @min(self.wake_deadline orelse at, at);
    }
    pub fn scheduleFrameWake(self: *Window, delay_sec: f64) void {
        const start = if (self.frame_start == 0) now() else self.frame_start;
        self.scheduleWakeAt(start +| ui.wakeTicks(delay_sec, self.frequency));
    }
    pub fn cancelWake(self: *Window) void {
        self.wake_deadline = null;
        self.timer_fired = false;
    }
    pub fn scheduleWakeAfterMs(self: *Window, delay_ms: u32) void {
        self.scheduleWakeAt(now() + @as(i64, delay_ms) * std.time.ns_per_ms);
    }
    pub fn takeTimerFired(self: *Window) bool {
        const fired = self.timer_fired;
        self.timer_fired = false;
        return fired;
    }
    pub fn pump(self: *Window) void {
        if (self.wake_deadline) |at| if (now() >= at) {
            self.wake_deadline = null;
            self.timer_fired = true;
        };
        self.wake_event.reset();
    }
    pub fn wait(self: *Window, animate: bool) bool {
        return self.waitRate(animate, 0);
    }
    pub fn waitRange(self: *Window, range: ui.FrameRateRange) bool {
        return self.waitRate(!range.isIdle(), range.preferred);
    }
    pub fn lowPowerMode(_: *const Window) bool {
        return false;
    }
    pub fn waitRate(self: *Window, animate: bool, max_hz: u32) bool {
        const due = self.frame_start + ui.framePeriod(self.frequency, self.refresh_hz, max_hz);
        var deadline = self.wake_deadline;
        if (animate) deadline = @min(deadline orelse due, due);
        const timeout: std.Io.Timeout = if (deadline) |at|
            .{ .deadline = .{ .raw = .fromNanoseconds(at), .clock = .awake } }
        else
            .none;
        self.wake_event.waitTimeout(io(), timeout) catch {};
        return animate and now() >= due;
    }
    pub fn monitorRefreshRate(self: *const Window) u32 {
        return self.refreshRate();
    }
    pub fn setCursor(_: *Window, _: ui.Cursor) void {}
    pub fn setImeCaretRect(_: *Window, _: i32, _: i32, _: i32) void {}
    pub fn clipboardRead(_: *Window, _: std.mem.Allocator) ![]u8 {
        return error.UnsupportedPlatform;
    }
    pub fn clipboardWrite(_: *Window, _: []const u8) !void {
        return error.UnsupportedPlatform;
    }
    pub fn postWake(self: *const Window) void {
        @constCast(&self.wake_event).set(io());
    }
};
