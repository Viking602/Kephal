//! Windowless comparison of candidate Kit APIs on the same inputs and allocator.
//! Run with zig build kit-bench -Doptimize=ReleaseFast.
const std = @import("std");
const core = @import("core");
const kit = @import("zui_kit");
const content = @import("content");
const a = std.heap.c_allocator;
const Str = []const u8;
const print = std.debug.print;
const samples = 13;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    try ranges(io);
    try search(io);
    for (@import("bench_notes.zig").cases) |case| try compareNotes(io, case);
    try typing();
    try failedEdit();
}

fn now(io: std.Io) i96 {
    return std.Io.Clock.awake.now(io).nanoseconds;
}

fn report(label: Str, elapsed: *[samples]i96, count: usize) void {
    std.mem.sortUnstable(i96, elapsed, {}, std.sort.asc(i96));
    const median: f64 = @floatFromInt(elapsed[samples / 2]);
    print("{s} {d:.2} ns/op\n", .{ label, median / @as(f64, @floatFromInt(count)) });
}

fn ranges(io: std.Io) !void {
    const rows = 100_000;
    var cache: kit.HeightCache = .{};
    defer cache.deinit(a);
    cache.reset(a, rows, 24, 0);
    var list = core.virtual_list.VirtualList.init(a);
    defer list.deinit();
    list.setEstimatedHeight(24);
    try list.setItemCount(rows);
    // Run the same non-boundary intervals for all three implementations.
    const runs = 50_000;
    // The timed loops visit i + pass. Check each distinct interval up
    // front, including both endpoints, so opposite errors cannot cancel.
    for (0..runs + samples - 1) |i| {
        const first = (i * 7919) % (rows - 32);
        const last = first + 31;
        const y: f32 = @floatFromInt(first * 24 + 1);
        list.scrollTo(y);
        const measured = list.visibleRange(720, 0);
        const cached = cache.visible(y, y + 720);
        const fixed = core.virtual_list.fixedRange(rows, 24, y, y + 720, 0, 0);
        if (measured.first != first or measured.last != last or cached[0] != first or
            cached[1] != last or fixed.first != first or fixed.last != last)
            return error.DifferentVisibleRows;
    }

    inline for (.{ "VirtualList", "HeightCache", "list.visible" }, 0..) |label, mode| {
        var elapsed: [samples]i96 = undefined;
        var sum: u64 = 0;
        for (&elapsed, 0..) |*sample, pass| {
            const start = now(io);
            for (0..runs) |i| {
                const y: f32 = @floatFromInt((((i + pass) * 7919) % (rows - 32)) * 24 + 1);
                switch (mode) {
                    0 => {
                        list.scrollTo(y);
                        const v = list.visibleRange(720, 0);
                        sum +%= v.first + v.last;
                    },
                    1 => {
                        const v = cache.visible(y, y + 720);
                        sum +%= v[0] + v[1];
                    },
                    2 => {
                        const v = core.virtual_list.fixedRange(rows, 24, y, y + 720, 0, 0);
                        sum +%= v.first + v.last;
                    },
                    else => unreachable,
                }
            }
            std.mem.doNotOptimizeAway(&sum);
            sample.* = now(io) - start;
        }
        report("100k rows / " ++ label, &elapsed, runs);
    }
}

fn search(io: std.Io) !void {
    const titles = [_]Str{
        "Fix sidebar focus handling after a thread switch",
        "修复渲染与选择，增加多语言测试",
        "Zig parser and renderer for the desktop workbench",
        "Zig 渲染器与文件选择器",
        "Architecture of the ZIG graphical interface",
        "文件历史与项目管理",
        "Test the shared libraries, installers and packaging",
        "École et outils de configuration",
    };
    const runs = 4096;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    inline for (.{ "zig", "渲染", "渲染 zig" }) |term| {
        const filter = try core.search.Query.init(arena.allocator(), term);
        // Compare each label outside the timed loop. Two mismatches can
        // yield the same hit count. The two-word query allows either order.
        for (titles) |title| {
            var words = std.mem.tokenizeScalar(u8, term, ' ');
            const expected = while (words.next()) |word| {
                if (std.ascii.findIgnoreCase(title, word) == null) break false;
            } else true;
            if (filter.matches(title) != expected) return error.DifferentSearchResults;
        }
        inline for (.{ "literal", "display" }, 0..) |label, mode| {
            var elapsed: [samples]i96 = undefined;
            var matches: usize = 0;
            for (&elapsed, 0..) |*sample, pass| {
                const start = now(io);
                for (0..runs) |i| {
                    const value = titles[(i + pass) % titles.len];
                    matches += @intFromBool(if (mode == 0)
                        std.ascii.findIgnoreCase(value, filter.literal) != null
                    else
                        filter.matches(value));
                }
                std.mem.doNotOptimizeAway(&matches);
                sample.* = now(io) - start;
            }
            report("filter / " ++ label ++ " / " ++ term, &elapsed, runs);
        }
    }
}

