//! Typed, complete-input JSON for timeline records and bounded IPC pages.
//! Source is the token adapter for visitors and custom jsonParse methods.
//! Result memory belongs to the caller, never to scanner scratch.
//! Recursive typed records allow 128 nested pointer/array edges. Dynamic
//! and skipped JSON use explicit stacks for deeply nested input.
const std = @import("std");
const Allocator = std.mem.Allocator;
const json = std.json;
const Scanner = json.Scanner;
const strings = @import("timeline_json/strings.zig");
const decoder = @import("timeline_json/decoder.zig");
pub const String = strings.String;
pub const Pages = @import("timeline_json/pages.zig");
pub const enableAcceleration = @import("timeline_json/cpu.zig").enable;
const Arena = std.heap.ArenaAllocator;

pub const Source = struct {
    scanner: Scanner,
    pub const NextError = Scanner.NextError;
    pub const AllocError = Scanner.AllocError;
    pub const PeekError = Scanner.PeekError;
    pub const SkipError = Scanner.SkipError;

    pub fn init(a: Allocator, bytes: []const u8) Source {
        return .{ .scanner = Scanner.initCompleteInput(a, bytes) };
    }

    pub fn deinit(self: *Source) void {
        self.scanner.deinit();
    }

    pub fn enableDiagnostics(self: *Source, diagnostics: *json.Diagnostics) void {
        self.scanner.enableDiagnostics(diagnostics);
    }

    pub fn saveDiagnostics(self: *const Source) void {
        self.scanner.saveDiagnostics();
    }

    pub fn next(self: *Source) NextError!json.Token {
        return self.scanner.next();
    }

    pub fn peekNextTokenType(self: *Source) PeekError!json.TokenType {
        return self.scanner.peekNextTokenType();
    }

    fn stringValue(self: *Source) Scanner.Error!?String {
        const s = &self.scanner;
        const ty = s.peekNextTokenType() catch |err| switch (err) {
            error.BufferUnderrun => unreachable,
            else => |e| return e,
        };
        // Only complete string values take this path. Never intercept a
        // partial token or key, whose closing quote requires a colon.
        if (ty != .string or s.state != .value) return null;
        const result = try strings.scan(s.input[s.cursor + 1 ..]);
        s.cursor += result.bytes.len + 2;
        s.state = .post_value;
        return result;
    }

    pub fn nextAllocMax(self: *Source, a: Allocator, when: Scanner.AllocWhen, max_len: usize) AllocError!json.Token {
        // The fast paths advance the cursor in bulk. Let the scanner track
        // line starts and the exact offset of invalid escapes when requested.
        if (self.scanner.diagnostics != null) return self.scanner.nextAllocMax(a, when, max_len);
        if (try self.stringValue()) |s| {
            if (s.len > max_len) return error.ValueTooLong;
            if (when == .alloc_if_needed and s.len == s.bytes.len) return .{ .string = s.bytes };
            return .{ .allocated_string = try s.decode(a) };
        }
        return self.scanner.nextAllocMax(a, when, max_len);
    }

    pub fn nextAlloc(self: *Source, a: Allocator, when: Scanner.AllocWhen) AllocError!json.Token {
        return self.nextAllocMax(a, when, self.scanner.input.len);
    }

    pub fn skipValue(self: *Source) SkipError!void {
        const s = &self.scanner;
        const ty = s.peekNextTokenType() catch |err| switch (err) {
            error.BufferUnderrun => unreachable,
            else => |e| return e,
        };
        switch (ty) {
            .array_end, .object_end, .end_of_document => return error.SyntaxError,
            else => {},
        }
        // Scanner.skipValue requires a value token even on malformed input.
        if (s.diagnostics != null) return s.skipValue();
        if (s.state == .value) {
            if (try @import("timeline_json/skip.zig").length(s.input[s.cursor..])) |len| {
                s.cursor += len;
                s.state = .post_value;
                return;
            }
        }
        const depth = s.stackHeight();
        while (true) {
            if (try self.stringValue() != null) {
                if (s.stackHeight() == depth) return;
                continue;
            }
            // The scanner still owns punctuation, partial tokens and the
            // nesting stack. Stop exactly at the end of this value, before
            // any whitespace or comma belonging to its parent.
            const token = s.next() catch |err| switch (err) {
                error.BufferUnderrun => unreachable,
                else => |e| return e,
            };
            switch (token) {
                .array_end, .object_end, .number, .string, .true, .false, .null => if (s.stackHeight() == depth) return,
                .end_of_document => return error.UnexpectedEndOfInput,
                else => {},
            }
        }
    }
};

