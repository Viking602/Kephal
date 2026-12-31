const std = @import("std");
const json = std.json;
const t = std.testing;
const tl = @import("../timeline_json.zig");
const strings = @import("strings.zig");

test "typed fields match escaped names and validate duplicates, defaults, omission and trailing input" {
    const R = struct {
        seq: i32,
        tag: []const u8 = "default",
        fields: ?[]const struct { active: bool, n: usize = 9 } = null,
    };
    const input =
        \\ { "fields":[{"active":false},{"n":3,"active":true}], "\u0073eq":-7, "seq":6,
        \\   "x":{"tag":"\"\\","seq":[null,[],3.1e-6]}, "missing":null }
    ;
    inline for (.{ .use_last, .use_first }) |duplicates| {
        const opts = json.ParseOptions{ .ignore_unknown_fields = true, .duplicate_field_behavior = duplicates, .allocate = .alloc_always };
        const expected = try json.parseFromSlice(R, t.allocator, input, opts);
        defer expected.deinit();
        const actual = try tl.parse(R, t.allocator, input, opts);
        defer actual.deinit();
        try t.expectEqualDeep(expected.value, actual.value);
        try t.expectError(error.UnexpectedToken, tl.parse(R, t.allocator, "{\"seq\":2,\"seq\":false}", opts));
    }
    try t.expectError(error.DuplicateField, tl.parse(R, t.allocator, input, .{}));
    try t.expectError(error.UnknownField, tl.parse(R, t.allocator, "{\"other\":1}", .{}));
    try t.expectError(error.MissingField, tl.parse(R, t.allocator, "{\"fields\":null}", .{}));
    try t.expectError(error.SyntaxError, tl.parse(R, t.allocator, "{\"seq\":1} null", .{}));
    const empty = try tl.parse(struct {}, t.allocator, "{\"x\":true}", .{ .ignore_unknown_fields = true });
    empty.deinit();
    const owned = try tl.parse([]u8, t.allocator, "\"plain\"", .{});
    defer owned.deinit();
    owned.value[0] = 'P';
    try t.expectEqualStrings("Plain", owned.value);
    const bytes = try tl.parse([]const u8, t.allocator, "[0,12,254,255]", .{});
    defer bytes.deinit();
    try t.expectEqualSlices(u8, &.{ 0, 12, 254, 255 }, bytes.value);
    const s = try tl.parse([]const u8, t.allocator, "\"\\ud83d\\ude80\"", .{ .max_value_len = 4 });
    defer s.deinit();
    try t.expectEqualStrings("🚀", s.value);
    try t.expectError(error.ValueTooLong, tl.parse([]const u8, t.allocator, "\"\\ud83d\\ude80\"", .{ .max_value_len = 3 }));
}

test "numeric boundaries, decimal batches and fallback round identically to std.json" {
    const inputs = [_][]const u8{
        "0",                "-0",                   "0.0",                  "-0.0",                    "1e-600", "1e+600",                 "-1.25e-2",                                                  "-1.123456789012345678",
        "9007199254740993", "-9223372036854775808", "18446744073709551615", "2.2250738585072014e-308", "5e-324", "1.7976931348623157e308", "0.1000000000000000055511151231257827021181583404541015625", "\"0.03125\"",
    };
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (inputs) |raw| {
        const want = try json.parseFromSliceLeaky(f64, a, raw, .{});
        const got = try tl.parseLeaky(f64, a, raw, .{});
        try t.expectEqual(@as(u64, @bitCast(want)), @as(u64, @bitCast(got)));
    }
    var data: std.ArrayList(u8) = .empty;
    try data.append(a, '[');
    var prng = std.Random.DefaultPrng.init(0x21d8844c);
    const random = prng.random();
    for (0..4096) |i| {
        if (i != 0) try data.appendSlice(a, if (i % 23 == 0) ", \n" else ",");
        if (i % 37 == 0) {
            try data.appendSlice(a, inputs[i % inputs.len]);
            continue;
        }
        try data.appendSlice(a, if (random.boolean()) "-0." else "0.");
        for (0..1 + i % 20) |_| try data.append(a, '0' + random.uintLessThan(u8, 10));
    }
    try data.append(a, ']');
    const a1 = try json.parseFromSliceLeaky([]const f64, a, data.items, .{});
    const a2 = try tl.parseLeaky([]const f64, a, data.items, .{});
    try t.expectEqualSlices(u8, std.mem.sliceAsBytes(a1), std.mem.sliceAsBytes(a2));
    for ([_][]const u8{ "-9223372036854775808", "9223372036854775807", "-0", "12.0", "3e4", "\"-15\"" }) |raw| {
        try t.expectEqual(try json.parseFromSliceLeaky(i64, a, raw, .{}), try tl.parseLeaky(i64, a, raw, .{}));
    }
    try t.expectEqual(std.math.maxInt(u64), try tl.parseLeaky(u64, a, "18446744073709551615", .{}));
    try t.expectError(error.Overflow, tl.parseLeaky(i64, a, "9223372036854775808", .{}));
    try t.expectError(error.Overflow, tl.parseLeaky(u8, a, "-1", .{}));
    try t.expectError(error.InvalidNumber, tl.parseLeaky(i32, a, "0.1", .{}));
    for ([_][]const u8{ "+1", "00", "1e", "1e+", "-", "1.", ".5", "-.2", "01.2", "0x1", "1_2" }) |bad| {
        if (tl.parseLeaky(f64, a, bad, .{})) |_| return error.UnexpectedNumber else |_| {}
        const raw = try std.mem.concat(a, u8, &.{
            "[0.1234567809,",
            bad,
            ",0.123456789,0.812345]",
        });
        if (tl.parseLeaky([]const f64, a, raw, .{})) |_| return error.UnexpectedNumber else |_| {}
    }
}

