//! Complete-input decoder for typed timeline records. The cursor always
//! points at an unconsumed byte. Unknown fields and the token adapter share
//! the same iterative, validating skip.
const std = @import("std");
const json = std.json;
const strings = @import("strings.zig");
const numbers = @import("numbers.zig");
const Source = @import("../timeline_json.zig").Source;
const Allocator = std.mem.Allocator;
const Error = json.ParseError(Source) || error{NestingTooDeep};

// Enough tail room for singleton records in short IPC messages. Less common
// arrays and larger structs always have the caller's arena as a fallback.
pub const compact_spare = 640;
pub inline fn compact(n: usize) bool {
    return n > 32 and n <= 2048;
}

pub inline fn decode(comptime T: type, a: Allocator, bytes: []const u8, opts: json.ParseOptions, buffered: bool, sink: anytype) Error!T {
    return decodeBuffer(T, a, bytes, opts, buffered, sink, &.{});
}

pub inline fn decodeBuffer(comptime T: type, a: Allocator, bytes: []const u8, opts: json.ParseOptions, buffered: bool, sink: anytype, initial: []u8) Error!T {
    var scratch_buf: [384]u8 = undefined;
    var scratch = std.heap.BufferFirstAllocator.init(&scratch_buf, a);
    var p = Parser{
        .rest = bytes,
        .a = a,
        .scratch = scratch.allocator(),
        .opts = opts,
        .buffered = buffered and opts.allocate == .alloc_always,
    };
    if (p.buffered and compact(bytes.len))
        p.storage = if (initial.len != 0) initial else try strings.reserve(p.a, bytes.len + compact_spare);
    p.space();
    const record = @typeInfo(T) == .@"struct" and !@typeInfo(T).@"struct".is_tuple and
        !@hasDecl(T, "json_raw") and !std.meta.hasFn(T, "jsonParse");
    const result = if (@TypeOf(sink) != void or record) try p.object(T, sink) else try p.value(T);
    p.space();
    if (p.rest.len != 0) return error.SyntaxError;
    return result;
}

// Keep the first two backing arena nodes below 1 MiB with room for array
// elements and metadata. A single long string always remains contiguous.
pub const string_block_size = 248 << 10;

