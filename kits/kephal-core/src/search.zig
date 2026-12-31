//! A display filter lives for one frame. Prepare it once for the whole list.
//! Identifiers, URLs and paths keep their literal substring semantics.
const std = @import("std");
const unicode = @import("unicode");
const tables = @import("unicode_tables");
const Allocator = std.mem.Allocator;
const Str = []const u8;

pub const Query = struct {
    literal: Str = "",
    first: Str = "",
    rest: []const Str = &.{},
    folded: ?Str = null,

    pub fn init(arena: Allocator, input: Str) !Query {
        if (input.len == 0) return .{};
        const text = unicode.trim(input);
        var q = Query{ .literal = text };
        var words = unicode.Words{ .rest = text };
        var rest: std.ArrayList(Str) = .empty;
        while (words.next()) |word| {
            var remaining = word;
            while (remaining.len > 0) {
                const scalar = unicode.nextScalar(remaining);
                if (scalar.cp >= 128 and needsCaseMapping(scalar.cp)) {
                    // Case mapping can change UTF-8 length or depend on context.
                    // Delegate the entire label in that case.
                    q.folded = try foldAlloc(arena, text);
                    return q;
                }
                remaining = remaining[scalar.len..];
            }
            if (q.first.len == 0) q.first = word else try rest.append(arena, word);
        }
        q.rest = rest.items;
        return q;
    }

    pub fn matches(q: *const Query, label: Str) bool {
        if (q.folded) |terms| return matchesFolded(terms, label);
        if (!contains(label, q.first)) return false;
        for (q.rest) |term| if (!contains(label, term)) return false;
        return true;
    }

    pub fn matchesLiteral(q: *const Query, text: Str) bool {
        return contains(text, q.literal);
    }
};

fn needsCaseMapping(cp: u21) bool {
    if (unicode.contains(&tables.cased, cp)) return true;
    // A combining mark can also be part of a multi-scalar lowercase result.
    for (tables.lowercase_multi) |mapping| {
        if (std.mem.findScalar(u21, mapping[1].slice(), cp) != null) return true;
    }
    return false;
}

// Kit applies the contextual lowercase rule for Greek sigma. Substring
// search has no word-boundary context, so both forms share a search key.
fn unifySigma(lower: []u8) Str {
    var rest = lower;
    while (std.mem.find(u8, rest, "ς")) |i| {
        @memcpy(rest[i..][0.."σ".len], "σ");
        rest = rest[i + "σ".len ..];
    }
    return lower;
}

fn foldAlloc(arena: Allocator, text: Str) Allocator.Error!Str {
    const lower = try unicode.lower(arena, text);
    if (std.mem.find(u8, lower, "ς") == null) return lower;
    return unifySigma(try arena.dupe(u8, lower));
}

fn matchesFolded(terms: Str, label: Str) bool {
    if (label.len == 0) return false;
    var bytes: [512]u8 = undefined;
    var writer = std.Io.Writer.fixed(&bytes);
    unicode.writeLowercase(&writer, label) catch |err| switch (err) {
        error.InvalidUtf8 => return unicode.allWords(terms, label),
        error.WriteFailed => {
            var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer arena.deinit();
            const lower = foldAlloc(arena.allocator(), label) catch return false;
            return unicode.allWords(terms, lower);
        },
    };
    return unicode.allWords(terms, unifySigma(writer.buffered()));
}

/// Literal matches also serve protocol diagnostics and provider IDs. Never
/// reinterpret spaces or update the caller's original byte offsets here.
pub fn contains(text: Str, needle: Str) bool {
    if (needle.len == 0) return true;
    if (text.len < needle.len) return false;
    if (!std.ascii.isAlphabetic(needle[0])) {
        const heads = text[0 .. text.len - needle.len + 1];
        var pos: usize = 0;
        while (std.mem.findScalarPos(u8, heads, pos, needle[0])) |i| {
            if (std.ascii.eqlIgnoreCase(text[i..][1..needle.len], needle[1..])) return true;
            pos = i + 1;
        }
        return false;
    }
    // Keep the standard library's skip table for long documents and paths.
    if (text.len >= 52 and needle.len > 4) return std.ascii.findIgnoreCase(text, needle) != null;
    const head = std.ascii.toLower(needle[0]);
    for (text[0 .. text.len - needle.len + 1], 0..) |byte, i| {
        if (std.ascii.toLower(byte) == head and std.ascii.eqlIgnoreCase(text[i..][1..needle.len], needle[1..])) return true;
    }
    return false;
}