test "dynamic values preserve number spelling, duplicate policy and explicit ownership" {
    const raw = "{\"str\":\"borrow\",\"v\":[0,-0,3e-5,9223372036854775808,1e600],\"\\u0073tr\":\"last\"}";
    inline for (.{ false, true }) |parse_numbers| {
        inline for (.{ .use_first, .use_last }) |duplicate| {
            var input = raw.*;
            const opts: json.ParseOptions = .{ .parse_numbers = parse_numbers, .duplicate_field_behavior = duplicate, .allocate = .alloc_always };
            const reference = try json.parseFromSlice(json.Value, t.allocator, raw, opts);
            defer reference.deinit();
            const parsed = try tl.parse(json.Value, t.allocator, &input, opts);
            defer parsed.deinit();
            @memset(&input, '!');
            const want = try json.Stringify.valueAlloc(t.allocator, reference.value, .{});
            defer t.allocator.free(want);
            const got = try json.Stringify.valueAlloc(t.allocator, parsed.value, .{});
            defer t.allocator.free(got);
            try t.expectEqualStrings(want, got);
        }
    }
    const value = try tl.parse(json.Value, t.allocator, raw, .{ .duplicate_field_behavior = .use_first });
    defer value.deinit();
    try t.expectEqual(@intFromPtr(raw.ptr + 8), @intFromPtr(value.value.object.get("str").?.string.ptr));
    try t.expectError(error.DuplicateField, tl.parse(json.Value, t.allocator, raw, .{}));
    const open: [512]u8 = @splat('[');
    const close: [512]u8 = @splat(']');
    const nested = try tl.parse(json.Value, t.allocator, open ++ "true" ++ close, .{});
    defer nested.deinit();
    var cursor = nested.value;
    for (0..512) |_| cursor = cursor.array.items[0];
    try t.expect(cursor.bool);
}

test "owned pool results outlive inputs and never reuse an outstanding page" {
    const Page = struct { name: []const u8, items: []const json.Value };
    var pool = tl.Pool.init(t.allocator, 16 << 10);
    defer pool.deinit();
    var input = "{\"name\":\"first\",\"items\":[{\"x\":\"visible\"},\"\\u4e2d\"]}".*;
    const first = try pool.parseOwned(Page, &input, .{});
    defer first.deinit();
    @memset(&input, '!');
    const second = try pool.parseOwned(Page, "{\"name\":\"next\",\"items\":[]}", .{});
    const idle = second.arena;
    second.deinit();
    try t.expect(pool.idleBytes() > 0 and pool.idleBytes() <= pool.max_idle_bytes);
    const third = try pool.parseOwned(Page, "{\"name\":\"last\",\"items\":[]}", .{});
    try t.expectEqual(idle, third.arena);
    try t.expectEqualStrings("last", third.value.name);
    try t.expectEqualStrings("first", first.value.name);
    try t.expectEqualStrings("visible", first.value.items[0].object.get("x").?.string);
    try t.expectEqualStrings("中", first.value.items[1].string);
    third.deinit();
    const text: [32768]u8 = @splat('x');
    const large = try pool.parseOwned([]const u8, "\"" ++ text ++ "\"", .{});
    large.deinit();
    try t.expectEqual(0, pool.idleBytes());
    try t.expectError(error.MissingField, pool.parseOwned(Page, "{}", .{}));
}

test "fused and exact string decoding agree with the standard library at all block offsets" {
    const prefix: [512]u8 = @splat('x');
    const suffix: [93]u8 = @splat('z');
    var input: [1024]u8 = undefined;
    var dst: [1024]u8 = undefined;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    for (0..320) |n| {
        for ([_][]const u8{
            "\\u0000\\u0022\\u005C\\u00b5\\u4E2D\\uD83d\\ude80",
            "\\r\\n\\b\\f\\t\\\"\\\\\\\\\\/",
            "αβ🚀🦎中文",
            "\\\\\\u00E9\\uabcd",
            "\\uD800\\u0000",
            "\\uD800\\uDBFF",
            "\\uDC00",
            "\\u000x",
            "\\x",
            "\xed\xb0\x80",
            "\x1f",
        }) |part| {
            _ = arena.reset(.retain_capacity);
            const a = arena.allocator();
            const bytes = try std.fmt.bufPrint(&input, "\"{s}{s}{s}\"", .{ prefix[0..n], part, suffix });
            const body = bytes[1..];
            if (json.parseFromSliceLeaky([]const u8, a, bytes, .{})) |expected| {
                const exact = try strings.scan(body);
                try t.expectEqualStrings(expected, try exact.decode(a));
                const fused = try strings.scanInto(body, dst[0..body.len]);
                try t.expectEqualStrings(expected, dst[0..fused.len]);
                try t.expectEqual(body.len - 1, fused.bytes.len);
            } else |_| {
                if (strings.scan(body)) |_| return error.AcceptedInvalidJSON else |_| {}
                if (strings.scanInto(body, dst[0..body.len])) |_| return error.AcceptedInvalidJSON else |_| {}
            }
        }
    }
}

