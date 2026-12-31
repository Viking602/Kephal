//! Windowless GUI benchmarks. The allocation counter excludes drivers and
//! C library allocations. The separate 4K run also samples its process.
const std = @import("std");
const builtin = @import("builtin");
const app = @import("app");
const ui = @import("ui");
const wb = @import("workbench");
const rich = @import("rich");
const gpu = @import("gpu");
const metrics = @import("platform").process_metrics;
const p = app.protocol;
const Counter = struct {
    bytes: usize = 0,
    peak: usize = 0,
    allocations: usize = 0,
    requested: u64 = 0,
    const parent = std.heap.c_allocator;
    const Alignment = std.mem.Alignment;

    fn allocator(c: *Counter) std.mem.Allocator {
        return .{ .ptr = c, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn record(ctx: *anyopaque, old: usize, new: usize) void {
        const c: *Counter = @ptrCast(@alignCast(ctx));
        if (old == 0) c.allocations += 1;
        c.requested += new -| old;
        c.bytes = c.bytes - old + new;
        c.peak = @max(c.peak, c.bytes);
    }
    fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, ra: usize) ?[*]u8 {
        const mem = parent.rawAlloc(len, alignment, ra) orelse return null;
        record(ctx, 0, len);
        return mem;
    }
    fn resize(ctx: *anyopaque, mem: []u8, alignment: Alignment, len: usize, ra: usize) bool {
        if (!parent.rawResize(mem, alignment, len, ra)) return false;
        record(ctx, mem.len, len);
        return true;
    }
    fn remap(ctx: *anyopaque, mem: []u8, alignment: Alignment, len: usize, ra: usize) ?[*]u8 {
        const ptr = parent.rawRemap(mem, alignment, len, ra) orelse return null;
        record(ctx, mem.len, len);
        return ptr;
    }
    fn free(ctx: *anyopaque, mem: []u8, alignment: Alignment, ra: usize) void {
        record(ctx, mem.len, 0);
        parent.rawFree(mem, alignment, ra);
    }
};

fn live(c: *const Counter) usize {
    return c.bytes;
}

fn report(label: []const u8, retained: usize) void {
    std.debug.print("{s} | {d} live bytes\n", .{ label, retained });
}

fn timeline(c: *Counter) !void {
    const a = c.allocator();
    var store = try app.AppStore.init(a, "");
    defer store.deinit();
    try store.applySnapshotV2(.{
        .timeline = try p.parse(?[]const p.Entry, a,
            \\[{"ID":"tool","Seq":1,"Kind":"tool"},{"ID":"reply","Seq":2,"Kind":"assistant","Text":"in progress"}]
        ),
        .cutoff_seq = 2,
    }, "");
    // The command is still producing output after a later row has appeared.
    // Only the latest window of output should be live, regardless of duration.
    var output: [16 * 1024]u8 = @splat('a');
    var max_live: usize = 0;
    for (0..2048) |i| {
        _ = try std.fmt.bufPrint(&output, "line {d:0>5}", .{i});
        const json = try std.json.Stringify.valueAlloc(a, .{.{ .ID = "tool", .Seq = 1, .Kind = "tool", .OutputTail = &output }}, .{});
        defer a.free(json);
        try store.applySnapshotV2(.{
            .timeline = try p.parse(?[]const p.Entry, a, json),
            .timeline_delta = true,
            .cutoff_seq = @intCast(i + 3),
        }, "");
        max_live = @max(max_live, live(c) - json.len);
    }
    if (store.timeline.len != 2 or !std.mem.eql(u8, store.timeline[0].OutputTail, &output)) return error.IncorrectTimeline;
    report("Tool output, maximum after a delta", max_live);
    report("Tool output, after 2048 deltas", live(c));
    try store.select("p", "next");
    report("Tool output, after switching threads", live(c));
}

fn textLayouts(c: *Counter) !void {
    const a = c.allocator();
    var engine = try ui.text.Engine.init(a);
    defer engine.deinit();
    const initial = live(c);
    var checksum: usize = 0;
    var line: [1024]u8 = undefined;
    for (&line, 0..) |*ch, i| ch.* = "log line "[i % 9];
    for (0..512) |i| {
        _ = try std.fmt.bufPrint(&line, "row {d:0>4}", .{i});
        var layout = try engine.layoutLines(a, &line, .{ .px = 14 }, 720, .word, false);
        defer layout.deinit();
        checksum +%= layout.lines.items.len;
    }
    if (checksum < 512) return error.IncorrectLayout;
    report("Text engine, after 512 distinct 1 KiB layouts", live(c) - initial);
    engine.trimShapeCache();
    report("Text engine, after clearing shapes and layouts", live(c) - initial);
}

fn markdown(c: *Counter) !void {
    const a = c.allocator();
    const ctx = try ui.widgets.UiContext.init(a, null);
    defer ctx.deinit();
    var work = try wb.WorkbenchState.init(a);
    defer work.deinit();
    var store = try wb.Store.init(a, "bench");
    defer store.deinit();
    var state: wb.markdown_view.MarkdownState = .{};
    defer state.deinit(a);
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(a);
    for (0..1024) |i| {
        try src.print(a, "Record {d} describes a workspace update with a **summary** and a short review. " ++
            "At step {d} the tests completed and the review notes were added to the log.\n\n", .{ i, i });
    }
    var doc = try rich.markdown.parse(a, src.items);
    defer doc.deinit();
    const initial = live(c);
    var height: f32 = 0;
    var max_live: usize = 0;
    for (0..81) |i| {
        const fraction = @as(f32, @floatFromInt(i)) / 80;
        try ctx.beginFrame(900, 720, 1, 1 + @as(f64, @floatFromInt(i)) / 60);
        var frame = wb.Frame{ .c = ctx, .s = &work, .store = &store, .snap = .{} };
        const area = ui.widgets.rect(12, -fraction * @max(0, height - 720), 720, 0);
        if (i == 0) height = try wb.markdown_view.paintWithState(&frame, 901, &doc, area, false, &state);
        const painted = try wb.markdown_view.paintWithState(&frame, 901, &doc, area, true, &state);
        if (height <= 720 or @abs(painted - height) > 0.1) return error.IncorrectHeight;
        _ = try ctx.finishFrame(false);
        max_live = @max(max_live, live(c) - initial);
        if (i == 0) report("Markdown, first viewport of 1024 paragraphs", live(c) - initial);
    }
    report("Markdown, maximum after a scroll frame", max_live);
    report("Markdown, last viewport", live(c) - initial);
    // A collapsed click leaves an anchor. Drag across the document then
    // release at the opposite end to exercise off-screen copy and hit testing.
    const blocks = ctx.selection.state.blocks.items;
    const last = blocks[blocks.len - 1];
    const last_id = std.mem.bytesToValue(u64, last.id[0..8]);
    const at: @TypeOf(ctx.selection.prior_anchor_end.?) = .{ .x = last.rect.x + 2, .y = last.rect.y + 2 };
    for (0..3) |step| {
        if (step < 2) {
            if (!ctx.selection.press(last_id, at, 5000 + step * 1000, false)) return error.InvalidSelection;
            if (step == 0) ctx.selection.release(at);
        } else {
            const first = ctx.selection.state.blocks.items[0];
            ctx.selection.release(.{ .x = first.rect.x, .y = first.rect.y + 1 });
        }
        try ctx.beginFrame(900, 720, 1, 4 + @as(f64, @floatFromInt(step)) / 60);
        var frame = wb.Frame{ .c = ctx, .s = &work, .store = &store, .snap = .{} };
        const area = ui.widgets.rect(12, if (step == 0) 720 - height else 0, 720, 0);
        const painted = try wb.markdown_view.paintWithState(&frame, 901, &doc, area, true, &state);
        if (@abs(painted - height) > 0.1) return error.IncorrectHeight;
        _ = try ctx.finishFrame(false);
        report(switch (step) {
            0 => "Markdown, after a click",
            1 => "Markdown, dragging across the document",
            else => "Markdown, after selecting across viewports",
        }, live(c) - initial);
    }
    const copied = (try ctx.selectedText(a)) orelse return error.InvalidSelection;
    defer a.free(copied);
    if (!std.mem.startsWith(u8, copied, "Record 0 ") or std.mem.indexOf(u8, copied, "Record 1022 ") == null) return error.IncompleteSelection;
}

fn codeBlock(c: *Counter) !void {
    const a = c.allocator();
    const ctx = try ui.widgets.UiContext.init(a, null);
    defer ctx.deinit();
    var work = try wb.WorkbenchState.init(a);
    defer work.deinit();
    var store = try wb.Store.init(a, "bench");
    defer store.deinit();
    var state: wb.markdown_view.MarkdownState = .{};
    defer state.deinit(a);
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(a);
    try src.appendSlice(a, "```zig\n");
    for (0..4096) |i| {
        try src.print(a, "const result_{d} = lookup({d}, entries[{d}], .strict); // measured output\n", .{ i, i, i });
    }
    try src.appendSlice(a, "```\n");
    var doc = try rich.markdown.parse(a, src.items);
    defer doc.deinit();
    const body = doc.text(doc.blocks[0].raw_code);
    const initial = live(c);
    var height: f32 = 0;
    var max_live: usize = 0;
    for (0..9) |i| {
        try ctx.beginFrame(900, 720, 1, 1 + @as(f64, @floatFromInt(i)) / 60);
        var frame = wb.Frame{ .c = ctx, .s = &work, .store = &store, .snap = .{} };
        const fraction = @as(f32, @floatFromInt(i)) / 8;
        const area = ui.widgets.rect(12, -fraction * @max(0, height - 720), 720, 0);
        if (i == 0) height = try wb.markdown_view.paintWithState(&frame, 902, &doc, area, false, &state);
        const painted = try wb.markdown_view.paintWithState(&frame, 902, &doc, area, true, &state);
        if (height < 4096 * 19 or @abs(painted - height) > 0.1) return error.IncorrectHeight;
        _ = try ctx.finishFrame(false);
        const blocks = ctx.selection.state.blocks.items;
        if (blocks.len != 1 or !std.mem.eql(u8, blocks[0].text, body)) return error.IncompleteSelection;
        max_live = @max(max_live, live(c) - initial);
    }
    report("Code, maximum after scrolling 4096 lines", max_live);
}

fn tableReport(c: *Counter) !void {
    const a = c.allocator();
    const ctx = try ui.widgets.UiContext.init(a, null);
    defer ctx.deinit();
    var work = try wb.WorkbenchState.init(a);
    defer work.deinit();
    var store = try wb.Store.init(a, "bench");
    defer store.deinit();
    var state: wb.markdown_view.MarkdownState = .{};
    defer state.deinit(a);
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(a);
    try src.appendSlice(a, "| Module | Result | Cases | Time | Stage | Build |\n|:---|:---|---:|---:|:---|---:|\n");
    for (0..4096) |i| try src.print(a, "| `pkg_{d}` | **passed** | {d} | {d} ms | test | {d} |\n", .{
        i, i % 55 + 1, i % 227, 10000 + i,
    });
    var doc = try rich.markdown.parse(a, src.items);
    defer doc.deinit();
    if (doc.blocks.len != 1 or doc.blocks[0].row_count != 4097) return error.IncorrectTable;
    const initial = live(c);
    var max_live: usize = 0;
    var height: f32 = 0;
    for (0..5) |i| {
        try ctx.beginFrame(1400, 800, 1, 1 + @as(f64, @floatFromInt(i)) / 60);
        var frame = wb.Frame{ .c = ctx, .s = &work, .store = &store, .snap = .{} };
        const fraction = @as(f32, @floatFromInt(i)) / 4;
        const area = ui.widgets.rect(12, -fraction * @max(0, height - 800), 1200, 0);
        if (i == 0) height = try wb.markdown_view.paintWithState(&frame, 903, &doc, area, false, &state);
        const painted = try wb.markdown_view.paintWithState(&frame, 903, &doc, area, true, &state);
        if (height < 4097 * 32 or @abs(painted - height) > 0.1) return error.IncorrectHeight;
        _ = try ctx.finishFrame(false);
        const blocks = ctx.selection.state.blocks.items;
        if (blocks.len == 0 or (i == 4 and !std.mem.eql(u8, blocks[blocks.len - 1].text, "14095")))
            return error.IncorrectTable;
        max_live = @max(max_live, live(c) - initial);
    }
    report("Table, maximum after scrolling 4096 rows", max_live);
}

fn terminals(c: *Counter) !void {
    const vt = rich.terminal_vt;
    const path = if (std.c.getenv("KEPHAL_GHOSTTY_VT_LIB")) |p_lib| std.mem.span(p_lib) else switch (@import("builtin").os.tag) {
        .windows => "ghostty-vt.dll",
        .macos => "libghostty-vt.dylib",
        else => "libghostty-vt.so",
    };
    var grids: [8]vt.Grid = undefined;
    var n: usize = 0;
    defer for (grids[0..n]) |*g| g.deinit();
    for (&grids) |*g| {
        var term = vt.TerminalVT.open(path, 220, 64) catch |err| {
            if (err != error.LibraryNotFound or std.c.getenv("KEPHAL_GHOSTTY_VT_LIB") != null) return err;
            std.debug.print("Terminal snapshots skipped (set KEPHAL_GHOSTTY_VT_LIB to enable)\n", .{});
            return;
        };
        defer term.close();
        for (0..64) |_| term.feed("\x1b[32mPASS\x1b[0m module 1: e\xcc\x81, \xe4\xb8\xad\xe6\x96\x87 — all unit tests completed\r\n");
        g.* = try term.snapshotGrid(c.allocator());
        n += 1;
        if (g.at(0, 0).?.codepoint != 'P') return error.IncorrectGrid;
    }
    report("Terminals, 8 retained 220x64 grids (excludes libghostty-vt)", live(c));
}

fn chunk(out: *std.Io.Writer, tag: *const [4]u8, data: []const u8) !void {
    try out.writeInt(u32, @intCast(data.len), .big);
    try out.writeAll(tag);
    try out.writeAll(data);
    var crc = std.hash.Crc32.init();
    crc.update(tag);
    crc.update(data);
    try out.writeInt(u32, crc.final(), .big);
}

fn preview(c: *Counter) !void {
    // Generate the encoded input outside the measured allocator.
    const width = 3840;
    const height = 2160;
    var idat = try std.Io.Writer.Allocating.initCapacity(std.heap.c_allocator, 64 * 1024);
    defer idat.deinit();
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var compressor = try std.compress.flate.Compress.init(&idat.writer, &window, .zlib, .fastest);
    var row: [1 + width * 4]u8 = @splat(0);
    for (0..height) |y| {
        for (0..width) |x| row[1 + x * 4 ..][0..4].* = .{ @truncate(x), @truncate(y), 87, 255 };
        try compressor.writer.writeAll(&row);
    }
    try compressor.finish();
    var png = std.Io.Writer.Allocating.init(std.heap.c_allocator);
    defer png.deinit();
    try png.writer.writeAll("\x89PNG\r\n\x1a\n");
    var header: [13]u8 = @splat(0);
    std.mem.writeInt(u32, header[0..4], width, .big);
    std.mem.writeInt(u32, header[4..8], height, .big);
    header[8] = 8;
    header[9] = 6;
    try chunk(&png.writer, "IHDR", &header);
    try chunk(&png.writer, "IDAT", idat.written());
    try chunk(&png.writer, "IEND", "");
    const a = c.allocator();
    var img = if (@hasDecl(rich.image_decode, "decodeToFit"))
        try rich.image_decode.decodeToFit(a, png.written(), 256, 256, null)
    else blk: {
        var full = try rich.image_decode.decode(a, png.written());
        errdefer full.deinit(a);
        try rich.image_decode.downscaleToFit(a, &full, 256, 256);
        break :blk full;
    };
    defer img.deinit(a);
    if (img.width != 256 or img.height != 144) return error.IncorrectPreviewSize;
    report("4K screenshot, thumbnail", live(c));
}

fn sampleProcess(sampler: *metrics.Sampler) !u64 {
    const scratch = std.heap.c_allocator;
    var sample = try sampler.sample(scratch, null);
    defer sample.deinit(scratch);
    for (sample.processes) |item| {
        if (item.pid != metrics.currentPid()) continue;
        // Older checkouts already expose the benchmark metric directly.
        // Preserve the historical Windows working set, Linux RSS and Mac footprint.
        const bytes: ?u64 = if (@hasField(@TypeOf(item), "resident_bytes")) switch (sample.memory_metric) {
            .pss, .private_working_set => item.resident_bytes,
            else => item.memory_bytes,
        } else item.memory_bytes;
        if (bytes) |value| if (value > 0) return value;
    }
    return error.MissingMemorySample;
}

fn runningWorkbench(c: *Counter) !void {
    return toolFrames(c, .switches, null);
}

const ToolWorkload = enum { switches, soak, stream };

// Replay the open tool with either a new header or a new sequence on every
// line. Time beginFrame through finishFrame after snapshot adoption.
const PreviewProfile = struct {
    const frames = 1200;
    const warmup = 176;
    const Pattern = enum { header, lines };
    io: std.Io,
    pattern: Pattern,
    times: [frames - warmup]u64 = undefined,
    digest: std.hash.Wyhash = std.hash.Wyhash.init(0),

    fn updateLines(output: []u8, frame: usize) !void {
        const line = "test case 000000 was completed successfully with all tests passing: ok\n";
        var pos: usize = 0;
        while (pos < output.len) : (pos += line.len) {
            const n = @min(output.len - pos, line.len);
            if (frame == 1) @memcpy(output[pos..][0..n], line[0..n]);
            if (n >= 16) _ = try std.fmt.bufPrint(output[pos + 10 ..][0..6], "{d:0>6}", .{frame + 10 + pos / line.len});
        }
    }

    fn capture(self: *PreviewProfile, ctx: *ui.widgets.UiContext, i: usize) void {
        if (i != 1 and i % 300 != 0) return;
        for (ctx.scene.items.items) |*item| {
            inline for (.{ "i", "clip", "flags", "classes", "area" }) |field| {
                self.digest.update(std.mem.asBytes(&@field(item, field)));
            }
        }
    }

    fn reportFrames(self: *PreviewProfile, c: *const Counter, retained: usize) void {
        std.mem.sort(u64, &self.times, {}, std.sort.asc(u64));
        std.debug.print("Preview {s} | p50 {d} ns, p95 {d} ns, {d} allocations, {d} requested bytes, {d} live bytes, draw hash {d}\n", .{
            @tagName(self.pattern), self.times[self.times.len / 2], self.times[self.times.len * 95 / 100],
            c.allocations,          c.requested,                    retained,
            self.digest.final(),
        });
    }
};

fn toolFrames(c: *Counter, comptime workload: ToolWorkload, profile: ?*PreviewProfile) !void {
    const soak = workload != .switches;
    const a = c.allocator();
    const renderer: ?*gpu.Renderer = if (soak) try gpu.Renderer.open(null, 1600, 1000, 1.25) else null;
    defer if (renderer) |r| r.close();
    if (renderer) |r| {
        std.debug.print("Workbench renderer | offscreen ({s})\n", .{std.mem.sliceTo(&r.stats.adapter_name, 0)});
    }
    var sampler: metrics.Sampler = .{};
    defer sampler.deinit(std.heap.c_allocator);
    const ctx = try ui.widgets.UiContext.init(a, renderer);
    defer ctx.deinit();
    var work = try wb.WorkbenchState.init(a);
    defer work.deinit();
    var store = try wb.Store.init(a, "bench");
    defer store.deinit();
    var sequence: i64 = 1000;
    var output: [(if (workload == .stream) 128 else 16) * 1024]u8 = @splat('x');
    for (0..output.len / 80) |i| output[i * 80 + 79] = '\n';
    var max_live: usize = 0;
    for (0..if (soak) 1 else 17) |session| {
        var name: [32]u8 = undefined;
        const tid = try std.fmt.bufPrint(&name, "thread-{d}", .{session});
        try store.select("project", tid);
        const snap = try std.json.Stringify.valueAlloc(a, .{
            .CutoffSeq = sequence,
            .Projects = .{.{ .ID = "project", .Name = "Memory lab" }},
            .Threads = .{.{ .ID = tid, .ProjectID = "project", .Title = tid, .Runtime = "codex" }},
            .Runs = .{.{ .ID = tid, .ThreadID = tid, .ProjectID = "project", .State = "running", .Runtime = "codex" }},
            .Timeline = .{
                .{ .ID = "request", .Seq = 1, .Kind = "user", .RunID = tid, .Text = "Run the full build and summarize the output." },
                .{ .ID = "command", .Seq = 2, .Kind = "tool", .RunID = tid, .Title = "Shell", .Text = "zig build test", .Status = "running" },
                .{ .ID = "reply", .Seq = 3, .Kind = "assistant", .RunID = tid, .Text = "**Compiling** the workspace.\n\nWaiting for test output." },
            },
        }, .{});
        defer a.free(snap);
        try store.applySnapshot(try p.parse(p.Snapshot, a, snap), tid);
        const frames: usize = switch (workload) {
            .soak => 51_200,
            .stream => if (profile != null) PreviewProfile.frames else 8_192,
            .switches => if (session == 0) 1024 else 8,
        };
        for (1..frames + 1) |i| {
            sequence += 1;
            if (profile != null and profile.?.pattern == .lines) {
                try PreviewProfile.updateLines(&output, i);
            } else {
                _ = try std.fmt.bufPrint(&output, "test {d:0>5} ", .{sequence});
            }
            const update = try std.json.Stringify.valueAlloc(a, .{.{
                .ID = "command",
                .Seq = 2,
                .Kind = "tool",
                .RunID = tid,
                .Title = "Shell",
                .Text = "zig build test",
                .Status = "running",
                .OutputTail = &output,
                .OutputLines = sequence,
                .OutputBytes = sequence * 80,
            }}, .{});
            defer a.free(update);
            try store.applySnapshotV2(.{
                .timeline = try p.parse(?[]const p.Entry, a, update),
                .timeline_delta = true,
                .cutoff_seq = sequence,
            }, tid);
            const start = if (profile) |pr| std.Io.Clock.awake.now(pr.io).nanoseconds else 0;
            try ctx.beginFrame(1600, 1000, 1.25, @as(f64, @floatFromInt(sequence)) / 30);
            _ = try wb.paintChecked(ctx, &work, &store, ctx.viewport);
            if (profile) |pr| pr.capture(ctx, i);
            _ = try ctx.finishFrame(false);
            if (profile) |pr| {
                if (i > PreviewProfile.warmup) pr.times[i - PreviewProfile.warmup - 1] = @intCast(std.Io.Clock.awake.now(pr.io).nanoseconds - start);
            }
            if (store.timeline.len != 3 or !std.mem.eql(u8, store.timeline[1].RunID, tid) or
                !std.mem.eql(u8, store.timeline[1].OutputTail, &output) or work.timeline.rows_painted == 0)
                return error.IncorrectLiveFrame;
            if (soak) {
                // A reply follows the command, which normally folds the tool.
                // Pin both disclosures open so the changing preview is laid out.
                const step = ui.widgets.childId(wb.chat.entryKey(tid, store.timeline[1]), wb.id("trace.step"));
                if (i == 1) {
                    for (work.timeline.segments.items) |g| {
                        if (g.kind == .tools) try work.timeline.step_choice.put(a, g.key, true);
                    }
                    try work.timeline.inspected.put(a, step, wb.core.motion.Tween.init(1, 1, 0, .disclosureOpen));
                    work.timeline.content_version +%= 1;
                } else if (i >= 32 and !work.timeline.streams.contains(wb.keyId(step, "tool.out"))) {
                    return error.MissingToolPreview;
                }
            }
            max_live = @max(max_live, live(c) - update.len - snap.len);
            const stride = if (workload == .stream) 1024 else 4096;
            const sample = soak and (i == 1 or i == 1024 or i % stride == 0 or i == frames);
            if (renderer) |r| {
                if (sample or builtin.os.tag == .macos) _ = r.gpuTime(true);
            }
            if (sample) {
                std.debug.print("Tool frame {d} | {d} process bytes, {d} live bytes\n", .{
                    i, try sampleProcess(&sampler), live(c) - update.len - snap.len,
                });
            }
        }
        if (profile) |pr| pr.reportFrames(c, live(c) - snap.len);
        if (soak) return;
        if (session == 0) report("Workbench, after 1024 tool frames", live(c) - snap.len);
    }
    report("Workbench, maximum during tool frames and 16 switches", max_live);
    report("Workbench, after 16 switches", live(c));
}

fn largeDiff(c: *Counter) !void {
    const a = c.allocator();
    const files = @import("workspace").files_diff;
    const ctx = try ui.widgets.UiContext.init(a, null);
    defer ctx.deinit();
    var view = files.DiffView.init(a);
    defer view.deinit();
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(a);
    try src.appendSlice(a, "diff --git a/lib.zig b/lib.zig\n--- a/lib.zig\n+++ b/lib.zig\n@@ -0,0 +1,10000 @@\n");
    for (0..10000) |i| try src.print(a, "+const value_{d} = lookup({d}, .strict, names[{d}]) orelse return error.Missing;\n", .{ i, i, i });
    const initial = live(c);
    try view.setPatch(src.items);
    if (view.patch.?.unified_rows.len != 10001) return error.InvalidDiff;
    report("Diff, parsed 10000 additions", live(c) - initial);
    var max_live: usize = 0;
    for (0..9) |i| {
        try ctx.beginFrame(900, 720, 1, 1 + @as(f64, @floatFromInt(i)) / 60);
        view.scroll = @as(f32, @floatFromInt(i)) * 20480;
        try files.paintDiff(ctx, ui.widgets.rect(12, 12, 860, 680), &view, 0, i % 2 == 0, 903, .en);
        _ = try ctx.finishFrame(false);
        max_live = @max(max_live, live(c) - initial);
    }
    report("Diff, maximum after a scroll frame", max_live);
}

// Page through the real history collector so deduplication, arena growth and
// joining the live tail have the same ownership as an IPC history response.
const ShortReplies = struct {
    allocator: std.mem.Allocator,
    const Cache = @typeInfo(@typeInfo(@FieldType(app.AppStore, "history_cache")).optional.child).pointer.child;
    const count = 30_000;

    fn collect(a: std.mem.Allocator) !*Cache {
        return Cache.collect(a, count + 1, ShortReplies{ .allocator = a }, .{});
    }

    fn select(store: *app.AppStore, thread: []const u8) !void {
        try store.select("p", thread);
        const a = store.allocator;
        const snap = try std.json.Stringify.valueAlloc(a, .{
            .CutoffSeq = count + 1,
            .Projects = .{.{ .ID = "p", .Name = "Lab" }},
            .Threads = .{.{ .ID = thread, .ProjectID = "p", .Title = "Dense short replies", .Runtime = "codex" }},
            .Timeline = .{.{ .ID = "end", .Seq = count + 1, .Kind = "assistant", .Text = "Done.", .Status = "completed" }},
        }, .{});
        defer a.free(snap);
        try store.applySnapshot(try p.parse(p.Snapshot, a, snap), thread);
    }

    const Page = struct {
        arena: std.heap.ArenaAllocator,
        value: p.History,

        pub fn deinit(page: Page) void {
            page.arena.deinit();
        }
    };

    pub fn read(source: ShortReplies, before: i64) !Page {
        var arena = std.heap.ArenaAllocator.init(source.allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        const first = @max(1, before - 240);
        const rows = try a.alloc(p.Entry, @intCast(before - first));
        for (rows, 0..) |*row, i| {
            const seq = first + @as(i64, @intCast(i));
            row.* = .{
                .Seq = seq,
                .ID = try std.fmt.allocPrint(a, "msg-{d}", .{seq}),
                .RunID = try std.fmt.allocPrint(a, "run-{d}", .{@divTrunc(seq - 1, 2)}),
                .Kind = if (@mod(seq, 2) == 1) "user" else "assistant",
                .Runtime = "codex",
                .Text = try std.fmt.allocPrint(a, "This is a short conversation message number {d}.", .{seq}),
                .Status = "completed",
            };
        }
        return .{ .arena = arena, .value = .{ .Before = before, .Entries = rows, .HasOlder = first > 1 } };
    }
};

fn denseHistory(c: *Counter) !void {
    const a = c.allocator();
    const ctx = try ui.widgets.UiContext.init(a, null);
    defer ctx.deinit();
    var work = try wb.WorkbenchState.init(a);
    defer work.deinit();
    var store = try app.AppStore.init(a, "bench");
    defer store.deinit();
    store.connected = true;
    try ShortReplies.select(&store, "t");
    store.history_cache = try ShortReplies.collect(a);
    store.history_version += 1;
    report("30k history before layout", live(c));
    for (0..10) |i| {
        try ctx.beginFrame(2560, 1392, 1.25, 1 + @as(f64, @floatFromInt(i)) / 60);
        _ = try wb.paintOnBackdrop(ctx, &work, &store, ctx.viewport);
        _ = try ctx.finishFrame(false);
    }
    if (work.timeline.rows_painted == 0 or work.timeline.segments.items.len != ShortReplies.count + 1) return error.IncorrectHistory;
    report("30k history frame 10", live(c));
    try store.select("p", "next");
    for (0..5) |i| {
        try ctx.beginFrame(2560, 1392, 1.25, 3 + @as(f64, @floatFromInt(i)) / 60);
        _ = try wb.paintOnBackdrop(ctx, &work, &store, ctx.viewport);
        _ = try ctx.finishFrame(false);
    }
    if (store.history_cache != null or work.timeline.segments.items.len != 0) return error.StaleRows;
    report("After switch to empty thread", live(c));
}

// Keep the two published prefixes outside the timed operation. Include the
// actual selection, snapshot adoption, layout and first frame of the new tab.
fn historySwitches(c: *Counter, io: std.Io) !void {
    const a = c.allocator();
    const ctx = try ui.widgets.UiContext.init(a, null);
    defer ctx.deinit();
    var work = try wb.WorkbenchState.init(a);
    defer work.deinit();
    var store = try app.AppStore.init(a, "bench");
    defer store.deinit();
    store.connected = true;
    const left = try ShortReplies.collect(a);
    defer left.release();
    const right = try ShortReplies.collect(a);
    defer right.release();
    var samples: [20]u64 = undefined;
    for (0..samples.len + 2) |i| {
        const start = std.Io.Clock.awake.now(io);
        try ShortReplies.select(&store, if (i % 2 == 0) "a" else "b");
        store.history_cache = (if (i % 2 == 0) left else right).retain();
        store.history_version += 1;
        try ctx.beginFrame(2560, 1392, 1.25, 1 + @as(f64, @floatFromInt(i)));
        _ = try wb.paintOnBackdrop(ctx, &work, &store, ctx.viewport);
        _ = try ctx.finishFrame(false);
        const end = std.Io.Clock.awake.now(io);
        if (i >= 2) samples[i - 2] = @intCast(end.nanoseconds - start.nanoseconds);
        if (work.timeline.rows_painted == 0 or work.timeline.segments.items.len != ShortReplies.count + 1) return error.IncorrectHistory;
    }
    std.mem.sort(u64, &samples, {}, std.sort.asc(u64));
    std.debug.print("30k history switch | p50 {d} us, p95 {d} us\n", .{ samples[9] / 1000, samples[18] / 1000 });
}

fn glyphSizes(c: *Counter) !void {
    var engine = try ui.text.Engine.init(c.allocator());
    defer engine.deinit();
    const base = live(c);
    for ([_]f32{ 16, 20, 24, 28, 32 }) |px| {
        for (0..3000) |i| _ = try engine.glyph(@intCast(0x4e00 + i), .{ .px = px });
        engine.trimIdle();
        std.debug.print("CJK {d}px | {d} glyphs, {d} mask bytes, {d} net live bytes\n", .{
            px, engine.cache.count(), engine.mask.pixels.len, live(c) -| base,
        });
    }
}

fn scroll4K(c: *Counter) !void {
    const a = c.allocator();
    const width = 3840;
    const height = 2160;
    const scale = 2;
    const renderer = try gpu.Renderer.open(null, width, height, scale);
    defer renderer.close();
    const ctx = try ui.widgets.UiContext.init(a, renderer);
    defer ctx.deinit();
    var work = try wb.WorkbenchState.init(a);
    defer work.deinit();
    var store = try app.AppStore.init(a, "bench");
    defer store.deinit();
    store.connected = true;
    try store.select("p", "t");
    {
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(a);
        for (0..24576) |i| try body.print(a, "Record {d} describes a workspace update with a **summary** and a short review. " ++
            "At step {d} the tests completed and the review notes were added to the log.\n\n", .{ i, i });
        const snap = try std.json.Stringify.valueAlloc(a, .{
            .CutoffSeq = 3,
            .Projects = .{.{ .ID = "p", .Name = "Memory lab" }},
            .Threads = .{.{ .ID = "t", .ProjectID = "p", .Title = "4K workbench", .Runtime = "codex" }},
            .Runs = .{.{ .ID = "run", .ThreadID = "t", .ProjectID = "p", .State = "running", .Runtime = "codex" }},
            .Timeline = .{
                .{ .ID = "report", .Seq = 1, .Kind = "assistant", .Text = body.items, .Status = "completed" },
                .{ .ID = "command", .Seq = 2, .Kind = "tool", .RunID = "run", .Status = "running" },
                .{ .ID = "reply", .Seq = 3, .Kind = "assistant", .RunID = "run", .Text = "Still testing." },
            },
        }, .{});
        defer a.free(snap);
        try store.applySnapshot(try p.parse(p.Snapshot, a, snap), "t");
    }
    // Exercise real timeline updates and GPU submissions, without a window,
    // VSync, daemon or presentation surfaces. Wait for rendering to complete
    // before each sample. Process accounting matches the runtime monitor.
    var sampler: metrics.Sampler = .{};
    defer sampler.deinit(std.heap.c_allocator);
    var output: [16 * 1024]u8 = @splat('x');
    var samples: [13]u64 = undefined;
    var min_y: f64 = std.math.inf(f64);
    var max_y: f64 = 0;
    for (0..97) |i| {
        _ = try std.fmt.bufPrint(&output, "test {d:0>5} ", .{i});
        {
            const delta = try std.json.Stringify.valueAlloc(a, .{.{
                .ID = "command",
                .Seq = 2,
                .Kind = "tool",
                .RunID = "run",
                .Status = "running",
                .OutputTail = &output,
            }}, .{});
            defer a.free(delta);
            try store.applySnapshotV2(.{
                .timeline = try p.parse(?[]const p.Entry, a, delta),
                .timeline_delta = true,
                .cutoff_seq = @intCast(i + 4),
            }, "t");
        }
        const list = &work.timeline.list;
        const frame: f64 = @floatFromInt(i);
        if (i > 0) list.scrollTo(if (i <= 64) list.maxScroll() - frame * 96 else (96 - frame) * list.maxScroll() / 32);
        try ctx.beginFrame(width, height, scale, 1 + frame / 60);
        _ = try wb.paintOnBackdrop(ctx, &work, &store, ctx.viewport);
        _ = try ctx.finishFrame(false);
        _ = renderer.gpuTime(true);
        min_y = @min(min_y, list.scroll_y);
        max_y = @max(max_y, list.scroll_y);
        if (work.timeline.rows_painted == 0 or store.timeline.len != 3 or
            !std.mem.eql(u8, store.timeline[1].OutputTail, &output)) return error.IncorrectLiveFrame;
        if (i % 8 != 0) continue;
        const resident = try sampleProcess(&sampler);
        samples[i / 8] = resident;
        std.debug.print("4K frame {d}, y={d:.0} | {d} process bytes, {d} live bytes\n", .{ i, list.scroll_y, resident, live(c) });
    }
    if (max_y - min_y < 100000) return error.InsufficientScroll;
    std.mem.sort(u64, samples[0..], {}, std.sort.asc(u64));
    std.debug.print("4K process | {d} median bytes, {d} maximum sampled bytes\n", .{ samples[6], samples[12] });
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len > 1) {
        if (args.len != 2) return error.InvalidArgument;
        var c = Counter{};
        if (std.mem.eql(u8, args[1], "gpu")) {
            try scroll4K(&c);
        } else if (std.mem.eql(u8, args[1], "soak")) {
            try toolFrames(&c, .soak, null);
        } else if (std.mem.eql(u8, args[1], "stream")) {
            try toolFrames(&c, .stream, null);
        } else if (std.mem.eql(u8, args[1], "preview")) {
            for ([_]PreviewProfile.Pattern{ .header, .lines }) |pattern| {
                var profile = PreviewProfile{ .io = init.io, .pattern = pattern };
                c = .{};
                try toolFrames(&c, .stream, &profile);
                if (live(&c) != 0) return error.AllocationLeak;
            }
            return;
        } else return error.InvalidArgument;
        if (live(&c) != 0) return error.AllocationLeak;
        return;
    }
    inline for (.{ timeline, textLayouts, markdown, codeBlock, tableReport, preview, terminals, largeDiff, runningWorkbench, denseHistory, glyphSizes }, .{ "Timeline", "Text", "Markdown", "Code", "Table", "Screenshot", "Terminal", "Diff", "Workbench", "Dense", "Glyphs" }) |run, name| {
        var c = Counter{};
        try run(&c);
        std.debug.print("{s} | {d} peak bytes including setup and scratch\n", .{ name, c.peak });
        if (live(&c) != 0) {
            std.debug.print("{s} | {d} bytes still live after teardown\n", .{ name, live(&c) });
            return error.AllocationLeak;
        }
    }
    var counter = Counter{};
    try historySwitches(&counter, init.io);
    if (live(&counter) != 0) return error.AllocationLeak;
}
