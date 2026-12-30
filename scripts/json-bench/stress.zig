//! Deterministic differential check for the complete decoder and the
//! projection/skip API. Run outside the timed benchmark.
const std = @import("std");
const tl = @import("timeline_json");
const json = std.json;
const A = std.mem.Allocator;
const R = std.Random;

const Record = struct {
    seq: i64 = 0,
    label: []const u8 = "",
    children: []const struct { ok: bool = true, text: ?[]const u8 = null } = &.{},
    vec: []const f64 = &.{},
    data: json.Value = .null,
};

fn make(a: A, r: R, n: usize) ![]u8 {
    var b: std.ArrayList(u8) = .empty;
    const start = [_][]const u8{
        \\{"seq":78,"label":"
        ,
        \\ { "seq" : -2 , "seq" : 15 , "\u006cabel" : "
        ,
        \\{"\u0073eq":120559,"label":"first","label":"
        ,
        \\{"label":"
        ,
    };
    try b.appendSlice(a, start[n % start.len]);
    const blocks = [_][]const u8{
        "q",       "qazwsx",         "\u{10ffff}", "\u{0080}",
        "文本",
        "🛠️",
        "\\\\",    "\\\"",           "\\/",        "\\r\\t\\n",
        "\\u4e2d", "\\ud83d\\ude80", "\\u0000",    "\\\\\\\"",
        "\\b\\f",  "ab cd!@#$[]{}:",
        "🤍",
    };
    try b.appendNTimes(a, 'a', r.uintLessThan(usize, 632));
    for (0..r.uintLessThan(usize, 60)) |_| try b.appendSlice(a, blocks[r.uintLessThan(usize, blocks.len)]);
    if (n % 4000 == 0) try b.appendNTimes(a, 's', 622 << 10);
    try b.appendSlice(a,
        \\","children":[{"ok":false,"text":"a\\b"},{"text":null}],"vec":[
    );
    const count = 4 + r.uintLessThan(usize, 46);
    for (0..count) |i| {
        if (i > 0) try b.append(a, ',');
        if (r.boolean()) try b.append(a, '-');
        try b.appendSlice(a, "0.");
        for (0..1 + r.uintLessThan(usize, 18)) |_| try b.append(a, '0' + r.uintLessThan(u8, 10));
        if (i % 17 == 16) try b.appendSlice(a, if (r.boolean()) "e+8" else "e-308");
    }
    try b.appendSlice(a,
        \\],"data":{"y":[true,null,"\u2764",{"d":-0,"b":-0.72e4,"d":1e-315}],"w":"\u0000"},"ignored":{"q":"one","g":"two","k":[-0.3,true,null,"b\u0041"]}}
    );
    // Most edits change one byte or a run. Some preserve syntax or move
    // a boundary, and some intentionally break the document.
    const pos = r.uintLessThan(usize, b.items.len);
    switch (n % 8) {
        0, 1 => {},
        2 => b.items.len = pos,
        3 => _ = b.orderedRemove(pos),
        4 => try b.insert(a, pos, r.int(u8)),
        5 => b.items[pos] = r.int(u8),
        6 => b.items[pos] = r.intRangeAtMost(u8, 0, 31),
        7 => {
            const alphabet = "\"\\,[]{}.: -e+u09\n\r\t";
            for (b.items[pos..][0..@min(b.items.len - pos, 1 + r.uintLessThan(usize, 8))]) |*c| c.* = alphabet[r.uintLessThan(usize, alphabet.len)];
        },
        else => unreachable,
    }
    return b.items;
}

pub fn skip(a: A, input: []const u8) !bool {
    var src = tl.Source.init(a, input);
    defer src.deinit();
    src.skipValue() catch |e| switch (e) {
        error.OutOfMemory => return e,
        else => return false,
    };
    const end = src.next() catch |e| switch (e) {
        error.OutOfMemory => return e,
        else => return false,
    };
    return end == .end_of_document;
}

fn check(a: A, pages: *tl.Pages, bytes: []u8, n: usize) !bool {
    if (try json.validate(a, bytes) != try skip(a, bytes)) return error.SkipMismatch;
    const options = json.ParseOptions{
        .allocate = .alloc_always,
        .ignore_unknown_fields = true,
        .duplicate_field_behavior = if (n % 3 == 0) .use_first else .use_last,
        .parse_numbers = n % 5 != 0,
    };
    const want = json.parseFromSliceLeaky(Record, a, bytes, options);
    const got = tl.parse(Record, pages.allocator(), bytes, options);
    if (got) |parsed| {
        defer parsed.deinit();
        const expected = want catch return error.UnexpectedAcceptance;
        const norm = try json.Stringify.valueAlloc(a, expected, .{});
        var basic = options;
        basic.allocate = .alloc_if_needed;
        const borrowed = try tl.parseLeaky(Record, a, bytes, basic);
        if (!std.mem.eql(u8, norm, try json.Stringify.valueAlloc(a, borrowed, .{}))) return error.BorrowValueMismatch;
        @memset(bytes, '!');
        if (!std.mem.eql(u8, norm, try json.Stringify.valueAlloc(a, parsed.value, .{}))) return error.OwnershipOrValueMismatch;
        if (!std.mem.eql(u8, std.mem.sliceAsBytes(expected.vec), std.mem.sliceAsBytes(parsed.value.vec))) return error.FloatMismatch;
        return true;
    } else |e| {
        if (e == error.OutOfMemory) return e;
        if (want) |_| return error.UnexpectedRejection else |err| if (err == error.OutOfMemory) return err;
        return false;
    }
}

pub fn main() !void {
    var pages = tl.Pages.init(std.heap.c_allocator);
    defer pages.deinit();
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    var rng = std.Random.DefaultPrng.init(0x111770551);
    var accepted: usize = 0;
    const count = 100_000;
    for (0..count) |n| {
        _ = arena.reset(.{ .retain_with_limit = 1 << 20 });
        const a = arena.allocator();
        const input = try make(a, rng.random(), n);
        const valid = check(a, &pages, input, n) catch |err| {
            std.debug.print("failed iteration {d} len {d} prefix {s}\n", .{ n, input.len, input[0..@min(input.len, 1536)] });
            return err;
        };
        accepted += @intFromBool(valid);
    }
    std.debug.print("{d} documents matched std.json, {d} accepted / {d} rejected\n", .{ count, accepted, count - accepted });
}

// Link both portable objects when running as a test. The normal executable
// remains independent of them for native or baseline-only validation.
test "differential corpus after process CPU selection" {
    tl.enableAcceleration(std.testing.io);
    try main();
}
