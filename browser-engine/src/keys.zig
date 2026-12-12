//! Cross-platform DOM / Windows VK / macOS virtual key / Linux XKB / USB HID key tables
//! for CEF 158 `SendKeyboardEvent` and legacy `SendKeyEvent`.
const std = @import("std");
const builtin = @import("builtin");

pub const KeySpec = struct {
    key: []const u8 = "",
    code: []const u8 = "",
    vk: i32 = 0,
    mac: i32 = 0,
    char: u16 = 0,
    usb: u16 = 0,
    dom_key: u32 = 0,
};

pub fn lookupNamed(name: []const u8) ?KeySpec {
    const Entry = struct { name: []const u8, spec: KeySpec };
    const table = [_]Entry{
        .{ .name = "Enter", .spec = .{ .key = "Enter", .code = "Enter", .vk = 0x0D, .mac = 36, .char = '\r', .usb = 0x28, .dom_key = 0x40000D } },
        .{ .name = "Backspace", .spec = .{ .key = "Backspace", .code = "Backspace", .vk = 0x08, .mac = 51, .usb = 0x2A, .dom_key = 0x400008 } },
        .{ .name = "Delete", .spec = .{ .key = "Delete", .code = "Delete", .vk = 0x2E, .mac = 117, .usb = 0x4C, .dom_key = 0x40007F } },
        .{ .name = "Tab", .spec = .{ .key = "Tab", .code = "Tab", .vk = 0x09, .mac = 48, .usb = 0x2B, .dom_key = 0x400009 } },
        .{ .name = "Escape", .spec = .{ .key = "Escape", .code = "Escape", .vk = 0x1B, .mac = 53, .usb = 0x29, .dom_key = 0x40001B } },
        .{ .name = "Space", .spec = .{ .key = " ", .code = "Space", .vk = 0x20, .mac = 49, .char = ' ', .usb = 0x2C, .dom_key = (1 << 22) | ' ' } },
        .{ .name = "ArrowLeft", .spec = .{ .key = "ArrowLeft", .code = "ArrowLeft", .vk = 0x25, .mac = 123, .usb = 0x50, .dom_key = 0x200302 } },
        .{ .name = "ArrowRight", .spec = .{ .key = "ArrowRight", .code = "ArrowRight", .vk = 0x27, .mac = 124, .usb = 0x4F, .dom_key = 0x200303 } },
        .{ .name = "ArrowUp", .spec = .{ .key = "ArrowUp", .code = "ArrowUp", .vk = 0x26, .mac = 126, .usb = 0x52, .dom_key = 0x200304 } },
        .{ .name = "ArrowDown", .spec = .{ .key = "ArrowDown", .code = "ArrowDown", .vk = 0x28, .mac = 125, .usb = 0x51, .dom_key = 0x200301 } },
        .{ .name = "Home", .spec = .{ .key = "Home", .code = "Home", .vk = 0x24, .mac = 115, .usb = 0x4A, .dom_key = 0x200306 } },
        .{ .name = "End", .spec = .{ .key = "End", .code = "End", .vk = 0x23, .mac = 119, .usb = 0x4D, .dom_key = 0x200305 } },
        .{ .name = "PageUp", .spec = .{ .key = "PageUp", .code = "PageUp", .vk = 0x21, .mac = 116, .usb = 0x4B, .dom_key = 0x200308 } },
        .{ .name = "PageDown", .spec = .{ .key = "PageDown", .code = "PageDown", .vk = 0x22, .mac = 121, .usb = 0x4E, .dom_key = 0x200307 } },
        .{ .name = "Insert", .spec = .{ .key = "Insert", .code = "Insert", .vk = 0x2D, .mac = 114, .usb = 0x49, .dom_key = 0x200207 } },
        .{ .name = "F1", .spec = .{ .key = "F1", .code = "F1", .vk = 0x70, .mac = 122, .usb = 0x3A, .dom_key = 0x200801 } },
        .{ .name = "F2", .spec = .{ .key = "F2", .code = "F2", .vk = 0x71, .mac = 120, .usb = 0x3B, .dom_key = 0x200802 } },
        .{ .name = "F3", .spec = .{ .key = "F3", .code = "F3", .vk = 0x72, .mac = 99, .usb = 0x3C, .dom_key = 0x200803 } },
        .{ .name = "F4", .spec = .{ .key = "F4", .code = "F4", .vk = 0x73, .mac = 118, .usb = 0x3D, .dom_key = 0x200804 } },
        .{ .name = "F5", .spec = .{ .key = "F5", .code = "F5", .vk = 0x74, .mac = 96, .usb = 0x3E, .dom_key = 0x200805 } },
        .{ .name = "F6", .spec = .{ .key = "F6", .code = "F6", .vk = 0x75, .mac = 97, .usb = 0x3F, .dom_key = 0x200806 } },
        .{ .name = "F7", .spec = .{ .key = "F7", .code = "F7", .vk = 0x76, .mac = 98, .usb = 0x40, .dom_key = 0x200807 } },
        .{ .name = "F8", .spec = .{ .key = "F8", .code = "F8", .vk = 0x77, .mac = 100, .usb = 0x41, .dom_key = 0x200808 } },
        .{ .name = "F9", .spec = .{ .key = "F9", .code = "F9", .vk = 0x78, .mac = 101, .usb = 0x42, .dom_key = 0x200809 } },
        .{ .name = "F10", .spec = .{ .key = "F10", .code = "F10", .vk = 0x79, .mac = 109, .usb = 0x43, .dom_key = 0x20080A } },
        .{ .name = "F11", .spec = .{ .key = "F11", .code = "F11", .vk = 0x7A, .mac = 103, .usb = 0x44, .dom_key = 0x20080B } },
        .{ .name = "F12", .spec = .{ .key = "F12", .code = "F12", .vk = 0x7B, .mac = 111, .usb = 0x45, .dom_key = 0x20080C } },
        .{ .name = "ShiftLeft", .spec = .{ .key = "Shift", .code = "ShiftLeft", .vk = 0xA0, .mac = 56, .usb = 0xE1, .dom_key = 0x20010D } },
        .{ .name = "ShiftRight", .spec = .{ .key = "Shift", .code = "ShiftRight", .vk = 0xA1, .mac = 60, .usb = 0xE5, .dom_key = 0x20010D } },
        .{ .name = "ControlLeft", .spec = .{ .key = "Control", .code = "ControlLeft", .vk = 0xA2, .mac = 59, .usb = 0xE0, .dom_key = 0x200105 } },
        .{ .name = "ControlRight", .spec = .{ .key = "Control", .code = "ControlRight", .vk = 0xA3, .mac = 62, .usb = 0xE4, .dom_key = 0x200105 } },
        .{ .name = "AltLeft", .spec = .{ .key = "Alt", .code = "AltLeft", .vk = 0xA4, .mac = 58, .usb = 0xE2, .dom_key = 0x200102 } },
        .{ .name = "AltRight", .spec = .{ .key = "Alt", .code = "AltRight", .vk = 0xA5, .mac = 61, .usb = 0xE6, .dom_key = 0x200102 } },
        .{ .name = "MetaLeft", .spec = .{ .key = "Meta", .code = "MetaLeft", .vk = 0x5B, .mac = 55, .usb = 0xE3, .dom_key = 0x200109 } },
        .{ .name = "MetaRight", .spec = .{ .key = "Meta", .code = "MetaRight", .vk = 0x5C, .mac = 54, .usb = 0xE7, .dom_key = 0x200109 } },
    };
    for (table) |e| {
        if (std.mem.eql(u8, e.name, name)) return e.spec;
    }
    return null;
}

