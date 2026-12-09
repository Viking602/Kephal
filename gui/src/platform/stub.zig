const std = @import("std");
const ui = @import("mod.zig");

pub const Window = struct {
    dpi: u32 = 96,
    frequency: i64 = 1_000_000_000,
    refresh_hz: u32 = 60,
    title_height: i32 = 48,
    caption_buttons_width: i32 = 138,
    caption_exclusions: []const @import("core").geometry.Rect = &.{},
    modal: bool = false,
    timer_fired: bool = false,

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
    pub fn scheduleWakeAfterMs(_: *Window, _: u32) void {}
    pub fn takeTimerFired(self: *Window) bool {
        const fired = self.timer_fired;
        self.timer_fired = false;
        return fired;
    }
    pub fn pump(_: *Window) void {}
    pub fn wait(_: *Window, _: bool) bool {
        return false;
    }
    pub fn waitRate(_: *Window, _: bool, _: u32) bool {
        return false;
    }
    pub fn monitorRefreshRate(_: *const Window) u32 {
        return 60;
    }
    pub fn setCursor(_: *Window, _: ui.Cursor) void {}
    pub fn setImeCaretRect(_: *Window, _: i32, _: i32, _: i32) void {}
    pub fn clipboardRead(_: *Window, _: std.mem.Allocator) ![]u8 {
        return error.UnsupportedPlatform;
    }
    pub fn clipboardWrite(_: *Window, _: []const u8) !void {
        return error.UnsupportedPlatform;
    }
    pub fn postWake(_: *const Window) void {}
};
