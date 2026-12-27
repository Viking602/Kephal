//! Translate a bounded set of keyboard and pointer actions to Chromium events.
//! No desktop input, clipboard access, persistent pressed keys or replay.
const std = @import("std");
const builtin = @import("builtin");
const S = []const u8;
const Page = @import("automation.zig").Page;
const Point = @import("automation.zig").Point;

pub const Key = struct {
    key: S,
    code: S,
    vk: u16,
    modifiers: u8 = 0,
    text: S = "",
};

pub const primary: u8 = if (builtin.os.tag == .macos) 4 else 2;
const named = [_]struct { S, u16 }{
    .{ "Enter", 13 },     .{ "Escape", 27 },    .{ "Tab", 9 },      .{ "Backspace", 8 },
    .{ "Delete", 46 },    .{ "Home", 36 },      .{ "End", 35 },     .{ "PageUp", 33 },
    .{ "PageDown", 34 },  .{ "ArrowLeft", 37 }, .{ "ArrowUp", 38 }, .{ "ArrowRight", 39 },
    .{ "ArrowDown", 40 }, .{ "Insert", 45 },
};

pub fn parse(a: std.mem.Allocator, chord: S) !Key {
    if (std.mem.eql(u8, chord, "+")) return .{ .key = "+", .code = "Equal", .vk = 187, .modifiers = 8, .text = "+" };
    var mods: u8 = 0;
    var parts = std.mem.splitScalar(u8, chord, '+');
    var value = parts.next() orelse return error.InvalidKey;
    while (parts.next()) |next| {
        const bit: u8 = if (std.ascii.eqlIgnoreCase(value, "Alt")) 1 else if (std.ascii.eqlIgnoreCase(value, "Control") or std.ascii.eqlIgnoreCase(value, "Ctrl")) 2 else if (std.ascii.eqlIgnoreCase(value, "Meta") or std.ascii.eqlIgnoreCase(value, "Cmd")) 4 else if (std.ascii.eqlIgnoreCase(value, "Shift")) 8 else if (std.ascii.eqlIgnoreCase(value, "ControlOrMeta")) primary else return error.InvalidKey;
        if ((mods & bit) != 0) return error.InvalidKey;
        mods |= bit;
        value = next;
    }
    if (std.ascii.eqlIgnoreCase(value, "Space") or std.mem.eql(u8, value, " "))
        return .{ .key = " ", .code = "Space", .vk = 32, .text = if (mods & 7 == 0) " " else "", .modifiers = mods };
    if ((std.ascii.eqlIgnoreCase(value, "Insert") and mods & 14 != 0) or
        (std.ascii.eqlIgnoreCase(value, "Delete") and mods & 8 != 0)) return error.ClipboardShortcut;
    for (named) |item| {
        if (std.ascii.eqlIgnoreCase(value, item[0]))
            return .{ .key = item[0], .code = item[0], .vk = item[1], .modifiers = mods, .text = if (item[1] == 13 and mods & 7 == 0) "\r" else "" };
    }
    if (value.len >= 2 and value.len <= 3 and std.ascii.toUpper(value[0]) == 'F') {
        const index = std.fmt.parseInt(u16, value[1..], 10) catch return error.InvalidKey;
        if (index == 0 or index > 12) return error.InvalidKey;
        const key = try std.fmt.allocPrint(a, "F{d}", .{index});
        return .{ .key = key, .code = key, .vk = 111 + index, .modifiers = mods };
    }
    if (value.len != 1) return error.InvalidKey;
    var c = value[0];
    if (std.ascii.isAlphabetic(c)) {
        const upper = std.ascii.toUpper(c);
        // Clipboard exchange must never be an implicit browser side effect.
        if (mods & 6 != 0 and (upper == 'C' or upper == 'V' or upper == 'X')) return error.ClipboardShortcut;
        const key = try a.dupe(u8, &.{if (mods & 8 != 0) upper else std.ascii.toLower(c)});
        return .{ .key = key, .code = try std.fmt.allocPrint(a, "Key{c}", .{upper}), .vk = upper, .modifiers = mods, .text = if (mods & 7 == 0) key else "" };
    }
    // A literal shifted symbol and its Shift+base spelling produce the same
    // US physical key, text and virtual key code. Keep the modifier on keyUp.
    const bases = "1234567890-=,./;'[]\\" ++ &[_]u8{96};
    const shifted = "!@#$%^&*()_+<>?:\"{}|~";
    comptime std.debug.assert(bases.len == shifted.len);
    var printable = value;
    if (std.mem.indexOfScalar(u8, shifted, c)) |idx| {
        c = bases[idx];
        mods |= 8;
    } else if (mods & 8 != 0) {
        if (std.mem.indexOfScalar(u8, bases, c)) |idx| printable = shifted[idx .. idx + 1];
    }
    if (std.ascii.isDigit(c)) {
        return .{ .key = printable, .code = try std.fmt.allocPrint(a, "Digit{c}", .{c}), .vk = c, .modifiers = mods, .text = if (mods & 7 == 0) printable else "" };
    }
    const symbols = [_]struct { u8, S, u16 }{
        .{ '-', "Minus", 189 },      .{ '=', "Equal", 187 },       .{ ',', "Comma", 188 },
        .{ '.', "Period", 190 },     .{ '/', "Slash", 191 },       .{ ';', "Semicolon", 186 },
        .{ '\'', "Quote", 222 },     .{ '[', "BracketLeft", 219 }, .{ ']', "BracketRight", 221 },
        .{ '\\', "Backslash", 220 }, .{ 96, "Backquote", 192 },
    };
    for (symbols) |k| if (k[0] == c)
        return .{ .key = printable, .code = k[1], .vk = k[2], .text = if (mods & 7 == 0) printable else "", .modifiers = mods };
    return error.InvalidKey;
}