test "skip nested values ends at the raw boundary and leaves the next key intact" {
    for ([_][]const u8{
        "true", "null", "false", "42", "-8.3e+12", "[]", "{}",
        \\{"\u006b":[[false,{},42],{"a":"\uD83D\uDE00","b":"a\\b\"c"}]}
        ,
        \\["a",["xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx",{"v":"\r\n"}]]
        ,
    }) |value| {
        const bytes = try std.mem.concat(t.allocator, u8, &.{ "{\"x\":  ", value, " \r\n , \"id\":42}" });
        defer t.allocator.free(bytes);
        var src = tl.Source.init(t.allocator, bytes);
        defer src.deinit();
        try t.expect(try src.next() == .object_begin);
        try t.expectEqualStrings("x", (try src.next()).string);
        _ = try src.peekNextTokenType();
        const start = src.scanner.cursor;
        try src.skipValue();
        try t.expectEqualStrings(value, bytes[start..src.scanner.cursor]);
        try t.expectEqualStrings("id", (try src.next()).string);
        try t.expectEqualStrings("42", (try src.next()).number);
        try t.expect(try src.next() == .object_end);
        try t.expect(try src.next() == .end_of_document);
    }
}

test "ignored objects validate every nested value without recursion" {
    const R = struct { id: i32 };
    const opts: json.ParseOptions = .{ .ignore_unknown_fields = true };
    for ([_][]const u8{
        "[\"a\\q\"]", "[{\"k\":\"\\ud800\"}]", "[[[\"\\uQQQQ\"]]]",
        "[\"oops\"}", "[\"oops\",]",           "[\"\xc0\x80\"]",
        "[",          "[{",                    "[0 1]",
        "{\"x\" 7}",  "{\"x\":}",              "{\"x\":1,}",
        "[01]",       "[1e+]",                 "{\"\\uxyz0\":1}",
        "[\"thing\\", "[\"\\uDC00\"]",         "[\"unterminated",
    }) |value| {
        const bytes = try std.mem.concat(t.allocator, u8, &.{ "{\"id\":2,\"x\":", value, "}" });
        defer t.allocator.free(bytes);
        if (tl.parse(R, t.allocator, bytes, opts)) |v| {
            v.deinit();
            return error.AcceptedInvalidJSON;
        } else |_| {}
    }
    const open: [4096]u8 = @splat('[');
    const close: [4096]u8 = @splat(']');
    const input = "{\"x\":" ++ open ++ "\"\\ud83d\\ude03\"" ++ close ++ ",\"id\":2}";
    const value = try tl.parse(R, t.allocator, input, opts);
    defer value.deinit();
    try t.expectEqual(@as(i32, 2), value.value.id);
}

fn checkDocument(a: std.mem.Allocator, raw: []const u8) !void {
    const opts: json.ParseOptions = .{ .duplicate_field_behavior = .use_last, .allocate = .alloc_always };
    const valid = try json.validate(a, raw);
    // Both the projection path and the materializing reader consume one
    // complete document. Exercise their independent punctuation logic.
    var source = tl.Source.init(a, raw);
    defer source.deinit();
    const skipped = blk: {
        source.skipValue() catch break :blk false;
        break :blk (source.next() catch break :blk false) == .end_of_document;
    };
    try t.expectEqual(valid, skipped);
    if (tl.parse(json.Value, a, raw, opts)) |parsed| {
        defer parsed.deinit();
        try t.expect(valid);
        const expected = try json.parseFromSliceLeaky(json.Value, a, raw, opts);
        try t.expectEqualStrings(
            try json.Stringify.valueAlloc(a, expected, .{}),
            try json.Stringify.valueAlloc(a, parsed.value, .{}),
        );
    } else |err| {
        if (valid or err == error.OutOfMemory) return err;
    }
}

test "short raw objects consume exactly the validated prefix across punctuation and vector boundaries" {
    const skip = @import("skip.zig");
    const suffix = ",\"other\":{\"key\":\"after\"},\"pad\":\"......................\"}";
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    for ([_][]const u8{
        "{\"\":\"\"}",
        "{\"{}[]:,:\":\"}{}:[,],\"}",
        "{\"x\":{\"y\":\"v\"}}",
        "{\"}\":{\"{\":\"{:,},\"}}",
        "{\"k\":\"aaaaaaaaaaaaaaaaaaaaaaa\"}",
        "{\"k\":\"aaaaaaaaaaaaaaaaaaaaaaaa\"}",
        "{\"k\":\"aaaaaaaaaaaaaaaaaaaaaaaaa\"}",
        "{\"k\":\"aaaaaaaaaaaaaaaaaaaaaaaaaa\"}",
        "{\"k\":\"aaaaaaaaaaaaaaaaaaaaaaaaaaa\"}",
        "{\"a\":{\"b\":\"xxxxxxxxxxxxxxxxxxxx\"}}",
        "{\"a\":{\"b\":\"xxxxxxxxxxxxxxxxxxxxx\"}}",
    }) |object| {
        var storage: [128]u8 = undefined;
        const bytes = try std.fmt.bufPrint(&storage, "{s}{s}", .{ object, suffix });
        const fast = @import("builtin").cpu.arch.endian() == .little and object.len <= 34;
        try t.expectEqual(if (fast) @as(?usize, object.len) else null, skip.smallObject(bytes));
        for (0..34) |n| try t.expect(skip.smallObject(bytes[0..n]) == null);
        for (object, 0..) |original, index| {
            defer bytes[index] = original;
            for (0..256) |replacement| {
                bytes[index] = @intCast(replacement);
                const n = skip.smallObject(bytes) orelse continue;
                try t.expect(n <= 34);
                _ = arena.reset(.retain_capacity);
                try t.expect(try json.validate(arena.allocator(), bytes[0..n]));
                try t.expectEqual(@as(?usize, n), try skip.length(bytes));
            }
        }
    }
    inline for (.{ "{\"key\":\"\\n\"}", "{\"π\":\"x\"}", "{\"x\":{\"y\":\"\\u0061\"}}", "{\"a\" :\"b\"}", "{\"a\":{\"b\":\"c\"}]" }) |slower| {
        try t.expect(skip.smallObject(slower ++ suffix) == null);
    }
}