fn resolve(opts: json.ParseOptions, len: usize) json.ParseOptions {
    var out = opts;
    if (out.max_value_len == null) out.max_value_len = len;
    if (out.allocate == null) out.allocate = .alloc_if_needed;
    return out;
}

/// One allocation for the arena header and a small message's result bytes.
/// Additional arena blocks still use the caller's allocator. A Parsed
/// releases the arena header through its child allocator last.
const SmallPage = struct {
    arena: Arena,
    size: usize,
    extra: std.heap.BufferFirstAllocator,

    const Align = std.mem.Alignment;
    const table = Allocator.VTable{ .alloc = alloc, .resize = resize, .remap = remap, .free = free };

    // Wide records with arrays and dynamic values commonly need small
    // lists and object maps too. Back the arena with the inline space so
    // callers can grow parsed containers with Parsed.arena.allocator().
    fn extraSize(comptime T: type) usize {
        if (@sizeOf(T) < 512) return 0;
        inline for (@typeInfo(T).@"struct".field_types) |E| {
            if (E == json.Value or (@typeInfo(E) == .pointer and @typeInfo(E).pointer.size == .slice and
                @typeInfo(E).pointer.child != u8)) return 3 << 10;
        }
        return 0;
    }

    fn init(comptime T: type, a: Allocator, len: usize) Allocator.Error!*SmallPage {
        const end = @sizeOf(SmallPage) + len + decoder.compact_spare;
        const capacity = end + extraSize(T);
        const mem = a.rawAlloc(capacity, .of(SmallPage), @returnAddress()) orelse return error.OutOfMemory;
        const self: *SmallPage = @ptrCast(@alignCast(mem));
        self.* = .{
            .arena = .init(.{ .ptr = self, .vtable = &table }),
            .size = capacity,
            .extra = .init(mem[end..capacity], a),
        };
        return self;
    }

    fn storage(self: *SmallPage, comptime T: type) []u8 {
        return @as([*]u8, @ptrCast(self))[@sizeOf(SmallPage) .. self.size - extraSize(T)];
    }

    fn alloc(ptr: *anyopaque, len: usize, alignment: Align, ra: usize) ?[*]u8 {
        const self: *SmallPage = @ptrCast(@alignCast(ptr));
        return self.extra.allocator().rawAlloc(len, alignment, ra);
    }

    fn resize(ptr: *anyopaque, buf: []u8, alignment: Align, len: usize, ra: usize) bool {
        const self: *SmallPage = @ptrCast(@alignCast(ptr));
        return self.extra.allocator().rawResize(buf, alignment, len, ra);
    }

    fn remap(ptr: *anyopaque, buf: []u8, alignment: Align, len: usize, ra: usize) ?[*]u8 {
        const self: *SmallPage = @ptrCast(@alignCast(ptr));
        return self.extra.allocator().rawRemap(buf, alignment, len, ra);
    }

    fn free(ptr: *anyopaque, buf: []u8, alignment: Align, ra: usize) void {
        const self: *SmallPage = @ptrCast(@alignCast(ptr));
        if (@intFromPtr(buf.ptr) == @intFromPtr(&self.arena)) {
            self.extra.fallback_allocator.rawFree(@as([*]u8, @ptrCast(self))[0..self.size], .of(SmallPage), ra);
        } else self.extra.allocator().rawFree(buf, alignment, ra);
    }
};