test "browser key-driven typing preserves every printable ASCII literal without shortcuts" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    for (32..127) |byte| {
        const c: u8 = @intCast(byte);
        const k = try literal(arena.allocator(), c);
        try t.expectEqualStrings(&.{c}, k.key);
        try t.expectEqualStrings(&.{c}, k.text);
        try t.expect(k.modifiers == 0 or k.modifiers == 8);
    }
    try t.expectError(error.InvalidKey, literal(arena.allocator(), '\n'));
    try t.expectError(error.InvalidKey, literal(arena.allocator(), 127));
}

/// A literal is data, never a shortcut. The chord parser normalizes bare
/// letters to lower case and treats '+' as a separator.
pub fn literal(a: std.mem.Allocator, c: u8) !Key {
    if (!std.ascii.isPrint(c)) return error.InvalidKey;
    if (c == '+') return parse(a, "Shift+=");
    const s = try a.dupe(u8, &.{c});
    if (std.ascii.isUpper(c)) {
        var key = try parse(a, s);
        key.modifiers = 8;
        key.key = s;
        key.text = s;
        return key;
    }
    return parse(a, s);
}

pub fn press(page: Page, key: Key) !void {
    const select_all = key.modifiers == primary and key.vk == 'A';
    const commands: ?[]const S = if (select_all) &.{"selectAll"} else null;
    page.call(void, "Input.dispatchKeyEvent", .{
        .type = @as(S, if (key.text.len == 0) "rawKeyDown" else "keyDown"),
        .key = key.key,
        .code = key.code,
        .windowsVirtualKeyCode = key.vk,
        .modifiers = key.modifiers,
        .text = key.text,
        .commands = commands,
    }) catch |err| return if (err == error.DialogOpen) error.DialogOpen else error.ActionOutcomeUnknown;
    page.call(void, "Input.dispatchKeyEvent", .{
        .type = "keyUp",
        .key = key.key,
        .code = key.code,
        .windowsVirtualKeyCode = key.vk,
        .modifiers = key.modifiers,
    }) catch |err| return if (err == error.DialogOpen) error.DialogOpen else error.ActionOutcomeUnknown;
}