test "mutations and every truncated prefix match std.json validation and values" {
    const document =
        \\ {"array":[-0,1e+2,null,false,true,-0.31,[],{},[1]],"\u006b":"中文 😃\t\n\\\"",
        \\  "key":{"id":2,"x":"\uD83D\uDE80","nested":[[{"str":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}]]}}
    ;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var data = document.*;
    for (0..data.len + 1) |i| {
        _ = arena.reset(.retain_capacity);
        try checkDocument(arena.allocator(), data[0..i]);
        if (i == data.len) break;
        for ("{}[]:,\"\\e-70 \n\x00\x1f\x80\xff") |replacement| {
            _ = arena.reset(.retain_capacity);
            data[i] = replacement;
            try checkDocument(arena.allocator(), &data);
        }
        data[i] = document[i];
    }
}

fn checkAllocations(a: std.mem.Allocator) !void {
    const Row = struct { group: []const struct { name: []const u8, data: json.Value }, id: u32 };
    const long_key: [512]u8 = @splat('k');
    const open: [100]u8 = @splat('[');
    const close: [100]u8 = @splat(']');
    const raw =
        "{\"group\":[{\"name\":\"a\\nb\",\"data\":{\"arr\":[1.2e90,{},true,\"\\u4e2d\"]}}]," ++
        "\"" ++ long_key ++ "\\u0078\":[" ++ open ++ "null" ++ close ++ "],\"id\":42}";
    const value = try tl.parse(Row, a, raw, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    defer value.deinit();
    try t.expectEqual(42, value.value.id);
    try t.expectEqualStrings("中", value.value.group[0].data.object.get("arr").?.array.items[3].string);
}

test "all partial allocations roll back for decoded records and scratch overflow" {
    try t.checkAllAllocationFailures(t.allocator, checkAllocations, .{});
}

test "fraction blocks validate each punctuation position, carry, size hints and negative zero" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const raw = "[-0.0,0.999999999999999,-0.000000000000001,0.13579," ++
        "0.1234567,-0.000000,0.97531000000,-0.000000000000000,0.03125,0.015625]";
    var bytes = raw.*;
    for (1..raw.len - 1) |i| {
        for (".-+012,9][e x\x00\xff") |c| {
            _ = arena.reset(.retain_capacity);
            bytes[i] = c;
            const expected = json.parseFromSliceLeaky([]const f64, a, &bytes, .{}) catch null;
            const actual = tl.parseLeaky([]const f64, a, &bytes, .{}) catch null;
            try t.expectEqual(expected != null, actual != null);
            if (expected) |v| try t.expectEqualSlices(u8, std.mem.sliceAsBytes(v), std.mem.sliceAsBytes(actual.?));
        }
        bytes[i] = raw[i];
    }
    _ = arena.reset(.retain_capacity);
    const matrix = "[" ++ raw ++ ",[],[1,2]," ++ raw ++ ",[-0.0,1e50,3.125]]";
    const T = []const []const f64;
    const ref = try json.parseFromSliceLeaky(T, a, matrix, .{});
    const got = try tl.parseLeaky(T, a, matrix, .{});
    try t.expectEqual(ref.len, got.len);
    for (ref, got) |x, y| try t.expectEqualSlices(u8, std.mem.sliceAsBytes(x), std.mem.sliceAsBytes(y));
}

test "recursive schemas fail cleanly at the typed pointer and slice limit" {
    const Node = struct { next: ?*@This() };
    const Tree = struct { children: []const @This() };
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (128..130) |depth| {
        var chain: std.ArrayList(u8) = .empty;
        var tree: std.ArrayList(u8) = .empty;
        for (0..depth) |_| {
            try chain.appendSlice(a, "{\"next\":");
            try tree.appendSlice(a, "{\"children\":[");
        }
        try chain.appendSlice(a, "{\"next\":null}");
        for (0..depth) |_| {
            try chain.append(a, '}');
            try tree.appendSlice(a, "]}");
        }
        if (depth == 128) {
            _ = try tl.parseLeaky(Node, a, chain.items, .{});
            _ = try tl.parseLeaky(Tree, a, tree.items, .{});
        } else {
            try t.expectError(error.NestingTooDeep, tl.parseLeaky(Node, a, chain.items, .{}));
            try t.expectError(error.NestingTooDeep, tl.parseLeaky(Tree, a, tree.items, .{}));
        }
    }
}