fn newArena(a: Allocator) !*Arena {
    const arena = try a.create(Arena);
    arena.* = .init(a);
    return arena;
}

fn freeArena(arena: *Arena) void {
    const backing = arena.child_allocator;
    arena.deinit();
    backing.destroy(arena);
}

/// A single consumer may have several live results. Only a returned arena
/// may be reused. Keep one idle arena, dropping oversized pages entirely.
/// The pool must outlive its results and is local to one worker.
pub const Pool = struct {
    backing: Allocator,
    max_idle_bytes: usize,
    idle: ?*Arena = null,

    pub fn init(backing: Allocator, max_idle_bytes: usize) Pool {
        return .{ .backing = backing, .max_idle_bytes = max_idle_bytes };
    }

    pub fn deinit(self: *Pool) void {
        if (self.idle) |arena| freeArena(arena);
        self.* = undefined;
    }

    pub fn idleBytes(self: *const Pool) usize {
        return if (self.idle) |arena| arena.queryCapacity() else 0;
    }

    pub fn Result(comptime T: type) type {
        return struct {
            value: T,
            arena: *Arena,
            pool: *Pool,

            pub fn deinit(self: @This()) void {
                self.pool.release(self.arena);
            }
        };
    }

    fn release(self: *Pool, arena: *Arena) void {
        if (self.idle != null or arena.queryCapacity() > self.max_idle_bytes or
            self.max_idle_bytes == 0 or !arena.reset(.retain_capacity)) return freeArena(arena);
        self.idle = arena;
    }

    /// Always copy strings. The caller can release the input immediately.
    pub fn parseOwned(self: *Pool, comptime T: type, bytes: []const u8, options: json.ParseOptions) !Result(T) {
        const arena = self.idle orelse try newArena(self.backing);
        self.idle = null;
        errdefer freeArena(arena);
        var opts = options;
        opts.allocate = .alloc_always;
        return .{ .pool = self, .arena = arena, .value = try decoder.decode(T, arena.allocator(), bytes, resolve(opts, bytes.len), true, {}) };
    }
};

/// With alloc_if_needed (the default), keep the input alive and immutable
/// until the last use of the result. With alloc_always the result owns it all.
/// Keep the Parsed header alive for struct roots. A compact record can hold
/// data next to that header. Array and optional roots retain ordinary arena
/// storage so AppStore can move a timeline arena out of the Parsed wrapper.
pub fn parse(comptime T: type, a: Allocator, bytes: []const u8, opts: json.ParseOptions) !json.Parsed(T) {
    if (@typeInfo(T) == .@"struct" and decoder.compact(bytes.len) and opts.allocate == .alloc_always) {
        const page = try SmallPage.init(T, a, bytes.len);
        errdefer freeArena(&page.arena);
        return .{
            .arena = &page.arena,
            .value = try decoder.decodeBuffer(T, page.arena.allocator(), bytes, resolve(opts, bytes.len), true, {}, page.storage(T)),
        };
    }
    const arena = try newArena(a);
    errdefer freeArena(arena);
    return .{ .arena = arena, .value = try decoder.decode(T, arena.allocator(), bytes, resolve(opts, bytes.len), true, {}) };
}

pub fn parseLeaky(comptime T: type, a: Allocator, bytes: []const u8, opts: json.ParseOptions) !T {
    return decoder.decode(T, a, bytes, resolve(opts, bytes.len), false, {});
}

/// Decode an owned record directly into a cache. For top-level []const u8
/// fields, sink.storeString(comptime name, validated_string) must return an
/// owned or interned slice. Other fields, including nested data, use arena.
pub fn parseRecordLeaky(comptime T: type, arena: Allocator, bytes: []const u8, options: json.ParseOptions, sink: anytype) !T {
    var opts = resolve(options, bytes.len);
    opts.allocate = .alloc_always;
    return decoder.decode(T, arena, bytes, opts, false, sink);
}

