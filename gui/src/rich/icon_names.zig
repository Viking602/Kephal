//! Unicode simple lowercasing and White_Space trimming for provider IDs and
//! file names. Already normalized identifiers borrow their input. ZUI Kit supplies the Unicode tables.
const std = @import("std");
const unicode = @import("unicode");

pub fn trim(input: []const u8) []const u8 {
    var s = input;
    while (s.len > 0) {
        const r = unicode.nextScalar(s);
        if (!unicode.isWhitespace(r.cp)) break;
        s = s[r.len..];
    }
    while (s.len > 0) {
        var i = s.len - 1;
        while (i > 0 and s[i] & 0xc0 == 0x80) i -= 1;
        const r = unicode.nextScalar(s[i..]);
        if (i + r.len != s.len or !unicode.isWhitespace(r.cp)) break;
        s = s[0..i];
    }
    return s;
}
fn lower(c: u21) u21 {
    if (c < 128) return std.ascii.toLower(@intCast(c));
    // Identifiers use simple lowercase. Full lowercase expands U+0130 to
    // an i and a combining dot, which would change existing provider keys.
    if (c == 0x130) return 'i';
    return unicode.lowercase(c).buffer[0];
}

/// Borrow input when already lower-case. Otherwise use the caller's scratch
/// buffer, valid until that buffer is used to normalize another string.
pub fn normalized(s: []const u8, buf: *std.ArrayList(u8)) []const u8 {
    var i: usize = 0;
    while (i < s.len) {
        const r = unicode.nextScalar(s[i..]);
        if (lower(r.cp) != r.cp or (r.cp == 0xfffd and r.len == 1)) break;
        i += r.len;
    }
    if (i == s.len) return s;
    const a = std.heap.page_allocator;
    buf.clearRetainingCapacity();
    buf.appendSlice(a, s[0..i]) catch @panic("out of memory normalizing icon name");
    while (i < s.len) {
        const r = unicode.nextScalar(s[i..]);
        var tmp: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(lower(r.cp), &tmp) catch unreachable;
        buf.appendSlice(a, tmp[0..len]) catch @panic("out of memory normalizing icon name");
        i += r.len;
    }
    return buf.items;
}

test "icon keys preserve simple lowercase, invalid bytes and borrowed names" {
    const t = std.testing;
    var scratch: std.ArrayList(u8) = .empty;
    defer scratch.deinit(std.heap.page_allocator);
    const id = "提供者-λ";
    try t.expect(normalized(id, &scratch).ptr == id.ptr);
    try t.expectEqual(@as(usize, 0), scratch.capacity);
    try t.expectEqualStrings("i-λ-𐐨", normalized(trim("\u{3000}İ-Λ-𐐀\u{202f}"), &scratch));
    try t.expectEqualStrings("a\u{fffd}b", normalized("A\xffB", &scratch));
}