test "fast member and hash dispatch fully compare escaped and colliding names" {
    const Odd = struct { @"a\\b": u8, @"text\"": u8 };
    const names = try tl.parse(Odd, t.allocator, "{\"a\\\\b\":2,\"text\\\"\":3}", .{});
    defer names.deinit();
    try t.expectEqual(2, names.value.@"a\\b");
    try t.expectEqual(3, names.value.@"text\"");
    try t.expectError(error.UnknownField, tl.parse(Odd, t.allocator, "{\"a\\b\":1}", .{}));
    const Many = struct {
        p00__z: u8 = 0,
        p01__z: u8 = 0,
        p02__z: u8 = 0,
        p03__z: u8 = 0,
        p04__z: u8 = 0,
        p05__z: u8 = 0,
        p06__z: u8 = 0,
        p07__z: u8 = 0,
        p08__z: u8 = 0,
        p09__z: u8 = 0,
        p10__z: u8 = 0,
        p11__z: u8 = 0,
        p12__z: u8 = 0,
        p13__z: u8 = 0,
        p14__z: u8 = 0,
        p15__z: u8 = 0,
        p16__z: u8 = 0,
        p17__z: u8 = 0,
        p18__z: u8 = 0,
        p19__z: u8 = 0,
        p20__z: u8 = 0,
        p21__z: u8 = 0,
        p22__z: u8 = 0,
        p23__z: u8 = 0,
        p24__z: u8 = 0,
        p25__z: u8 = 0,
        p26__z: u8 = 0,
        p27__z: u8 = 0,
        p28__z: u8 = 0,
        p29__z: u8 = 0,
        p30__z: u8 = 0,
        p31__z: u8 = 0,
        p32__z: u8,
    };
    const parsed = try tl.parse(Many, t.allocator,
        \\{"p33__z":false,"p32__\u007a":4,"p00__z":1,"p31__z":8}
    , .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try t.expectEqualDeep(Many{ .p00__z = 1, .p31__z = 8, .p32__z = 4 }, parsed.value);
}

test "short ASCII member pairs and ignored number syntax match the scanner" {
    const raw =
        \\{"a":"b","x:y":"z","empty":"","":"value","x":{"r":"r","s":"s"},"list":[false,"a",null,-0.08E+09,7e-42,{}],"pad":"abcdefghijklmno0123456789"}
    ;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var bytes = raw.*;
    for (0..raw.len) |i| {
        for ("{}[]:,\"\\0.eE+t5\n\t \x00\x1f\x81\xff") |c| {
            _ = arena.reset(.retain_capacity);
            bytes[i] = c;
            try checkDocument(arena.allocator(), &bytes);
        }
        bytes[i] = raw[i];
    }
    const fill: [64]u8 = @splat('a');
    for (0..65) |offset| {
        _ = arena.reset(.retain_capacity);
        const a = arena.allocator();
        const doc = try std.mem.concat(a, u8, &.{
            "{\"", fill[0..offset], "\":\"v\",\"key\":\"value\",\"next\":\"", &fill, "\"}",
        });
        try checkDocument(a, doc);
    }
}

test "every byte class is validated in wide ASCII scans and escaped positions" {
    const prefix: [1056]u8 = @splat('a');
    var raw: [prefix.len + 1]u8 = undefined;
    var storage: [raw.len]u8 = undefined;
    for ([_]usize{ 0, 31, 63, 64, 127, 255, 510, 511, 512, 575, 1023, 1024, 1054 }) |pos| {
        for (0..256) |byte| {
            @memcpy(raw[0..prefix.len], &prefix);
            raw[prefix.len] = '"';
            raw[pos] = @intCast(byte);
            if (byte < 32 or byte >= 128 or byte == '\\') {
                try t.expectError(error.SyntaxError, strings.scan(&raw));
                try t.expectError(error.SyntaxError, strings.scanInto(&raw, &storage));
            } else {
                const n = if (byte == '"') pos else prefix.len;
                try t.expectEqual(n, (try strings.scan(&raw)).len);
                try t.expectEqual(n, (try strings.scanInto(&raw, &storage)).len);
                try t.expectEqualStrings(raw[0..n], storage[0..n]);
            }
            raw[pos] = '\\';
            raw[pos + 1] = @intCast(byte);
            if (std.mem.findScalar(u8, "\"\\/bfnrt", @intCast(byte)) == null) {
                // The following four 'a' bytes form a valid hex sequence.
                if (byte == 'u') continue;
                try t.expectError(error.SyntaxError, strings.scanInto(&raw, &storage));
            } else {
                const v = try strings.scanInto(&raw, &storage);
                try t.expectEqual(prefix.len - 1, v.len);
                const expected: u8 = switch (byte) {
                    'b' => 8,
                    'f' => 12,
                    'n' => '\n',
                    'r' => '\r',
                    't' => '\t',
                    else => @intCast(byte),
                };
                try t.expectEqual(expected, storage[pos]);
            }
        }
    }
}

fn compactAllocations(a: std.mem.Allocator) !void {
    const Item = struct { count: u32, name: []const u8, spare: [10]u64 = @splat(0) };
    const R = struct { id: []const u8, item: *Item, children: []Item, other: []Item, tail: []const u8 };
    const raw =
        \\{"id":"request","item":{"count":1,"name":"a"},"children":[{"count":2,"name":"b"}],"other":[{"count":3,"name":"c"},{"count":4,"name":"d"}],"tail":"after"}
    ;
    var bytes = raw.*;
    const result = try tl.parse(R, a, &bytes, .{ .allocate = .alloc_always });
    defer result.deinit();
    @memset(&bytes, '!');
    try t.expectEqualStrings("request", result.value.id);
    try t.expectEqualStrings("a", result.value.item.name);
    try t.expectEqual(1, result.value.children.len);
    try t.expectEqualStrings("b", result.value.children[0].name);
    try t.expectEqual(2, result.value.other.len);
    try t.expectEqualStrings("d", result.value.other[1].name);
    try t.expectEqualStrings("after", result.value.tail);
}

test "compact parsed messages own all records and release additional arena nodes" {
    try t.checkAllAllocationFailures(t.allocator, compactAllocations, .{});
}

fn compactDynamic(a: std.mem.Allocator) !void {
    const R = struct {
        data: json.Value,
        name: []const u8,
        padding: [64]usize = @splat(0),
    };
    const raw =
        \\{"data":[{"key":"old"},"owned",[]],"name":"persistent"}
    ;
    var input = raw.*;
    const first = try tl.parse(R, a, &input, .{ .allocate = .alloc_always });
    defer first.deinit();
    const second = try tl.parse(R, a, &input, .{ .allocate = .alloc_always });
    defer second.deinit();
    @memset(&input, 0);
    // Parsed lists must still be able to grow after the parser returned.
    // Exercise both the inline space and overflow into the owning arena.
    const allocator = first.arena.allocator();
    var data = first.value.data.array;
    try data.items[2].array.append(allocator, .{ .integer = 44 });
    for (0..256) |i| try data.append(allocator, .{ .integer = @intCast(i) });
    try t.expectEqualStrings("old", data.items[0].object.get("key").?.string);
    try t.expectEqualStrings("owned", data.items[1].string);
    try t.expectEqual(44, data.items[2].array.items[0].integer);
    try t.expectEqual(255, data.items[258].integer);
    try t.expectEqualStrings("persistent", first.value.name);
    try t.expectEqual(3, second.value.data.array.items.len);
    try t.expectEqualStrings("owned", second.value.data.array.items[1].string);
    try t.expectEqual(0, second.value.data.array.items[2].array.items.len);
}

test "compact dynamic values keep a live allocator through nested growth and failure" {
    try t.checkAllAllocationFailures(t.allocator, compactDynamic, .{});
}

test "dynamic text inside typed arrays preserves value tags, ownership and growth past two records" {
    const Item = struct { data: json.Value, padding: [8]u64 = @splat(0) };
    const R = struct { rows: []const Item, rest: []const u8 };
    const padding: [576]u8 = @splat('x');
    const raw = "{\"rows\":[{\"data\":\"hello\"},{\"data\":[65,66,67]},{\"data\":\"\\u03c0\"},{\"data\":null}],\"rest\":\"" ++ padding ++ "\"}";
    var input = raw.*;
    const result = try tl.parse(R, t.allocator, &input, .{ .allocate = .alloc_always });
    defer result.deinit();
    {
        const view = try tl.parse(R, t.allocator, &input, .{ .allocate = .alloc_if_needed });
        defer view.deinit();
        const at = std.mem.find(u8, &input, "hello").?;
        try t.expectEqual(@intFromPtr(&input[at]), @intFromPtr(view.value.rows[0].data.string.ptr));
        try t.expectEqualStrings("π", view.value.rows[2].data.string);
    }
    @memset(&input, 0);
    const rows = result.value.rows;
    try t.expectEqual(4, rows.len);
    try t.expectEqualStrings("hello", rows[0].data.string);
    try t.expectEqual(3, rows[1].data.array.items.len);
    try t.expectEqual(67, rows[1].data.array.items[2].integer);
    try t.expectEqualStrings("π", rows[2].data.string);
    try t.expect(rows[3].data == .null);
    try t.expectEqualStrings(&padding, result.value.rest);
    try t.expectError(error.ValueTooLong, tl.parse(Item, t.allocator, "{\"data\":\"hello\"}", .{ .allocate = .alloc_always, .max_value_len = 4 }));
    try t.expectError(error.SyntaxError, tl.parse(Item, t.allocator, "{\"data\":\"\\uD800\"}", .{}));
}

test "moving a small timeline arena out of Parsed keeps its results alive" {
    const Row = struct { text: []const u8, n: i64 };
    var raw = "[{\"text\":\"still alive after moving\",\"n\":3}]".*;
    const value = try tl.parse(?[]const Row, t.allocator, &raw, .{ .allocate = .alloc_always });
    const arena = value.arena.*;
    arena.child_allocator.destroy(value.arena);
    defer arena.deinit();
    @memset(&raw, 0);
    try t.expectEqualStrings("still alive after moving", value.value.?[0].text);
}

test "an escaped string can outgrow a partially filled page without losing adjacent records" {
    const block = @import("decoder.zig").string_block_size;
    const a = t.allocator;
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(a);
    const head = 4097;
    const body = block - head - 3;
    try bytes.appendSlice(a, "[\"");
    try bytes.appendNTimes(a, 'a', head);
    try bytes.appendSlice(a, "\",\"");
    try bytes.appendNTimes(a, 'b', body);
    const escape = bytes.items.len;
    try bytes.appendSlice(a, "\\ud83d\\ude80tail\",\"");
    try bytes.appendNTimes(a, 'c', 2 * block);
    try bytes.appendSlice(a, "\",\"after\"]");
    const opts: json.ParseOptions = .{ .allocate = .alloc_always };
    const R = []const []const u8;
    try t.expectError(error.ValueTooLong, tl.parse(R, a, bytes.items, .{ .allocate = .alloc_always, .max_value_len = head }));
    try t.expectError(error.UnexpectedEndOfInput, tl.parse(R, a, bytes.items[0 .. bytes.items.len - 9], opts));
    bytes.items[escape + 10] = 'x';
    try t.expectError(error.SyntaxError, tl.parse(R, a, bytes.items, opts));
    bytes.items[escape + 10] = '8';
    const owned = try tl.parse(R, a, bytes.items, opts);
    defer owned.deinit();
    @memset(bytes.items, 0);
    try t.expectEqual(4, owned.value.len);
    try t.expectEqual(head, owned.value[0].len);
    try t.expectEqualStrings("aaaa", owned.value[0][0..4]);
    try t.expectEqualStrings("bb🚀tail", owned.value[1][body - 2 ..]);
    try t.expectEqual(2 * block, owned.value[2].len);
    try t.expectEqualStrings("cccc", owned.value[2][2 * block - 4 ..]);
    try t.expectEqualStrings("after", owned.value[3]);
}

test "borrowing preserves unescaped pointers after an escaped string and skips large projections" {
    const a = t.allocator;
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(a);
    try bytes.appendSlice(a, "{\"id\":\"a\\nb\",\"other\":\"plain\",\"payload\":\"");
    try bytes.appendNTimes(a, 'z', 800 << 10);
    try bytes.appendSlice(a, "\"}");
    const R = struct { id: []const u8, other: []const u8 };
    const opts: json.ParseOptions = .{ .allocate = .alloc_if_needed, .ignore_unknown_fields = true };
    var memory: [4096]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&memory);
    const result = try tl.parseLeaky(R, fixed.allocator(), bytes.items, opts);
    try t.expectEqualStrings("a\nb", result.id);
    const offset = std.mem.find(u8, bytes.items, "plain").?;
    try t.expectEqual(@intFromPtr(bytes.items.ptr + offset), @intFromPtr(result.other.ptr));

    const long = try std.mem.concat(a, u8, &.{ "{\"id\":\"\\n", bytes.items[1000..5000], "\",\"other\":\"plain\"}" });
    defer a.free(long);
    const v = try tl.parse(R, a, long, opts);
    defer v.deinit();
    try t.expectEqual(4001, v.value.id.len);
    try t.expectEqual(@intFromPtr(long.ptr + std.mem.find(u8, long, "plain").?), @intFromPtr(v.value.other.ptr));
}