fn compareNotes(io: std.Io, case: @import("bench_notes.zig").Case) !void {
    const source = case.source;
    print("static notes / {s} / {d} bytes\n", .{ case.name, source.len });
    // Compare the bytes kept between frames after releasing the parser scratch.
    var editor: std.testing.FailingAllocator = .init(a, .{});
    var notes: std.testing.FailingAllocator = .init(a, .{});
    {
        var old = try content.markdown.parse(editor.allocator(), source);
        defer old.deinit();
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        var kept = try @import("notes").Document.init(notes.allocator(), scratch.allocator(), source);
        defer kept.deinit();
        _ = scratch.reset(.free_all);
        if (!std.mem.eql(u8, old.source, kept.source)) return error.DifferentDocument;
        print("static notes / retained bytes / Kephal {d} / display {d}\n", .{
            editor.allocated_bytes - editor.freed_bytes, notes.allocated_bytes - notes.freed_bytes,
        });
    }
    const runs = 100;
    inline for (.{ "Kephal Document", "Kit parse", "Kit parse + buildView", "display", "display cold scratch" }, 0..) |label, mode| {
        if (!case.extended or (mode != 1 and mode != 2)) {
            var elapsed: [samples]i96 = undefined;
            var arena = std.heap.ArenaAllocator.init(a);
            defer arena.deinit();
            for (&elapsed) |*sample| {
                const start = now(io);
                for (0..runs) |_| {
                    // UiContext resets the shared frame arena with this limit.
                    defer _ = arena.reset(if (mode == 4) .free_all else .{ .retain_with_limit = 512 * 1024 });
                    const tmp = arena.allocator();
                    if (mode == 0) {
                        var doc = try content.markdown.parse(a, source);
                        defer doc.deinit();
                        std.mem.doNotOptimizeAway(doc.blocks.ptr);
                    } else if (mode >= 3) {
                        var doc = try @import("notes").Document.init(a, tmp, source);
                        defer doc.deinit();
                        std.mem.doNotOptimizeAway(doc.rows.ptr);
                    } else {
                        const doc = try kit.markdown.parse(tmp, source);
                        if (mode == 1) {
                            std.mem.doNotOptimizeAway(doc.blocks.ptr);
                        } else {
                            const view = try kit.markdown.buildView(tmp, doc, kit.markdown.Theme.dark);
                            std.mem.doNotOptimizeAway(view.blocks.ptr);
                        }
                    }
                }
                sample.* = now(io) - start;
            }
            report("static notes / " ++ label, &elapsed, runs);
        }
    }
}

fn typing() !void {
    const alphabet = "abcdefghijklmnopqrstuvwxyz";
    const text = alphabet ++ alphabet ++ alphabet ++ alphabet;
    var delta: std.testing.FailingAllocator = .init(a, .{});
    var editor = try core.editor_core.EditorCore.init(delta.allocator(), .{ .multiline = false });
    defer editor.deinit();
    var snapshots: std.testing.FailingAllocator = .init(a, .{});
    const alloc = snapshots.allocator();
    var history: kit.history.History = .{};
    defer history.deinit(alloc);
    try history.push(alloc, "", 0, 0, 0);
    for (1..text.len + 1) |i| {
        editor.setTime(i * 20);
        try editor.insertText(text[i - 1 .. i]);
        try history.push(alloc, text[0..i], @intCast(i), @intCast(i), i * 20 * std.time.ns_per_ms);
    }
    if (!std.mem.eql(u8, editor.text(), history.current().?.text)) return error.TextMismatch;
    print("{d} keys / editor including history {d} allocations, {d} bytes / Kit snapshots alone {d} allocations, {d} bytes\n", .{
        text.len, delta.allocations, delta.allocated_bytes, snapshots.allocations, snapshots.allocated_bytes,
    });
}

fn failedEdit() !void {
    var fail: std.testing.FailingAllocator = .init(a, .{});
    const alloc = fail.allocator();
    var history: kit.history.History = .{};
    defer history.deinit(alloc);
    try history.push(alloc, "a", 1, 1, 0);
    try history.push(alloc, "ab", 2, 2, 1);
    _ = history.undo() orelse return error.MissingUndo;
    fail.fail_index = fail.alloc_index;
    history.push(alloc, "ax", 2, 2, 2) catch {
        print("Kit redo survives failed edit: {}\n", .{history.canRedo()});
        return;
    };
    return error.MissingInjectedFailure;
}