fn fold(cp: u21) u21 {
    return if (cp < 128) std.ascii.toLower(@intCast(cp)) else cp;
}

/// Lower costs sort first. Kit scores ASCII subsequences at word boundaries.
/// Do not match individual continuation bytes across unrelated UTF-8 scalars.
pub fn commandCost(text: Str, query: Str) ?i64 {
    if (query.len == 0) return 0;
    if (query.len > text.len) return null;
    const ascii = for (query) |byte| {
        if (byte >= 128) break false;
    } else true;
    if (ascii and text.len <= 256) {
        const result = @import("zui_kit").overlays_extra.palette.fuzzyScore(query, text, null);
        return if (result.matched) -@as(i64, result.score) else null;
    }
    // The upstream scorer retries from each word start. Keep long untrusted
    // titles bounded to one pass as well as respecting scalar boundaries.
    const hay = std.unicode.Utf8View.init(text) catch return null;
    const needle = std.unicode.Utf8View.init(query) catch return null;
    var src = hay.iterator();
    var pat = needle.iterator();
    var wanted = pat.nextCodepoint() orelse return 0;
    var cost: usize = 0;
    var gap: usize = 0;
    var boundary = true;
    while (src.nextCodepoint()) |cp| {
        if (fold(cp) == fold(wanted)) {
            cost += gap + @as(usize, if (gap > 0 and !boundary) 12 else 0);
            gap = 0;
            wanted = pat.nextCodepoint() orelse return @intCast(cost);
        } else gap += 1;
        boundary = cp == ' ' or cp == '/' or cp == '_' or cp == '-';
    }
    return null;
}

test "palette prefers exact commands and never assembles a match from UTF-8 fragments" {
    const t = std.testing;
    try t.expect(commandCost("Open", "open").? < commandCost("Open Workbench", "open").?);
    try t.expect(commandCost("New Workspace", "nw") != null);
    try t.expect(commandCost("不语", "中") == null);
    try t.expect(commandCost("切换中文主题", "切中") != null);
    try t.expect(commandCost("显示设置", "open") == null);
}

test "display search uses Unicode words, literal search preserves identifiers and paths" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const q = try Query.init(a, "  渲染\u{3000}ZIG   ");
    try std.testing.expect(q.matches("Zig 桌面渲染器"));
    try std.testing.expect(!q.matches("渲染器"));
    try std.testing.expect(!q.matchesLiteral("zig/渲染"));
    try std.testing.expect(q.matchesLiteral("docs/渲染\u{3000}zig.txt"));
    try std.testing.expect((try Query.init(a, "écOlE")).matches("École"));
    try std.testing.expect((try Query.init(a, "i\u{307}")).matches("İstanbul"));
    try std.testing.expect((try Query.init(a, "e\u{301}")).matches("Cafe\u{301}"));
    try std.testing.expect(!(try Query.init(a, "e\u{301}")).matches("Café"));
    try std.testing.expect((try Query.init(a, "A\x80")).matches("a\x80"));
    try std.testing.expect((try Query.init(a, " \u{3000}")).matches(""));
    try std.testing.expect(!contains("method does not exist: not found", "method not found"));
}

test "single ASCII terms are borrowed, including the empty filter" {
    const q = try Query.init(std.testing.failing_allocator, " CoDeX ");
    try std.testing.expect(q.matches("CODEX 模型"));
    try std.testing.expect(!q.matches("code"));
    try std.testing.expect(q.matchesLiteral("tools/codex.exe"));
    try std.testing.expect((try Query.init(std.testing.failing_allocator, "")).matches(""));
}

test "display filters match Greek sigma at word boundaries without changing literal search" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sigma = try Query.init(a, "Σ");
    try std.testing.expect(sigma.matches("AΣ"));
    try std.testing.expect(sigma.matches("ΣA"));
    try std.testing.expect(sigma.matches("Ας"));
    try std.testing.expect(!sigma.matchesLiteral("Ας"));
    try std.testing.expect((try Query.init(a, "ος CODE")).matches("Code ΟΣΑ"));
    const title = try a.alloc(u8, 1024);
    @memset(title, 'a');
    @memcpy(title[title.len - "Σ".len ..], "Σ");
    try std.testing.expect(sigma.matches(title));
    try std.testing.expect(!(try Query.init(a, "Ω")).matches(title));
}