const Parser = struct {
    rest: []const u8,
    a: Allocator,
    scratch: Allocator,
    opts: json.ParseOptions,
    buffered: bool,
    storage: []u8 = &.{},
    indirections: usize = 0,
    last_fraction_count: usize = 0,

    // Only pointer and slice edges can make a typed schema recursive.
    // Dynamic and ignored subtrees already have iterative readers.
    fn enter(p: *Parser) Error!void {
        if (p.indirections == 128) return error.NestingTooDeep;
        p.indirections += 1;
    }

    inline fn space(p: *Parser) void {
        if (p.rest.len != 0 and p.rest[0] > 32) return;
        while (p.rest.len > 0) switch (p.rest[0]) {
            ' ', '\r', '\n', '\t' => p.rest = p.rest[1..],
            else => break,
        };
    }

    inline fn take(p: *Parser, c: u8) bool {
        if (p.rest.len == 0 or p.rest[0] != c) return false;
        p.rest = p.rest[1..];
        return true;
    }

    inline fn expect(p: *Parser, c: u8) Error!void {
        if (!p.take(c)) return if (p.rest.len == 0) error.UnexpectedEndOfInput else error.SyntaxError;
    }

    inline fn more(p: *Parser, end: u8) Error!bool {
        if (p.take(',')) {
            p.space();
            return true;
        }
        p.space();
        if (p.take(end)) return false;
        try p.expect(',');
        p.space();
        return true;
    }

    fn literal(p: *Parser, comptime word: []const u8) Error!void {
        if (p.rest.len < word.len) return error.UnexpectedEndOfInput;
        if (!std.mem.eql(u8, word, p.rest[0..word.len])) return error.SyntaxError;
        p.rest = p.rest[word.len..];
    }

    inline fn skip(p: *Parser) Error!void {
        if (@import("skip.zig").smallObject(p.rest)) |n| {
            p.rest = p.rest[n..];
            return;
        }
        if (try @import("skip.zig").length(p.rest)) |n| {
            p.rest = p.rest[n..];
            return;
        }
        var src = Source.init(p.scratch, p.rest);
        defer src.deinit();
        try src.skipValue();
        p.rest = p.rest[src.scanner.cursor..];
    }

    /// Use the standard implementation for uncommon type rules and exact
    /// numeric conversions. Custom token readers keep the fast string skip.
    fn fallback(p: *Parser, comptime T: type) Error!T {
        var src = Source.init(p.scratch, p.rest);
        defer src.deinit();
        const custom = comptime std.meta.hasFn(T, "jsonParse") and
            @typeInfo(@TypeOf(T.jsonParse)).@"fn".param_types[1] == null;
        const v = if (custom)
            try json.innerParse(T, p.a, &src, p.opts)
        else
            try json.innerParse(T, p.a, &src.scanner, p.opts);
        p.rest = p.rest[src.scanner.cursor..];
        return v;
    }

    // Strings consume the front. Singletons can use space at the back only
    // if a speculative copy of the entire remaining input would still fit.
    inline fn one(p: *Parser, comptime E: type) Error!*E {
        if (@sizeOf(E) != 0 and p.buffered and p.storage.len -| p.rest.len >= @sizeOf(E) + @alignOf(E) - 1) {
            const base = @intFromPtr(p.storage.ptr);
            const offset = std.mem.alignBackward(usize, base + p.storage.len - @sizeOf(E), @alignOf(E)) - base;
            const obj: *E = @ptrCast(@alignCast(p.storage[offset..].ptr));
            p.storage.len = offset;
            return obj;
        }
        return p.a.create(E);
    }

    fn value(p: *Parser, comptime T: type) Error!T {
        if (p.rest.len == 0) return error.UnexpectedEndOfInput;
        if (T == json.Value) return p.dynamic(0);
        switch (@typeInfo(T)) {
            .bool => switch (p.rest[0]) {
                't' => {
                    try p.literal("true");
                    return true;
                },
                'f' => {
                    try p.literal("false");
                    return false;
                },
                else => return error.UnexpectedToken,
            },
            .optional => |opt| {
                if (p.rest[0] == 'n') {
                    try p.literal("null");
                    return null;
                }
                return try p.value(opt.child);
            },
            .int => {
                if (numbers.integer(T, p.rest)) |n| {
                    p.rest = p.rest[n.len..];
                    return n.value;
                }
            },
            .float => if (T == f64) {
                if (numbers.decimal(p.rest)) |n| {
                    p.rest = p.rest[n.len..];
                    return n.value;
                }
            },
            .@"struct" => |info| {
                // Raw wrappers opt in with their minimum ownership rule.
                // Preserve their original spelling, including nested whitespace.
                if (@hasDecl(T, "json_raw")) {
                    const input = p.rest;
                    if (input[0] == '"') {
                        const n = strings.line(input[1..]) orelse (try strings.scan(input[1..])).bytes.len;
                        p.rest = input[n + 2 ..];
                    } else if (input[0] == 'f') {
                        try p.literal("false");
                    } else if (input[0] == 't') {
                        try p.literal("true");
                    } else try p.skip();
                    const b = input[0 .. input.len - p.rest.len];
                    if (T.json_raw == .alloc_if_needed and p.opts.allocate == .alloc_if_needed) return .{ .bytes = b };
                    if (p.buffered and p.storage.len >= b.len) {
                        const target = p.storage[0..b.len];
                        if (b.len <= 64 and input.len >= 64 and p.storage.len >= 64)
                            p.storage[0..64].* = input[0..64].*
                        else
                            @memcpy(target, b);
                        p.storage = p.storage[b.len..];
                        return .{ .bytes = target };
                    }
                    const owned = try strings.reserve(p.a, b.len);
                    @memcpy(owned, b);
                    return .{ .bytes = owned };
                }
                if (!info.is_tuple and !std.meta.hasFn(T, "jsonParse")) return p.object(T, {});
            },
            .pointer => |ptr| switch (ptr.size) {
                .one => {
                    try p.enter();
                    defer p.indirections -= 1;
                    const child = try p.one(ptr.child);
                    child.* = try p.value(ptr.child);
                    return child;
                },
                .slice => if (ptr.sentinel() == null) {
                    if (ptr.child == u8 and p.rest[0] == '"') {
                        const text = try p.string(!ptr.attrs.@"const");
                        // A mutable destination always forces a copy.
                        return if (ptr.attrs.@"const") text else @constCast(text);
                    }
                    try p.enter();
                    defer p.indirections -= 1;
                    return p.slice(ptr.child);
                },
                else => {},
            },
            else => {},
        }
        return p.fallback(T);
    }

    fn longPrefix(input: []const u8) bool {
        const prefix = input[0..256];
        const quote = std.mem.findScalar(u8, prefix, '"') orelse return true;
        if (quote == 0 or prefix[quote - 1] != '\\') return false;
        // A quote in an escaped path or code snippet may be a literal.
        return if (strings.scan(prefix)) |_| false else |err| err == error.UnexpectedEndOfInput;
    }

    // Try one contiguous block. If a string crosses its end, validate the
    // full token and allocate exactly its decoded length in the arena.
    fn partial(p: *Parser, input: []const u8) Error![]const u8 {
        if (p.storage.len < 8192) p.storage = try strings.reserve(p.a, @min(string_block_size, input.len));
        const s = strings.scanInto(input[0..p.storage.len], p.storage) catch |err| {
            if (err != error.UnexpectedEndOfInput or input.len == p.storage.len) return err;
            const token = try strings.scan(input);
            if (token.len > p.opts.max_value_len.?) return error.ValueTooLong;
            p.rest = input[token.bytes.len + 1 ..];
            p.storage = &.{};
            return token.decode(p.a);
        };
        if (s.len > p.opts.max_value_len.?) return error.ValueTooLong;
        p.rest = input[s.bytes.len + 1 ..];
        const out = p.storage[0..s.len];
        p.storage = p.storage[s.len..];
        return out;
    }

    fn earlyEscape(input: []const u8) bool {
        if (input.len < 128) return false;
        const text = input[0..128];
        const n = std.mem.findScalar(u8, text, '\\') orelse return false;
        return std.mem.findScalar(u8, text[0..n], '"') == null;
    }

    fn string(p: *Parser, force_copy: bool) Error![]const u8 {
        try p.expect('"');
        const input = p.rest;
        if (input.len == 0) return error.UnexpectedEndOfInput;
        // Dynamic objects also contain many short keys. Resolve a complete
        // plain value before looking ahead for an escaped run.
        if (!force_copy and p.opts.allocate == .alloc_if_needed) {
            if (strings.short(input)) |n| {
                if (n > p.opts.max_value_len.?) return error.ValueTooLong;
                p.rest = input[n + 1 ..];
                return input[0..n];
            }
        }
        // Defer reserving storage until we see either a small message or a
        // long string. A projection that skips a large payload must not
        // allocate its size just to return an ID or a few numbers.
        if (p.buffered and p.storage.len == 0 and input.len <= p.opts.max_value_len.? and
            (input.len <= 2048 or (input.len <= 16 << 20 and longPrefix(input))))
        {
            // Leave room for small child structs in the same arena node.
            // Only the string prefix is reserved for speculative writes.
            const spare: usize = if (input.len <= 2048) 256 else 0;
            const split = input.len >= 600 << 10 and std.mem.findScalar(u8, input[0 .. 32 << 10], '"') != null;
            const size = if (split) string_block_size else input.len;
            const buf = try strings.reserve(p.a, size + spare);
            if (spare != 0) _ = p.a.resize(buf, size);
            p.storage = buf[0..size];
        }
        // A short escaped ID in front of a large ignored payload should
        // allocate just the decoded ID. Unescaped values still borrow input.
        const escaped = !p.buffered and p.opts.allocate == .alloc_if_needed and
            input.len <= 2 << 20 and input.len <= p.opts.max_value_len.? and
            (p.storage.len != 0 or (earlyEscape(input) and (input.len <= 4096 or longPrefix(input))));
        if (escaped and p.storage.len == 0) p.storage = try strings.reserve(p.a, input.len);
        if (p.storage.len != 0 and (p.buffered or escaped)) {
            if (input.len > p.storage.len) return p.partial(input);
            const s = try strings.scanInto(input, p.storage);
            if (s.len > p.opts.max_value_len.?) return error.ValueTooLong;
            p.rest = input[s.bytes.len + 1 ..];
            if (!force_copy and !p.buffered and s.len == s.bytes.len) return s.bytes;
            const result = p.storage[0..s.len];
            p.storage = p.storage[s.len..];
            return result;
        }
        const s = try strings.scan(input);
        if (s.len > p.opts.max_value_len.?) return error.ValueTooLong;
        p.rest = input[s.bytes.len + 1 ..];
        if (!force_copy and p.opts.allocate == .alloc_if_needed and s.len == s.bytes.len) return s.bytes;
        return try s.decode(p.a);
    }

    inline fn field(p: *Parser, comptime T: type) Error!usize {
        try p.expect('"');
        if (strings.short(p.rest)) |n| {
            const name = p.rest[0..n];
            p.rest = p.rest[n + 1 ..];
            return Fields(T).find(name);
        }
        return p.longField(T);
    }

    fn longField(p: *Parser, comptime T: type) Error!usize {
        const s = try strings.scan(p.rest);
        p.rest = p.rest[s.bytes.len + 1 ..];
        if (s.len == s.bytes.len) return Fields(T).find(s.bytes);
        if (s.len > p.opts.max_value_len.?) return error.ValueTooLong;
        const key = try s.decode(p.scratch);
        defer p.scratch.free(key);
        return Fields(T).find(key);
    }

    fn literalKey(comptime name: []const u8) bool {
        for (name) |c| if (c < 32 or c >= 128 or c == '"' or c == '\\') return false;
        return true;
    }

    /// For wide schemas a four-byte prefix selects candidate fields. A
    /// match still requires the full literal key and both delimiters.
    inline fn prefixHash(chars: *const [4]u8) u6 {
        return @truncate((std.mem.readInt(u32, chars, .little) *% 0x9e3779b9) >> 26);
    }

    inline fn sameKey(input: []const u8, comptime literal_key: []const u8) bool {
        const n = literal_key.len;
        if (n <= 16 and @import("builtin").cpu.arch.endian() == .little and input.len >= 16) {
            const V = @Vector(16, u8);
            const expected: V = literal_key[0..n].* ++ @as([16 - n]u8, @splat(0));
            const matched: u16 = @bitCast(@as(V, input[0..16].*) == expected);
            const required: u16 = @truncate((@as(u32, 1) << n) - 1);
            return matched & required == required;
        }
        return std.mem.eql(u8, input[0..n], literal_key);
    }

    inline fn member(p: *Parser, comptime T: type) Error!usize {
        const names = @typeInfo(T).@"struct".field_names;
        if (names.len > 20 and names.len <= 128 and p.rest.len >= 6) {
            @setEvalBranchQuota(100000);
            const x = prefixHash(p.rest[1..5]);
            switch (x) {
                inline 0...63 => |h| {
                    inline for (names, 0..) |name, i| {
                        if (Fields(T).prefixes[i] == h) {
                            const prefix = "\"" ++ name ++ "\":";
                            if (p.rest.len >= prefix.len and sameKey(p.rest, prefix)) {
                                p.rest = p.rest[prefix.len..];
                                return i;
                            }
                        }
                    }
                },
            }
        }
        const id = try p.field(T);
        if (!p.take(':')) {
            p.space();
            try p.expect(':');
        }
        return id;
    }

    inline fn direct(p: *Parser, comptime T: type) Error!T {
        // Dynamic content in a typed record is often just text. Keep
        // arrays and objects on the dynamic reader, including byte arrays.
        if (T == json.Value and p.rest.len != 0 and p.rest[0] == '"')
            return .{ .string = try p.direct([]const u8) };
        if (@typeInfo(T) == .optional) {
            if (p.rest.len >= 4 and std.mem.eql(u8, p.rest[0..4], "null")) {
                p.rest = p.rest[4..];
                return null;
            }
            return try p.direct(@typeInfo(T).optional.child);
        }
        if (T == bool) {
            if (p.rest.len >= 4 and std.mem.eql(u8, p.rest[0..4], "true")) {
                p.rest = p.rest[4..];
                return true;
            }
            if (p.rest.len >= 5 and std.mem.eql(u8, p.rest[0..5], "false")) {
                p.rest = p.rest[5..];
                return false;
            }
        }
        if (T == i64 and p.rest.len > 1 and p.rest[0] -% '0' <= 9 and
            (p.rest[1] == '}' or p.rest[1] == ','))
        {
            const val = p.rest[0] - '0';
            p.rest = p.rest[1..];
            return val;
        }
        if (T == i64 and p.rest.len > 2 and p.rest[0] -% '1' < 9) {
            var x: i64 = p.rest[0] - '0';
            var i: usize = 1;
            while (i < @min(p.rest.len, 12) and p.rest[i] -% '0' < 10) : (i += 1)
                x = x * 10 + (p.rest[i] - '0');
            if (i < p.rest.len and (p.rest[i] == ',' or p.rest[i] == '}')) {
                p.rest = p.rest[i..];
                return x;
            }
        }
        if (T == []const u8 and p.rest.len > 0 and p.rest[0] == '"') {
            const input = p.rest[1..];
            if (p.opts.allocate == .alloc_if_needed) {
                if (strings.short(input)) |len| {
                    if (len > p.opts.max_value_len.?) return error.ValueTooLong;
                    p.rest = input[len + 1 ..];
                    return input[0..len];
                }
            }
            if (p.storage.len >= input.len and p.buffered and input.len != 0) {
                const str = try strings.scanInto(input, p.storage);
                if (str.len > p.opts.max_value_len.?) return error.ValueTooLong;
                p.rest = input[str.bytes.len + 1 ..];
                const data = p.storage[0..str.len];
                p.storage = p.storage[str.len..];
                return data;
            }
        }
        if (@typeInfo(T) == .@"struct" and @hasDecl(T, "json_raw")) return @call(.always_inline, Parser.value, .{ p, T });
        return p.value(T);
    }

    fn object(p: *Parser, comptime T: type, sink: anytype) Error!T {
        const info = @typeInfo(T).@"struct";
        const count = info.field_names.len;
        const F = Fields(T);
        // Large schemas may have many fields with one raw wrapper type.
        // Share the validating reader and dispatch only its destination.
        const Raw = comptime blk: {
            if (count > 16 and @TypeOf(sink) == void) {
                for (info.field_types) |E| {
                    if (@typeInfo(E) == .@"struct" and @hasDecl(E, "json_raw")) break :blk E;
                }
            }
            break :blk void;
        };
        if (!p.take('{')) return error.UnexpectedToken;
        p.space();
        var result: T = F.defaults;
        var seen: F.Bits = 0;
        if (!p.take('}')) members: {
            // Compact encoders usually emit members in declaration order.
            // For wide records try only the first field before lookup.
            if (@TypeOf(sink) == void) {
                inline for (info.field_names, info.field_types, 0..) |name, E, i| {
                    if (count > 20 and i > 0) break;
                    const prefix = "\"" ++ name ++ "\":";
                    const simple = comptime prefix.len <= 48 and literalKey(name);
                    if (simple and p.rest.len > prefix.len and std.mem.eql(u8, p.rest[0..prefix.len], prefix)) {
                        p.rest = p.rest[prefix.len..];
                        if (p.rest[0] <= 32) p.space();
                        @field(result, name) = try p.direct(E);
                        seen |= @as(F.Bits, 1) << i;
                        if (p.rest.len >= 2 and p.rest[0] == ',' and p.rest[1] == '"') p.rest = p.rest[1..] else if (!try p.more('}')) break :members;
                    }
                }
            }

            while (true) {
                const id = try p.member(T);

                if (p.rest.len != 0 and p.rest[0] <= 32) p.space();
                if (id == count) {
                    if (!p.opts.ignore_unknown_fields) return error.UnknownField;
                    try p.skip();
                } else if (count != 0) {
                    const bit = @as(F.Bits, 1) << @intCast(id);
                    const duplicate = seen & bit != 0;
                    if (duplicate and p.opts.duplicate_field_behavior == .@"error") return error.DuplicateField;
                    seen |= bit;
                    var raw_slot: ?*align(1) Raw = null;
                    switch (id) {
                        inline 0...count - 1 => |i| {
                            // use_first also type checks the redundant value.
                            const E = info.field_types[i];
                            if (Raw != void and E == Raw) {
                                raw_slot = &@field(result, info.field_names[i]);
                            } else {
                                const v = if (@TypeOf(sink) != void and E == []const u8 and p.take('"')) blk: {
                                    const s = try strings.scan(p.rest);
                                    if (s.len > p.opts.max_value_len.?) return error.ValueTooLong;
                                    p.rest = p.rest[s.bytes.len + 1 ..];
                                    break :blk try sink.storeString(info.field_names[i], s);
                                } else try p.direct(E);
                                if (!duplicate or p.opts.duplicate_field_behavior == .use_last)
                                    @field(result, info.field_names[i]) = v;
                            }
                        },
                        else => unreachable,
                    }
                    if (Raw != void) {
                        if (raw_slot) |slot| {
                            const v = try p.direct(Raw);
                            if (!duplicate or p.opts.duplicate_field_behavior == .use_last) slot.* = v;
                        }
                    }
                }
                if (p.rest.len >= 2 and p.rest[0] == ',' and p.rest[1] == '"') p.rest = p.rest[1..] else if (!try p.more('}')) break;
            }
        }
        if (seen & F.required != F.required) return error.MissingField;
        return result;
    }

    fn slice(p: *Parser, comptime E: type) Error![]E {
        if (!p.take('[')) return error.UnexpectedToken;
        p.space();
        if (p.take(']')) return &.{};
        var list: std.ArrayList(E) = .empty;
        // In compact messages, reserve a pair of records before decoding
        // nested contents. Further entries use normal geometric growth.
        if (@sizeOf(E) > 64 and @sizeOf(E) <= 2048 and p.rest.len > 512 and p.rest.len <= 2048)
            try list.ensureTotalCapacityPrecise(p.a, 2);
        // A short stream fragment often contains just one large record.
        // Avoid allocating another until a comma has appeared.
        if (@sizeOf(E) > 64 and @sizeOf(E) <= 2048 and p.rest.len <= 512) {
            const first = try p.value(E);
            if (!try p.more(']')) {
                const item = try p.one(E);
                item.* = first;
                return item[0..1];
            }
            try list.append(p.a, first);
        }
        // A bounded lookahead avoids abandoning growing arrays in small
        // arenas. No bytes are consumed. Delimiters still determine length.
        if (E == f64 and p.buffered and p.rest.len >= 1024) {
            // Equal-length vectors often arrive together. This is only a
            // capacity hint within this document. Always parse each element.
            if (p.last_fraction_count >= 128 and p.rest.len >= 2 * p.last_fraction_count) {
                try list.ensureTotalCapacityPrecise(p.a, p.last_fraction_count);
            } else if (floatCapacity(p.rest)) |capacity| {
                try list.ensureTotalCapacityPrecise(p.a, capacity);
            }
        }
        while (true) {
            if (E == f64 and p.rest.len >= 19) {
                try list.ensureUnusedCapacity(p.a, 1);
                const batch = numbers.fractions(p.rest, list.unusedCapacitySlice());
                if (batch.count != 0) {
                    list.items.len += batch.count;
                    p.rest = p.rest[batch.bytes..];
                    p.space();
                    continue;
                }
            }
            const slot = try list.addOne(p.a);
            slot.* = try p.direct(E);
            if (!try p.more(']')) break;
        }
        if (E == f64) p.last_fraction_count = @min(8192, list.items.len);
        return list.toOwnedSlice(p.a);
    }

    // A sample is enough to reserve space. Do not count every delimiter
    // just to visit it again during conversion. A short list at the start
    // of a large document should not reserve for the document's payload.
    fn floatCapacity(input: []const u8) ?usize {
        if (input.len < 1024 or std.mem.findScalar(u8, input[0..1024], ']') != null) return null;
        const sample = input[0..128];
        const commas = std.mem.countScalar(u8, sample, ',');
        if (commas == 0) return null;
        const span = if (input.len < 32 << 10)
            input.len
        else
            1024 + (std.mem.findScalar(u8, input[1024..@min(input.len, 64 << 10)], ']') orelse return null);
        return @min(8192, 1 + span * (commas + 1) / sample.len);
    }

    fn dynamic(p: *Parser, depth: usize) Error!json.Value {
        if (p.rest.len == 0) return error.UnexpectedEndOfInput;
        // The standard Value reader uses an explicit stack. Hand very deep
        // structures to it rather than growing the worker stack unboundedly.
        if (depth == 24) return p.fallback(json.Value);
        switch (p.rest[0]) {
            'n' => {
                try p.literal("null");
                return .null;
            },
            't', 'f' => return .{ .bool = try p.value(bool) },
            '"' => return .{ .string = try p.string(false) },
            '{' => {
                p.rest = p.rest[1..];
                p.space();
                var map: json.ObjectMap = .empty;
                if (!p.take('}')) {
                    while (true) {
                        const key = try p.string(false);
                        p.space();
                        try p.expect(':');
                        p.space();
                        const item = try p.dynamic(depth + 1);
                        const slot = try map.getOrPut(p.a, key);
                        if (slot.found_existing) switch (p.opts.duplicate_field_behavior) {
                            .@"error" => return error.DuplicateField,
                            .use_first => {},
                            .use_last => slot.value_ptr.* = item,
                        } else slot.value_ptr.* = item;
                        if (!try p.more('}')) break;
                    }
                }
                return .{ .object = map };
            },
            '[' => {
                p.rest = p.rest[1..];
                p.space();
                var list: json.Array = .empty;
                if (!p.take(']')) {
                    try list.ensureTotalCapacityPrecise(p.a, 2);
                    while (true) {
                        try list.append(p.a, try p.dynamic(depth + 1));
                        if (!try p.more(']')) break;
                    }
                }
                return .{ .array = list };
            },
            '0'...'9', '-' => {
                if (p.opts.parse_numbers) {
                    if (numbers.integer(i64, p.rest)) |n| {
                        if (n.len > p.opts.max_value_len.?) return error.ValueTooLong;
                        const neg_zero = n.value == 0 and p.rest[0] == '-';
                        p.rest = p.rest[n.len..];
                        return if (neg_zero) .{ .float = -0.0 } else .{ .integer = n.value };
                    }
                    if (numbers.decimal(p.rest)) |n| {
                        if (n.len > p.opts.max_value_len.?) return error.ValueTooLong;
                        p.rest = p.rest[n.len..];
                        return .{ .float = n.value };
                    }
                }
                return p.fallback(json.Value);
            },
            else => return error.SyntaxError,
        }
    }
};