test "raw values consume a complete validated token and apply their own copy rule" {
    const Raw = struct {
        bytes: []const u8,
        pub const json_raw: json.Scanner.AllocWhen = .alloc_if_needed;
    };
    const Owned = struct {
        bytes: []const u8,
        pub const json_raw: json.Scanner.AllocWhen = .alloc_always;
    };
    const R = struct { data: Raw, other: Owned };
    const text = "{\"data\": [1,\"a\\tb\",{}] ,\"other\": {\"flag\":true} }";
    var bytes = text.*;
    const borrowed = try tl.parse(R, t.allocator, &bytes, .{});
    defer borrowed.deinit();
    try t.expectEqual(@intFromPtr(bytes[9..].ptr), @intFromPtr(borrowed.value.data.bytes.ptr));
    const owned = try tl.parse(R, t.allocator, &bytes, .{ .allocate = .alloc_always });
    defer owned.deinit();
    @memset(&bytes, 0);
    try t.expectEqualStrings("[1,\"a\\tb\",{}]", owned.value.data.bytes);
    try t.expectEqualStrings("{\"flag\":true}", owned.value.other.bytes);
    try t.expectEqualStrings("{\"flag\":true}", borrowed.value.other.bytes);
    for ([_][]const u8{ "\"bad\\x\"", "true1", "[] []", "01", "1.e5", "1e-", "[1,]", "{\"x\":true,}" }) |bad| {
        if (tl.parse(Raw, t.allocator, bad, .{})) |v| {
            v.deinit();
            return error.InvalidRawAccepted;
        } else |_| {}
    }
}