test {
    _ = Pages;
    _ = @import("timeline_json/tests.zig");
}

test "missing values cannot be skipped when diagnostics are enabled" {
    const t = std.testing;
    for ([_]struct { input: []const u8, expected: anyerror }{
        .{ .input = "{\"extra\"", .expected = error.UnexpectedEndOfInput },
        .{ .input = "{\"extra\":", .expected = error.UnexpectedEndOfInput },
        .{ .input = "{\"extra\":}", .expected = error.SyntaxError },
        .{ .input = "{\"extra\":]", .expected = error.SyntaxError },
    }) |case| {
        var source = Source.init(t.allocator, case.input);
        defer source.deinit();
        var diagnostics: json.Diagnostics = .{};
        try t.expectError(case.expected, json.parseFromTokenSource(struct {}, t.allocator, &source, .{
            .ignore_unknown_fields = true,
            .diagnostics = &diagnostics,
        }));
    }
    for ([_][]const u8{ "null", "[]", "{}" }) |input| {
        var source = Source.init(t.allocator, input);
        defer source.deinit();
        var diagnostics: json.Diagnostics = .{};
        source.enableDiagnostics(&diagnostics);
        _ = try source.next();
        try t.expectError(error.SyntaxError, source.skipValue());
    }
}

test "std.json diagnostics follow skipped lines and malformed strings in a timeline source" {
    const t = std.testing;
    const Record = struct { text: []const u8 };
    const input =
        \\{"extra": [
        \\  1,
        \\  2
        \\], "text":"bad\q"}
    ;
    var expected: json.Diagnostics = .{};
    try t.expectError(error.SyntaxError, json.parseFromSlice(Record, t.allocator, input, .{
        .ignore_unknown_fields = true,
        .diagnostics = &expected,
    }));
    var source = Source.init(t.allocator, input);
    defer source.deinit();
    var actual: json.Diagnostics = .{};
    try t.expectError(error.SyntaxError, json.parseFromTokenSource(Record, t.allocator, &source, .{
        .ignore_unknown_fields = true,
        .diagnostics = &actual,
    }));
    try t.expectEqual(expected.getLine(), actual.getLine());
    try t.expectEqual(expected.getColumn(), actual.getColumn());
    try t.expectEqual(expected.getByteOffset(), actual.getByteOffset());
}

test "fast timeline strings agree with std.json across vector edges, UTF-8 and UTF-16" {
    const t = std.testing;
    const Row = struct { Text: []const u8, Seq: i64, Status: ?[]const u8 = null };
    const opts = json.ParseOptions{ .ignore_unknown_fields = true, .duplicate_field_behavior = .use_last, .allocate = .alloc_always };
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (0..98) |n| {
        _ = arena.reset(.retain_capacity);
        var bytes: std.ArrayList(u8) = .empty;
        try bytes.appendSlice(a, "[{\"Text\":\"");
        try bytes.appendNTimes(a, 'a', n);
        try bytes.appendSlice(a,
            \\\"\\\r\t\/\f\b\n这是中文🚀","Seq":1,"Unknown":{"Text":"hidden"},"Status":null},{"Text":"old","Text":"\ud83d\ude03\u0061","Seq":-8}]
        );
        const got = try parseLeaky([]const Row, a, bytes.items, opts);
        const wanted = try json.parseFromSliceLeaky([]const Row, a, bytes.items, opts);
        try t.expectEqualDeep(wanted, got);
    }
}

