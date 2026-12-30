//! Run nst/JSONTestSuite from a local checkout. Check the complete
//! document, the skip API, and the exact Value tree outside timed runs.
const std = @import("std");
const tl = @import("timeline_json");
const skip = @import("stress.zig").skip;
const json = std.json;
const Value = json.Value;
const Allocator = std.mem.Allocator;

// Keep the checker iterative too. Valid documents may nest very deeply.
fn compare(a: Allocator, reference: Value, result: Value) !void {
    const Pair = struct { left: Value, right: Value };
    var stack: std.ArrayList(Pair) = .empty;
    defer stack.deinit(a);
    try stack.append(a, .{ .left = reference, .right = result });
    while (stack.pop()) |pair| {
        const x = pair.left;
        const y = pair.right;
        if (std.meta.activeTag(x) != std.meta.activeTag(y)) return error.WrongType;
        switch (x) {
            .null => {},
            .bool => |v| if (v != y.bool) return error.WrongBool,
            .integer => |v| if (v != y.integer) return error.WrongInt,
            .float => |v| if (@as(u64, @bitCast(v)) != @as(u64, @bitCast(y.float))) return error.WrongFloat,
            .number_string => |v| if (!std.mem.eql(u8, v, y.number_string)) return error.WrongNumberString,
            .string => |v| if (!std.mem.eql(u8, v, y.string)) return error.WrongString,
            .array => |v| {
                if (v.items.len != y.array.items.len) return error.WrongLength;
                for (v.items, y.array.items) |l, r| try stack.append(a, .{ .left = l, .right = r });
            },
            .object => |v| {
                if (v.count() != y.object.count()) return error.WrongLength;
                for (v.keys(), y.object.keys()) |l, r| if (!std.mem.eql(u8, l, r)) return error.WrongKey;
                for (v.values(), y.object.values()) |l, r| try stack.append(a, .{ .left = l, .right = r });
            },
        }
    }
}

fn check(a: Allocator, pages: *tl.Pages, input: []const u8, valid: bool, numbers: bool) !void {
    var opts = json.ParseOptions{
        .allocate = .alloc_always,
        .duplicate_field_behavior = if (numbers) .use_last else .use_first,
        .parse_numbers = numbers,
    };
    const reference = json.parseFromSliceLeaky(Value, a, input, opts);
    const mutable = try a.dupe(u8, input);
    const owned = tl.parse(Value, pages.allocator(), mutable, opts);
    defer if (owned) |result| result.deinit() else |_| {};
    @memset(mutable, '!');
    opts.allocate = .alloc_if_needed;
    const borrowed = tl.parseLeaky(Value, a, input, opts);
    if (reference) |ref| {
        if (!valid) return error.ValidatorRejectedValue;
        try compare(a, ref, (try owned).value);
        try compare(a, ref, try borrowed);
    } else |err| {
        if (valid or err == error.OutOfMemory) return err;
        if (owned) |_| return error.AcceptedInvalidOwned else |e| if (e == error.OutOfMemory) return e;
        if (borrowed) |_| return error.AcceptedInvalidBorrowed else |e| if (e == error.OutOfMemory) return e;
    }
}

const Group = enum { accept, reject, optional, transform };

pub fn main(init: std.process.Init) !void {
    tl.enableAcceleration(init.io);
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2) return error.ExpectedJSONTestSuitePath;
    var root = try std.Io.Dir.cwd().openDir(init.io, args[1], .{});
    defer root.close(init.io);
    var pages = tl.Pages.init(std.heap.c_allocator);
    defer pages.deinit();
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    var total: [4]usize = @splat(0);
    var accepted = total;
    for ([_][]const u8{ "test_parsing", "test_transform" }, 0..) |folder, i| {
        var dir = try root.openDir(init.io, folder, .{ .iterate = true });
        defer dir.close(init.io);
        var it = dir.iterate();
        while (try it.next(init.io)) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".json")) continue;
            errdefer std.debug.print("JSONTestSuite failed on {s}/{s}\n", .{ folder, entry.name });
            const group: Group = if (i == 1) .transform else switch (entry.name[0]) {
                'y' => .accept,
                'n' => .reject,
                'i' => .optional,
                else => return error.BadFixtureName,
            };
            const input = try dir.readFileAlloc(init.io, entry.name, std.heap.c_allocator, .limited(1 << 20));
            defer std.heap.c_allocator.free(input);
            const a = arena.allocator();
            const valid = try json.validate(a, input);
            if (try skip(a, input) != valid) return error.SkipMismatch;
            if ((group == .accept and !valid) or (group == .reject and valid)) return error.WrongSyntax;
            for ([_]bool{ true, false }) |numbers| {
                try check(a, &pages, input, valid, numbers);
                _ = arena.reset(.{ .retain_with_limit = 1 << 20 });
            }
            total[@backingInt(group)] += 1;
            accepted[@backingInt(group)] += @intFromBool(valid);
        }
    }
    for (std.enums.values(Group), total, accepted) |g, count, ok|
        std.debug.print("{s}: {d} matched, {d} accepted, {d} rejected\n", .{ @tagName(g), count, ok, count - ok });
    if (!std.mem.eql(usize, &total, &.{ 95, 188, 35, 22 })) return error.UnexpectedCorpus;
}
