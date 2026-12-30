//! Built in a scratch directory by prepare.py, with the two decoder sources,
//! generated request types and exactly the same protocol types for both.
const std = @import("std");
const protocol = @import("protocol.zig");
const tl = @import("timeline_json.zig");
const dto = @import("dto.zig");
const Meter = @import("meter.zig");
const alloc = std.heap.c_allocator;
const Mode = enum { copy, pages, owned, borrow, view };
const Engine = enum { tl, orig, std };

const Case = struct {
    data: []u8,
    mode: Mode,
    io: std.Io,
    ms: u64,
    metrics: bool,
    arena: std.heap.ArenaAllocator,
    pool: tl.Pool,
    pages: tl.Pages,

    fn initBuffers(c: *Case, backing: std.mem.Allocator) void {
        c.arena = .init(backing);
        c.pool = .init(backing, 16 << 20);
        c.pages = .init(backing);
    }

    fn deinit(c: *Case) void {
        c.arena.deinit();
        c.pool.deinit();
        c.pages.deinit();
    }
};

fn checkOutput(c: *Case, value: anytype) !void {
    // Catch references to input strings, keys, numbers and raw values in
    // all owning modes. Use a separate allocator for the serialized result.
    if (c.mode == .copy or c.mode == .owned or c.mode == .pages) @memset(c.data, '!');
    const text = try std.json.Stringify.valueAlloc(alloc, value, .{});
    defer alloc.free(text);
    try std.Io.Dir.cwd().writeFile(c.io, .{ .sub_path = "checked.json", .data = text });
}

fn one(comptime T: type, comptime engine: Engine, c: *Case, opts: std.json.ParseOptions, a: std.mem.Allocator, comptime check: bool) !void {
    const decoder = if (engine == .tl) tl else @import("original.zig");
    switch (c.mode) {
        .owned => {
            if (engine != .tl) return error.InvalidMode;
            const result = try c.pool.parseOwned(T, c.data, opts);
            defer result.deinit();
            std.mem.doNotOptimizeAway(&result.value);
            if (check) try checkOutput(c, &result.value);
        },
        .borrow => {
            const result = if (engine == .std)
                try std.json.parseFromSliceLeaky(T, c.arena.allocator(), c.data, opts)
            else
                try decoder.parseLeaky(T, c.arena.allocator(), c.data, opts);
            defer _ = c.arena.reset(.retain_capacity);
            std.mem.doNotOptimizeAway(&result);
            if (check) try checkOutput(c, &result);
        },
        .copy, .pages, .view => {
            const backing = if (c.mode == .pages) c.pages.allocator() else a;
            const result = if (engine == .std)
                try std.json.parseFromSlice(T, backing, c.data, opts)
            else
                try decoder.parse(T, backing, c.data, opts);
            defer result.deinit();
            std.mem.doNotOptimizeAway(&result.value);
            if (check) try checkOutput(c, &result.value);
        },
    }
}

fn nanos(io: std.Io) u64 {
    return @intCast(std.Io.Clock.awake.now(io).toNanoseconds());
}

fn bench(comptime T: type, comptime engine: Engine, c: *Case) !void {
    @setEvalBranchQuota(100000);
    const opts: std.json.ParseOptions = .{
        .ignore_unknown_fields = true,
        .duplicate_field_behavior = .use_last,
        .allocate = if (c.mode == .borrow or c.mode == .view) .alloc_if_needed else .alloc_always,
    };
    if (c.metrics) {
        var meter = Meter{ .backing = alloc };
        {
            c.initBuffers(meter.allocator());
            defer c.deinit();
            for (0..2) |_| {
                meter.reset();
                try one(T, engine, c, opts, meter.allocator(), false);
                std.debug.print("{d} {d} {d} {d}\n", .{ meter.allocations, meter.resizes, meter.peak, meter.live });
            }
        }
        if (meter.live != 0) return error.Leak;
        return;
    }
    c.initBuffers(alloc);
    defer c.deinit();
    if (c.ms == 0) return one(T, engine, c, opts, alloc, true);

    var chunk: usize = 1;
    var n: usize = 0;
    var start = nanos(c.io);
    while (nanos(c.io) - start < 15_000_000) {
        for (0..chunk) |_| try one(T, engine, c, opts, alloc, false);
        n += chunk;
        chunk = @min(chunk * 2, 2048);
    }
    const per_op = @max(1, (nanos(c.io) - start) / n);
    chunk = @max(1, 500_000 / per_op);
    n = 0;
    start = nanos(c.io);
    var stop = start;
    while (stop - start < c.ms * 1_000_000) {
        for (0..chunk) |_| try one(T, engine, c, opts, alloc, false);
        n += chunk;
        stop = nanos(c.io);
    }
    std.debug.print("{d:.3} {d}\n", .{ @as(f64, @floatFromInt(stop - start)) / @as(f64, @floatFromInt(n)), n });
}

fn dispatch(comptime engine: Engine, name: []const u8, c: *Case) !void {
    if (std.mem.startsWith(u8, name, "W1")) return bench(dto.GeneralOpenAIRequest, engine, c);
    if (std.mem.startsWith(u8, name, "W2-claude")) return bench(dto.ClaudeRequest, engine, c);
    if (std.mem.startsWith(u8, name, "W2-responses")) return bench(dto.OpenAIResponsesRequest, engine, c);
    if (std.mem.startsWith(u8, name, "W3")) return bench(dto.ChatCompletionsStreamResponse, engine, c);
    if (std.mem.startsWith(u8, name, "W6")) return bench(dto.OpenAIEmbeddingResponse, engine, c);
    if (std.mem.eql(u8, name, "K128")) return bench([]const protocol.Entry, engine, c);
    return error.InvalidCase;
}

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    if (args.len != 5) return error.ExpectedNameModeMillisecondsEngine;
    const name = args[1];
    const metrics = std.mem.eql(u8, args[3], "metrics");
    var c = Case{
        .data = try std.Io.Dir.cwd().readFileAlloc(init.io, try std.fmt.allocPrint(a, "{s}.json", .{name}), a, .limited(16 << 20)),
        .mode = std.meta.stringToEnum(Mode, args[2]) orelse return error.InvalidMode,
        .ms = if (metrics) 0 else try std.fmt.parseInt(u64, args[3], 10),
        .metrics = metrics,
        .io = init.io,
        .arena = undefined,
        .pool = undefined,
        .pages = undefined,
    };
    switch (std.meta.stringToEnum(Engine, args[4]) orelse return error.InvalidEngine) {
        inline else => |e| return dispatch(e, name, &c),
    }
}