/// A small table for each schema. Check the entire key after lookup, also
/// for colliding or empty names. Unknown keys use the sentinel index count.
fn Fields(comptime T: type) type {
    const info = @typeInfo(T).@"struct";
    const names = info.field_names;
    const count = names.len;
    const capacity = std.math.ceilPowerOfTwoAssert(usize, @max(4, count * 2));
    return struct {
        const Bits = @Int(.unsigned, @max(count, @bitSizeOf(usize)));
        const prefixes = blk: {
            @setEvalBranchQuota(100000);
            var buckets: [count]?u6 = @splat(null);
            for (names, 0..) |name, i| {
                if (name.len >= 3 and name.len <= 40 and Parser.literalKey(name))
                    buckets[i] = Parser.prefixHash((name ++ "\"")[0..4]);
            }
            break :blk buckets;
        };
        const required = blk: {
            var mask: Bits = 0;
            for (info.field_types, info.field_attrs, 0..) |E, attr, i| {
                if (attr.defaultValue(E) == null) mask |= @as(Bits, 1) << i;
            }
            break :blk mask;
        };
        const defaults = blk: {
            var result: T = undefined;
            for (names, info.field_types, info.field_attrs) |name, E, attr| {
                if (attr.defaultValue(E)) |v| @field(result, name) = v;
            }
            break :blk result;
        };
        const slots = blk: {
            @setEvalBranchQuota(100000);
            var table: [capacity]usize = @splat(count);
            for (names, 0..) |name, i| {
                var h = index(name);
                while (table[h] != count) h = (h + 1) & (capacity - 1);
                table[h] = i;
            }
            break :blk table;
        };

        fn index(key: []const u8) usize {
            if (key.len == 0) return 0;
            return (key.len *% 13 +% @as(usize, key[0]) *% 7 +% key[key.len - 1] +%
                @as(usize, key[key.len / 2]) *% 31) & (capacity - 1);
        }

        inline fn find(key: []const u8) usize {
            if (count == 0) return 0;
            const longest = comptime blk: {
                var max: usize = 0;
                for (names) |name| max = @max(max, name.len);
                break :blk max;
            };
            // For short schemas a length switch lets LLVM compare a key
            // against a handful of constant-width words, with no hash probe.
            if (count <= 128 and longest <= 48) {
                @setEvalBranchQuota(100000);
                switch (key.len) {
                    inline 0...longest => |len| {
                        inline for (names, 0..) |name, i| {
                            if (len == name.len and std.mem.eql(u8, key[0..len], name)) return i;
                        }
                    },
                    else => {},
                }
                return count;
            }
            var h = index(key);
            while (true) : (h = (h + 1) & (capacity - 1)) {
                const id = slots[h];
                if (id == count or std.mem.eql(u8, key, names[id])) return id;
            }
        }
    };
}