pub fn asciiUsbCode(cp: u21) u16 {
    if (cp > 0x7F) return 0;
    const ch = std.ascii.toLower(@intCast(cp));
    if (ch >= 'a' and ch <= 'z') return @as(u16, ch - 'a') + 0x04;
    if (ch >= '1' and ch <= '9') return @as(u16, ch - '1') + 0x1E;
    return switch (ch) {
        '0' => 0x27,
        ' ' => 0x2C,
        '-', '_' => 0x2D,
        '=', '+' => 0x2E,
        '[', '{' => 0x2F,
        ']', '}' => 0x30,
        '\\', '|' => 0x31,
        ';', ':' => 0x33,
        '\'', '"' => 0x34,
        '`', '~' => 0x35,
        ',', '<' => 0x36,
        '.', '>' => 0x37,
        '/', '?' => 0x38,
        else => 0,
    };
}

pub fn physicalChar(physical: []const u8, fallback: u21) u21 {
    if (physical.len == 0) return fallback;
    if (physical.len == 1 and asciiUsbCode(physical[0]) != 0) return physical[0];
    if (std.mem.startsWith(u8, physical, "Key") and physical.len == 4) {
        const c = std.ascii.toLower(physical[3]);
        if (c >= 'a' and c <= 'z') return c;
    }
    if (std.mem.startsWith(u8, physical, "Digit") and physical.len == 6) {
        const c = physical[5];
        if (c >= '0' and c <= '9') return c;
    }
    if (std.mem.eql(u8, physical, "Semicolon")) return ';';
    if (std.mem.eql(u8, physical, "Equal")) return '=';
    if (std.mem.eql(u8, physical, "Comma")) return ',';
    if (std.mem.eql(u8, physical, "Minus")) return '-';
    if (std.mem.eql(u8, physical, "Period")) return '.';
    if (std.mem.eql(u8, physical, "Slash")) return '/';
    if (std.mem.eql(u8, physical, "Backquote")) return '`';
    if (std.mem.eql(u8, physical, "BracketLeft")) return '[';
    if (std.mem.eql(u8, physical, "Backslash")) return '\\';
    if (std.mem.eql(u8, physical, "BracketRight")) return ']';
    if (std.mem.eql(u8, physical, "Quote")) return '\'';
    if (std.mem.eql(u8, physical, "Space")) return ' ';
    return fallback;
}