pub fn move(page: Page, p: Point, pressed: bool) !void {
    try page.call(void, "Input.dispatchMouseEvent", .{
        .type = "mouseMoved",
        .x = p.x,
        .y = p.y,
        .button = @as(S, if (pressed) "left" else "none"),
        .buttons = @as(u8, if (pressed) 1 else 0),
    });
}

pub fn button(page: Page, p: Point, down: bool, count: u8, kind: S) !void {
    return buttonWithModifiers(page, p, down, count, kind, 0);
}

pub fn buttonWithModifiers(page: Page, p: Point, down: bool, count: u8, kind: S, modifiers: u8) !void {
    const mask: u8 = if (std.mem.eql(u8, kind, "right")) 2 else if (std.mem.eql(u8, kind, "middle")) 4 else 1;
    page.call(void, "Input.dispatchMouseEvent", .{
        .type = @as(S, if (down) "mousePressed" else "mouseReleased"),
        .x = p.x,
        .y = p.y,
        .button = kind,
        .modifiers = modifiers,
        .buttons = if (down) mask else 0,
        .clickCount = count,
    }) catch |err| return if (err == error.DialogOpen) error.DialogOpen else error.ActionOutcomeUnknown;
}

pub fn wheel(page: Page, p: Point, dx: f64, dy: f64) !void {
    try move(page, p, false);
    page.call(void, "Input.dispatchMouseEvent", .{
        .type = "mouseWheel",
        .x = p.x,
        .y = p.y,
        .deltaX = dx,
        .deltaY = dy,
    }) catch |err| return if (err == error.DialogOpen) error.DialogOpen else error.ActionOutcomeUnknown;
}

pub fn drag(page: Page, from: Point, to: Point, steps: u8) !void {
    try move(page, from, false);
    try button(page, from, true, 1, "left");
    var last = from;
    for (1..@as(usize, steps) + 1) |i| {
        const t = @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(steps));
        const next: Point = .{ .x = from.x + (to.x - from.x) * t, .y = from.y + (to.y - from.y) * t };
        move(page, next, true) catch |err| {
            if (err == error.DialogOpen) return error.DialogOpen;
            // Best effort release only. Never restart a partially delivered drag.
            button(page, last, false, 1, "left") catch {};
            return error.ActionOutcomeUnknown;
        };
        last = next;
        std.Io.Threaded.global_single_threaded.io().sleep(.fromMilliseconds(8), .awake) catch {};
    }
    try button(page, to, false, 1, "left");
}

test "browser shortcuts map to Chromium key codes without accessing the host clipboard" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const select = try parse(a, "ControlOrMeta+A");
    try std.testing.expectEqual(primary, select.modifiers);
    try std.testing.expectEqualStrings("KeyA", select.code);
    try std.testing.expectEqualStrings("", select.text);
    try std.testing.expectEqualStrings("ArrowRight", (try parse(a, "arrowright")).key);
    try std.testing.expectEqualStrings("A", (try parse(a, "Shift+a")).text);
    try std.testing.expectEqualStrings("(", (try parse(a, "Shift+9")).text);
    try std.testing.expectEqualStrings("Digit9", (try parse(a, "(")).code);
    try std.testing.expectEqualStrings("Equal", (try parse(a, "+")).code);
    try std.testing.expectEqualStrings("F2", (try parse(a, "F2")).key);
    try std.testing.expectError(error.InvalidKey, parse(a, "Control++"));
    try std.testing.expectError(error.InvalidKey, parse(a, "Ctrl+Ctrl+X"));
    for ([_]S{ "Meta+V", "Ctrl+Insert", "Shift+Insert", "Shift+Delete" }) |chord|
        try std.testing.expectError(error.ClipboardShortcut, parse(a, chord));
}
