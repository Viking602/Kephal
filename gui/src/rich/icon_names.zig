//! Unicode simple lowercasing and White_Space trimming for provider IDs and
//! file names. Already normalized identifiers borrow their input. ZUI Kit supplies the Unicode tables.
const std = @import("std");
const unicode = @import("unicode");

fn whitespace(cp: u21) bool {
    if (cp < 128) return std.ascii.isWhitespace(@intCast(cp));
    inline for (@import("unicode_tables").white_space) |space| {
        if (space == cp) return true;
    }
    return false;
}

pub fn trim(input: []const u8) []const u8 {
    var s = input;
    while (s.len > 0) {
        const r = unicode.nextScalar(s);
        if (!whitespace(r.cp)) break;
        s = s[r.len..];
    }
    while (s.len > 0) {
        var i = s.len - 1;
        while (i > 0 and s[i] & 0xc0 == 0x80) i -= 1;
        const r = unicode.nextScalar(s[i..]);
        if (i + r.len != s.len or !whitespace(r.cp)) break;
        s = s[0..i];
    }
    return s;
}

// Index Kit's simple mappings once at compile time. Only Unicode pages with
// an uppercase mapping take a slot. This keeps uncased names off the general
// full-lowercase binary-search path and ships no hand-maintained character list.
const mappings = blk: {
    @setEvalBranchQuota(40_000);
    const tables = @import("unicode_tables");
    var pages: [0x1100]u8 = @splat(0);
    var count: usize = 0;
    for (tables.lowercase) |pair| {
        const page = pair[0] >> 8;
        if (pages[page] == 0) {
            count += 1;
            pages[page] = @intCast(count);
        }
    }
    var mapped: [count][256]u21 = @splat(@splat(0));
    for (tables.lowercase) |pair| mapped[pages[pair[0] >> 8] - 1][pair[0] & 255] = pair[1];
    // Icon keys use simple lowercase: İ maps to i without a combining dot.
    for (tables.lowercase_multi) |pair| mapped[pages[pair[0] >> 8] - 1][pair[0] & 255] = pair[1].buffer[0];
    break :blk struct { pages: [0x1100]u8, mapped: [count][256]u21 }{ .pages = pages, .mapped = mapped };
};

fn lower(cp: u21) u21 {
    const slot = mappings.pages[cp >> 8];
    if (slot == 0) return cp;
    const mapped = mappings.mapped[slot - 1][cp & 255];
    return if (mapped != 0) mapped else cp;
}

/// Borrow input when already lower-case. Otherwise use the caller's scratch
/// buffer, valid until that buffer is used to normalize another string.
pub fn normalized(s: []const u8, buf: *std.ArrayList(u8)) []const u8 {
    const a = std.heap.page_allocator;
    var i: usize = 0;
    var copied: usize = 0;
    while (i < s.len) {
        const start = i;
        const mapped: u21 = if (s[i] < 128) blk: {
            const ch = s[i];
            i += 1;
            if (!std.ascii.isUpper(ch)) continue;
            break :blk std.ascii.toLower(ch);
        } else blk: {
            const r = unicode.nextScalar(s[i..]);
            i += r.len;
            const cp = lower(r.cp);
            if (cp == r.cp and !(r.cp == 0xfffd and r.len == 1)) continue;
            break :blk cp;
        };
        if (copied == 0) {
            buf.clearRetainingCapacity();
            buf.ensureTotalCapacity(a, s.len) catch @panic("out of memory normalizing icon name");
        }
        if (mapped >= 128 and (std.unicode.utf8CodepointSequenceLength(mapped) catch unreachable) > i - start) {
            // An invalid byte or a lowercase mapping can expand the result.
            const need = buf.items.len + s.len - copied + 3;
            buf.ensureTotalCapacity(a, need) catch @panic("out of memory normalizing icon name");
        }
        if (copied < start) buf.appendSliceAssumeCapacity(s[copied..start]);
        const n = std.unicode.utf8Encode(mapped, buf.unusedCapacitySlice()) catch unreachable;
        buf.items.len += n;
        copied = i;
    }
    if (copied == 0) return s;
    buf.appendSliceAssumeCapacity(s[copied..]);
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

test "simple icon lookup covers every Kit case mapping and whitespace" {
    const t = std.testing;
    const tables = @import("unicode_tables");
    for (tables.lowercase) |entry| try t.expectEqual(entry[1], lower(entry[0]));
    for (tables.lowercase_multi) |entry| try t.expectEqual(entry[1].buffer[0], lower(entry[0]));
    for (tables.white_space) |cp| try t.expect(whitespace(cp));
    for (0..128) |cp| try t.expectEqual(unicode.isWhitespace(@intCast(cp)), whitespace(@intCast(cp)));
    var scratch: std.ArrayList(u8) = .empty;
    defer scratch.deinit(std.heap.page_allocator);
    // Multiple expansions in one name must reserve space for the final suffix.
    try t.expectEqualStrings("\u{fffd}\u{fffd}ⱥⱦ.txt", normalized("\xff\x80ȺȾ.txt", &scratch));
}