pub fn shiftAscii(cp: u21) u21 {
    if (cp > 0x7F) return cp;
    const ch: u8 = @intCast(cp);
    const unshifted = "1234567890-=[]\\;',./`";
    const shifted = "!@#$%^&*()_+{}|:\"<>?~";
    if (std.mem.indexOfScalar(u8, unshifted, ch)) |idx| return shifted[idx];
    return std.ascii.toUpper(ch);
}

pub fn asciiVk(cp: u21) i32 {
    if (cp >= 'a' and cp <= 'z') return @intCast(cp - 'a' + 'A');
    if ((cp >= 'A' and cp <= 'Z') or (cp >= '0' and cp <= '9')) return @intCast(cp);
    return switch (cp) {
        ' ' => 0x20,
        '-', '_' => 0xBD,
        '=', '+' => 0xBB,
        '[', '{' => 0xDB,
        ']', '}' => 0xDD,
        '\\', '|' => 0xDC,
        ';', ':' => 0xBA,
        '\'', '"' => 0xDE,
        ',', '<' => 0xBC,
        '.', '>' => 0xBE,
        '/', '?' => 0xBF,
        '`', '~' => 0xC0,
        else => @intCast(cp),
    };
}

pub fn macKeyCode(cp: u21) i32 {
    if (cp > 0x7F) return 0;
    return switch (std.ascii.toLower(@intCast(cp))) {
        'a' => 0,
        's' => 1,
        'd' => 2,
        'f' => 3,
        'h' => 4,
        'g' => 5,
        'z' => 6,
        'x' => 7,
        'c' => 8,
        'v' => 9,
        'b' => 11,
        'q' => 12,
        'w' => 13,
        'e' => 14,
        'r' => 15,
        'y' => 16,
        't' => 17,
        '1', '!' => 18,
        '2', '@' => 19,
        '3', '#' => 20,
        '4', '$' => 21,
        '6', '^' => 22,
        '5', '%' => 23,
        '=', '+' => 24,
        '9', '(' => 25,
        '7', '&' => 26,
        '-', '_' => 27,
        '8', '*' => 28,
        '0', ')' => 29,
        ']', '}' => 30,
        'o' => 31,
        'u' => 32,
        '[', '{' => 33,
        'i' => 34,
        'p' => 35,
        'l' => 37,
        'j' => 38,
        '\'', '"' => 39,
        'k' => 40,
        ';', ':' => 41,
        '\\', '|' => 42,
        ',', '<' => 43,
        '/', '?' => 44,
        'n' => 45,
        'm' => 46,
        '.', '>' => 47,
        ' ' => 49,
        '`', '~' => 50,
        else => 0,
    };
}