test "fast timeline strings reject invalid ignored values and respect ownership and limits" {
    const t = std.testing;
    const Row = struct { Seq: i64 = 0 };
    for ([_][]const u8{
        "{\"x\":\"no\x1f\"}", "{\"x\":\"\xc0\xaf\"}", "{\"x\":\"\\q\"}", "{\"x\":\"\\ud800\"}",
        "{\"x\":\"truncated", "{\"x\":\"a\" 2}",      "{\"x\":\"\\",     "{\"Seq\":1,\"Seq\":2}",
    }) |bad| {
        if (parse(Row, t.allocator, bad, .{ .ignore_unknown_fields = true })) |v| {
            v.deinit();
            return error.AcceptedInvalidJSON;
        } else |_| {}
    }
    const input = "\"0123456789abcdef\"";
    const borrowed = try parse([]const u8, t.allocator, input, .{});
    defer borrowed.deinit();
    try t.expectEqual(@intFromPtr(input.ptr + 1), @intFromPtr(borrowed.value.ptr));
    try t.expectError(error.ValueTooLong, parse([]const u8, t.allocator, input, .{ .max_value_len = 8 }));
}

test "randomized long strings and malformed escapes match std.json" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pieces = [_][]const u8{
        "a",    "xyz",      "0123456789",
        "测试",
        "Ω",
        "🚀",
        "\x7f", "\xc2\x80", "\xed\x9f\xbf",
        "\\\"", "\\\\",     "\\/",
        "\\b",  "\\f",      "\\n",
        "\\r",  "\\t",      &@as([38]u8, @splat('\\')),
    };
    const malformed = [_][]const u8{ "\\x", "\\\x01", "\x1e", "\xc0\x80", "\x80", "\xed\xa0\x80", "\xf4\x90\x80\x80" };
    var state: u64 = 0x32c5_8e14_4f12_acfb;
    var input: [2048]u8 = undefined;
    for (0..1024) |n| {
        _ = arena.reset(.retain_capacity);
        input[0] = '"';
        const pivot = 1 + n % 96;
        @memset(input[1..pivot], 'A');
        var pos = pivot;
        if (n % 4 == 3) {
            const bad = malformed[(n / 4) % malformed.len];
            @memcpy(input[pos..][0..bad.len], bad);
            pos += bad.len;
        }
        const end = pivot + 64 + n % 723;
        while (pos < end) {
            state = state *% 6364136223846793005 +% 1;
            const item = pieces[(state >> 32) % pieces.len];
            @memcpy(input[pos..][0..item.len], item);
            pos += item.len;
        }
        input[pos] = '"';
        const raw = input[0 .. pos + 1];
        const opts: json.ParseOptions = .{ .allocate = .alloc_always };
        const got = parseLeaky([]const u8, a, raw, opts);
        if (json.parseFromSliceLeaky([]const u8, a, raw, opts)) |expected| {
            try t.expectEqualStrings(expected, try got);
        } else |_| {
            if (got) |_| return error.AcceptedInvalidJSON else |_| {}
        }
    }
}

test "validate UTF-8 lead and continuation ranges across vector boundaries" {
    const t = std.testing;
    var bytes: [128]u8 = undefined;
    for (0..96) |offset| {
        for ([_][]const u8{
            "\xc0\x80",         "\xc1\xbf",         "\xc2\x80",         "\xdf\xbf",         "\xe0\x9f\xbf",     "\xe0\xa0\x80",
            "\xed\x9f\xbf",     "\xed\xa0\x80",     "\xee\x80\x80",     "\xef\xbf\xbf",     "\xf0\x8f\xbf\xbf", "\xf0\x90\x80\x80",
            "\xf1\x80\xbf\x80", "\xf4\x8f\xbf\xbf", "\xf4\x90\x80\x80", "\xf5\x80\x80\x80", "\xff",             "\x80",
            "\xe1\xc2\x80",     "\xf4\x8f",         "\xe1\x80",         "\xc2",
        }) |seq| {
            @memset(&bytes, 'a');
            @memcpy(bytes[offset..][0..seq.len], seq);
            try t.expectEqual(std.unicode.utf8ValidateSlice(&bytes), strings.validUtf8(&bytes));
            const tail = bytes[0 .. offset + seq.len];
            try t.expectEqual(std.unicode.utf8ValidateSlice(tail), strings.validUtf8(tail));
        }
    }
}