test "wide schemas share a raw reader without mixing fields or duplicate policies" {
    const Raw = struct {
        bytes: []const u8 = "",
        pub const json_raw: json.Scanner.AllocWhen = .alloc_if_needed;
    };
    const R = struct {
        first: Raw,
        middle: Raw,
        last: Raw,
        exactly_13chr: Raw,
        fourteen_chars: Raw,
        number: i64,
        p01: u8 = 0,
        p02: u8 = 0,
        p03: u8 = 0,
        p04: u8 = 0,
        p05: u8 = 0,
        p06: u8 = 0,
        p07: u8 = 0,
        p08: u8 = 0,
        p09: u8 = 0,
        p10: u8 = 0,
        p11: u8 = 0,
        p12: u8 = 0,
        p13: u8 = 0,
        p14: u8 = 0,
        p15: u8 = 0,
        p16: u8 = 0,
    };
    const document =
        \\{"first": [1], "midd\u006ce":"old","middle":{"x":2},"number":42,"last":true,"first":null,
        \\"exactly_13chr": [ 3 ],"fourteen_chars":"new"}
    ;
    try t.expectError(error.DuplicateField, tl.parse(R, t.allocator, document, .{}));
    inline for (.{ .use_first, .use_last }) |policy| {
        var bytes = document.*;
        const result = try tl.parse(R, t.allocator, &bytes, .{ .allocate = .alloc_always, .duplicate_field_behavior = policy });
        defer result.deinit();
        @memset(&bytes, '!');
        const row = result.value;
        try t.expectEqualStrings(if (policy == .use_first) "[1]" else "null", row.first.bytes);
        try t.expectEqualStrings(if (policy == .use_first) "\"old\"" else "{\"x\":2}", row.middle.bytes);
        try t.expectEqualStrings("true", row.last.bytes);
        try t.expectEqualStrings("[ 3 ]", row.exactly_13chr.bytes);
        try t.expectEqualStrings("\"new\"", row.fourteen_chars.bytes);
        try t.expectEqual(42, row.number);
    }
    try t.expectError(error.SyntaxError, tl.parse(R, t.allocator, "{\"first\":1,\"first\":[1,]}", .{ .duplicate_field_behavior = .use_first }));
}