pub fn linuxXkbCode(vk: i32) i32 {
    const Row = struct { chars: []const u8, base: i32 };
    const rows = [_]Row{
        .{ .chars = "1234567890", .base = 10 },
        .{ .chars = "QWERTYUIOP", .base = 24 },
        .{ .chars = "ASDFGHJKL", .base = 38 },
        .{ .chars = "ZXCVBNM", .base = 52 },
    };
    for (rows) |r| {
        for (r.chars, 0..) |c, idx| {
            if (@as(i32, c) == vk) return r.base + @as(i32, @intCast(idx));
        }
    }
    if (vk >= 0x70 and vk <= 0x79) return 67 + (vk - 0x70);
    return switch (vk) {
        0x1B => 9,
        0xBD => 20,
        0xBB => 21,
        0x08 => 22,
        0x09 => 23,
        0xDB => 34,
        0xDD => 35,
        0x0D => 36,
        0xBA => 47,
        0xDE => 48,
        0xC0 => 49,
        0xDC => 51,
        0xBC => 59,
        0xBE => 60,
        0xBF => 61,
        0x20 => 65,
        0xA0 => 50,
        0xA1 => 62,
        0xA2 => 37,
        0xA3 => 105,
        0xA4 => 64,
        0xA5 => 108,
        0x5B => 133,
        0x5C => 134,
        0x24 => 110,
        0x26 => 111,
        0x21 => 112,
        0x25 => 113,
        0x27 => 114,
        0x23 => 115,
        0x28 => 116,
        0x22 => 117,
        0x2E => 119,
        0x7A => 95,
        0x7B => 96,
        else => 0,
    };
}

const WinKey = if (builtin.os.tag == .windows) struct {
    extern "user32" fn MapVirtualKeyW(uCode: u32, uMapType: u32) callconv(.winapi) u32;
} else struct {};

pub fn nativeKeyCode(vk: i32, mac: i32) i32 {
    if (builtin.os.tag == .macos) return mac;
    if (builtin.os.tag == .linux) return linuxXkbCode(vk);
    if (builtin.os.tag == .windows) {
        const scan = WinKey.MapVirtualKeyW(@intCast(@max(vk, 0)), 4); // MAPVK_VK_TO_VSC_EX
        const ext: u32 = if ((scan & 0xFF00) == 0xE000) (@as(u32, 1) << 24) else 0;
        return @bitCast(((scan & 0xFF) << 16) | ext | 1);
    }
    return 0;
}

test "key table lookups and physical key resolution" {
    const enter = lookupNamed("Enter").?;
    try std.testing.expectEqual(@as(i32, 0x0D), enter.vk);
    try std.testing.expectEqual(@as(u16, 0x28), enter.usb);
    try std.testing.expectEqual(@as(u21, 'a'), physicalChar("KeyA", 'x'));
    try std.testing.expectEqual(@as(u21, '!'), shiftAscii('1'));
    try std.testing.expectEqual(@as(i32, 0), macKeyCode('a'));
    try std.testing.expectEqual(@as(i32, 36), linuxXkbCode(0x0D));
}
