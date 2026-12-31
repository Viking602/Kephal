//! HTML fragments embedded in Markdown. All values borrow the source tag.
const std = @import("std");

/// Chat may receive incomplete or unquoted attributes. Document preview
/// expects quoted values and honors a default source with no media query.
pub const Mode = enum { streaming, document };

pub fn attribute(tag: []const u8, attr: []const u8, mode: Mode) ?[]const u8 {
    var i: usize = 0;
    while (i + attr.len + 1 < tag.len) : (i += 1) {
        if (i > 0) {
            const prev = tag[i - 1];
            if (mode == .document and !std.ascii.isWhitespace(prev)) continue;
            if (std.ascii.isAlphanumeric(prev) or prev == '-' or prev == '_') continue;
        }
        if (!std.ascii.startsWithIgnoreCase(tag[i..], attr)) continue;
        var j = i + attr.len;
        while (j < tag.len and std.ascii.isWhitespace(tag[j])) j += 1;
        if (j >= tag.len or tag[j] != '=') continue;
        j += 1;
        while (j < tag.len and std.ascii.isWhitespace(tag[j])) j += 1;
        if (j >= tag.len) return null;
        const q = tag[j];
        if (q == '"' or q == '\'') {
            j += 1;
            const end = std.mem.indexOfScalarPos(u8, tag, j, q) orelse
                if (mode == .streaming) tag.len else return null;
            return tag[j..end];
        }
        if (mode == .streaming) {
            const start = j;
            while (j < tag.len and !std.ascii.isWhitespace(tag[j]) and tag[j] != '>' and tag[j] != '/') j += 1;
            return tag[start..j];
        }
    }
    return null;
}

fn firstSrcsetUrl(srcset: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, srcset, " \t\r\n");
    const first_item = if (std.mem.indexOfScalar(u8, trimmed, ',')) |ci| trimmed[0..ci] else trimmed;
    const item = std.mem.trim(u8, first_item, " \t\r\n");
    const end = std.mem.indexOfAny(u8, item, " \t") orelse item.len;
    return item[0..end];
}

pub const Image = struct {
    src: []const u8 = "",
    alt: []const u8 = "",

    pub fn appendMarkdown(self: Image, a: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
        try out.appendSlice(a, "![");
        try out.appendSlice(a, self.alt);
        try out.appendSlice(a, "](");
        try out.appendSlice(a, self.src);
        try out.append(a, ')');
    }
};

pub fn image(tag: []const u8, mode: Mode) Image {
    return .{ .src = attribute(tag, "src", mode) orelse "", .alt = attribute(tag, "alt", mode) orelse "" };
}

pub fn picture(block: []const u8, dark: bool, mode: Mode) Image {
    var chosen: []const u8 = "";
    var fallback: Image = .{};
    var pos: usize = 0;
    while (pos < block.len) {
        const lt = std.mem.indexOfScalarPos(u8, block, pos, '<') orelse break;
        const gt = std.mem.indexOfScalarPos(u8, block, lt + 1, '>') orelse break;
        const tag = std.mem.trim(u8, block[lt + 1 .. gt], " \t\r\n");
        pos = gt + 1;
        if (std.ascii.startsWithIgnoreCase(tag, "source")) {
            const media = attribute(tag, "media", mode) orelse "";
            const url = firstSrcsetUrl(attribute(tag, "srcset", mode) orelse "");
            if (url.len == 0) continue;
            if (mode == .document) {
                if (media.len == 0 and chosen.len == 0) chosen = url;
                if (std.ascii.findIgnoreCase(media, "prefers-color-scheme") == null) continue;
            }
            if (std.ascii.findIgnoreCase(media, if (dark) "dark" else "light") != null) chosen = url;
        } else if (std.ascii.startsWithIgnoreCase(tag, "img")) {
            fallback = image(tag, mode);
        }
    }
    if (chosen.len != 0) fallback.src = chosen;
    return fallback;
}

test "picture selects a theme source and keeps the fallback image text" {
    const t = std.testing;
    const src =
        \\<picture><source srcset="any.png">
        \\<source media="(prefers-color-scheme: dark)" srcset="night.png 1x, large.png 2x">
        \\<img data-src="other.png" src='day.png' alt="logo"></picture>
    ;
    for ([_]Mode{ .streaming, .document }) |mode| {
        const picked = picture(src, true, mode);
        try t.expectEqualStrings("night.png", picked.src);
        try t.expectEqualStrings("logo", picked.alt);
    }
    try t.expectEqualStrings("any.png", picture(src, false, .document).src);
    try t.expectEqualStrings("day.png", picture(src, false, .streaming).src);
    try t.expectEqualStrings("day.png", image("<img src=day.png>", .streaming).src);
    try t.expectEqualStrings("", image("<img src=day.png>", .document).src);
}