test "worker pages outlive their producer and return only when the UI releases the result" {
    const Row = struct { text: []const u8 };
    const Job = struct {
        a: std.mem.Allocator,
        bytes: []const u8,
        out: ?json.Parsed(Row) = null,

        fn run(self: *@This()) void {
            self.out = tl.parse(Row, self.a, self.bytes, .{ .allocate = .alloc_always }) catch null;
        }
    };
    const talloc = t.allocator;
    var pages = tl.Pages.init(talloc);
    defer pages.deinit();
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(talloc);
    try bytes.appendSlice(talloc, "{\"text\":\"");
    try bytes.appendNTimes(talloc, 'x', 1 << 20);
    try bytes.appendSlice(talloc, "\"}");
    var first: Job = .{ .a = pages.allocator(), .bytes = bytes.items };
    const producer = try std.Thread.spawn(.{}, Job.run, .{&first});
    producer.join();
    const old = first.out orelse return error.MissingWorkerResult;
    defer old.deinit();
    @memset(bytes.items[9..][0 .. 1 << 20], 'y');
    const next = try tl.parse(Row, pages.allocator(), bytes.items, .{ .allocate = .alloc_always });
    defer next.deinit();
    @memset(bytes.items, 0);
    try t.expectEqual(1 << 20, next.value.text.len);
    try t.expectEqual(1 << 20, old.value.text.len);
    try t.expectEqual('x', old.value.text[0]);
    try t.expectEqual('y', next.value.text[0]);
    try t.expectEqual('x', old.value.text[old.value.text.len - 1]);
}

test "a previous vector length is only a capacity hint for the next array" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var raw: std.ArrayList(u8) = .empty;
    try raw.append(a, '[');
    for ([_]usize{ 250, 320, 1, 0, 327, 80, 511 }, 0..) |size, index| {
        if (index != 0) try raw.append(a, ',');
        try raw.append(a, '[');
        for (0..size) |i| {
            if (i != 0) try raw.append(a, ',');
            try raw.appendSlice(a, switch (i % 4) {
                0 => "-0.00E+02",
                1 => "0.00987654321",
                2 => "1E-12",
                else => "0.1111",
            });
        }
        try raw.append(a, ']');
    }
    try raw.append(a, ']');
    const M = [][]f64;
    const ref = try json.parseFromSliceLeaky(M, a, raw.items, .{});
    const result = try tl.parse(M, t.allocator, raw.items, .{ .allocate = .alloc_always });
    defer result.deinit();
    try t.expectEqual(ref.len, result.value.len);
    for (ref, result.value) |expected, got| try t.expectEqualSlices(u8, std.mem.sliceAsBytes(expected), std.mem.sliceAsBytes(got));
}

test "decimal capacity estimates tolerate changing density and unrelated trailing fields" {
    const R = struct { values: []const f64, end: []const u8 };
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Both underestimates and overestimates must preserve every number
    // and stop at the real delimiter. Include the bounded lookahead limit.
    for ([_]usize{ 4, 513, 2800, 9000 }, 0..) |n, pass| {
        _ = arena.reset(.retain_capacity);
        var raw: std.ArrayList(u8) = .empty;
        try raw.appendSlice(a, "{\"values\":[");
        for (0..n) |i| {
            if (i != 0) try raw.append(a, ',');
            const token = if ((i < 64) == (pass % 2 == 0)) "1" else "-0.000000720319";
            try raw.appendSlice(a, token);
        }
        try raw.appendSlice(a, "],\"end\":\"");
        const tail: usize = if (pass < 2) 32000 else 70000;
        try raw.appendNTimes(a, 'x', tail);
        try raw.appendSlice(a, "\"}");
        const ref = try json.parseFromSliceLeaky(R, a, raw.items, .{});
        const r = try tl.parse(R, t.allocator, raw.items, .{ .allocate = .alloc_always });
        defer r.deinit();
        try t.expectEqualSlices(u8, std.mem.sliceAsBytes(ref.values), std.mem.sliceAsBytes(r.value.values));
        try t.expectEqualStrings(ref.end, r.value.end);
    }
}
