const std = @import("std");
pub const Point = struct { x: i32, y: i32 };
pub const Size = struct { w: u32, h: u32 };
pub const Button = enum { left, right, middle, x1, x2 };
pub const Pointer = struct { at: Point, button: Button };
pub const Cursor = enum { arrow, hand, ibeam, resize_ns, resize_ew, resize_nwse, resize_nesw };
pub const Key = struct { code: u32, scan: u8, extended: bool, repeated: bool, shift: bool, ctrl: bool, alt: bool };
// Text and dropped paths are UTF-8 borrowed for the duration of the callback.
// All editing indices, including the IME caret, are UTF-8 byte offsets.
pub const Event = union(enum) { pointer_move: Point, pointer_down: Pointer, pointer_up: Pointer, pointer_leave, scroll: struct { at: Point, dx: f32, dy: f32 }, key_down: Key, key_up: Key, text_input: []const u8, ime_composition: struct { text: []const u8, caret: usize }, ime_commit: []const u8, ime_end, resize: Size, dpi_change: u32, focus_change: bool, file_drop: []const []const u8, close_requested, wake };
pub const Handler = *const fn (*anyopaque, Event) void;
pub const CaptionAction = enum { minimize, maximize, close };
pub const Window = if (@import("builtin").os.tag == .windows) @import("platform_win32.zig").Window else struct {
    dpi: u32 = 96,
    frequency: i64 = 1,
    refresh_hz: u32 = 60,
    title_height: i32 = 48,
    caption_buttons_width: i32 = 138,
    pub fn size(_: *@This()) Size {
        return .{ .w = 0, .h = 0 };
    }
    pub fn resize(_: *@This(), _: u32, _: u32) void {}
    pub fn caption(_: *@This(), _: CaptionAction) void {}
    pub fn pump(_: *@This()) void {}
    pub fn wait(_: *@This(), _: bool) bool {
        return false;
    }
    pub fn monitorRefreshRate(_: *@This()) u32 {
        return 60;
    }
    pub fn setCursor(_: *@This(), _: Cursor) void {}
    pub fn setImeCaretRect(_: *@This(), _: i32, _: i32, _: i32) void {}
    pub fn clipboardRead(_: *@This(), _: std.mem.Allocator) ![]u8 {
        return error.UnsupportedPlatform;
    }
    pub fn clipboardWrite(_: *@This(), _: []const u8) !void {
        return error.UnsupportedPlatform;
    }
    pub fn open(_: *@This(), _: *anyopaque, _: Handler, _: bool) !void {
        return error.UnsupportedPlatform;
    }
    pub fn postWake(_: *@This()) void {}
    pub fn close(_: *@This()) void {}
};
pub fn phaseDelay(now: i64, vblank: i64, period: i64) i64 {
    if (period <= 0) return 1;
    return period - @mod(now - vblank, period);
}
pub fn pixels(dip: i32, dpi: u32) i32 {
    return @intCast(@divTrunc(@as(i64, dip) * dpi + 48, 96));
}
pub const Hit = enum(i32) { client = 1, caption = 2, left = 10, right = 11, top = 12, top_left = 13, top_right = 14, bottom = 15, bottom_left = 16, bottom_right = 17 };
pub fn hitTest(p: Point, w: i32, h: i32, dpi: u32, maximized: bool, title: i32, buttons: i32) Hit {
    const b = pixels(7, dpi);
    if (!maximized) {
        const l = p.x < b;
        const r = p.x >= w - b;
        if (p.y < b) return if (l) .top_left else if (r) .top_right else .top;
        if (p.y >= h - b) return if (l) .bottom_left else if (r) .bottom_right else .bottom;
        if (l) return .left;
        if (r) return .right;
    }
    return if (p.y < pixels(title, dpi) and p.x < w - pixels(buttons, dpi)) .caption else .client;
}
test "VBlank modulo phase, scaled titlebar exclusions and resize corners" {
    try std.testing.expectEqual(@as(i64, 3), phaseDelay(107, 80, 10));
    try std.testing.expectEqual(@as(i64, 2), phaseDelay(98, 100, 10));
    try std.testing.expectEqual(@as(i32, 72), pixels(48, 144));
    try std.testing.expectEqual(Hit.bottom_right, hitTest(.{ .x = 797, .y = 599 }, 800, 600, 144, false, 44, 132));
    try std.testing.expectEqual(Hit.caption, hitTest(.{ .x = 350, .y = 30 }, 800, 600, 144, true, 44, 132));
    try std.testing.expectEqual(Hit.client, hitTest(.{ .x = 700, .y = 30 }, 800, 600, 144, true, 44, 132));
}
