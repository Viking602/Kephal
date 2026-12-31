//! Automated Before-vs-After CPU, IPC, and renderer performance benchmark suite for Kephal.
//! Run with:
//!   (cd gui && zig build perf-bench -Doptimize=ReleaseFast ...)
const std = @import("std");
const shared = @import("shared");
const core = @import("core");
const rich = @import("rich");
const app = @import("app");
const ui = @import("ui");
const gpu = @import("gpu");
const wb = @import("workbench");
const ws = @import("workspace");

const Rect = ui.widgets.Rect;
const rect = ui.widgets.rect;

const Stats = struct {
    mean_us: f64,
    p50_us: f64,
    p95_us: f64,
    max_us: f64,
};

fn computeStats(samples_ns: []u64) Stats {
    if (samples_ns.len == 0) return .{ .mean_us = 0, .p50_us = 0, .p95_us = 0, .max_us = 0 };
    var sum: u128 = 0;
    var max_v: u64 = 0;
    for (samples_ns) |v| {
        sum += v;
        if (v > max_v) max_v = v;
    }
    std.mem.sortUnstable(u64, samples_ns, {}, std.sort.asc(u64));
    return .{
        .mean_us = @as(f64, @floatFromInt(sum)) / @as(f64, @floatFromInt(samples_ns.len)) / 1000.0,
        .p50_us = @as(f64, @floatFromInt(samples_ns[samples_ns.len / 2])) / 1000.0,
        .p95_us = @as(f64, @floatFromInt(samples_ns[@min(samples_ns.len - 1, (samples_ns.len * 95) / 100)])) / 1000.0,
        .max_us = @as(f64, @floatFromInt(max_v)) / 1000.0,
    };
}

fn nowNs(io: std.Io) i96 {
    return std.Io.Clock.awake.now(io).nanoseconds;
}

fn elapsedNs(io: std.Io, t0: i96) u64 {
    const dt = nowNs(io) - t0;
    return if (dt > 0) @intCast(dt) else 0;
}

fn ratio(before: f64, after: f64) f64 {
    return if (after > 0.0001) before / after else 0.0;
}

// ── [1] EditorCore: Legacy flat ArrayList + O(N) line_starts vs GapBuffer + lazy line_delta ──
fn benchEditorGapBuffer(a: std.mem.Allocator, io: std.Io) !void {
    const line_text = "pub fn computeValue(x: usize) usize { return x * 3 + 1; }\n";
    const num_lines: usize = 200_000;
    const raw = try a.alloc(u8, line_text.len * num_lines);
    defer a.free(raw);
    for (0..num_lines) |i| @memcpy(raw[i * line_text.len ..][0..line_text.len], line_text);

    // BEFORE (Legacy): flat ArrayList(u8) insert at byte 0 (memmove 11.1 MB) + O(N) line_starts shift + full slice dirty check + 60 line reads.
    var flat_buf: std.ArrayList(u8) = .empty;
    defer flat_buf.deinit(a);
    try flat_buf.appendSlice(a, raw);
    var flat_lines: std.ArrayList(usize) = .empty;
    defer flat_lines.deinit(a);
    try flat_lines.ensureTotalCapacity(a, num_lines + 1);
    flat_lines.appendAssumeCapacity(0);
    for (raw, 0..) |b, idx| if (b == '\n') flat_lines.appendAssumeCapacity(idx + 1);

    var before_samples: [40]u64 = undefined;
    var sink: usize = 0;
    for (&before_samples, 0..) |*slot, i| {
        const t0 = nowNs(io);
        const ch: []const u8 = if (i % 40 == 39) "\n" else "a";
        try flat_buf.replaceRange(a, 0, 0, ch);
        if (ch[0] == '\n') {
            try flat_lines.insert(a, 1, 1);
            for (flat_lines.items[2..]) |*s| s.* += 1;
        } else {
            for (flat_lines.items[1..]) |*s| s.* += 1;
        }
        if (std.mem.eql(u8, flat_buf.items, raw)) sink +%= 1;
        for (0..60) |ln| {
            const start = flat_lines.items[ln];
            const end = flat_lines.items[ln + 1];
            sink +%= end - start;
        }
        slot.* = elapsedNs(io, t0);
    }

    // AFTER (Optimized): EditorCore GapBuffer + lazy line_delta + zero-collapse eqlText + lineSliceInto.
    var ed = try core.editor_core.EditorCore.init(a, .{});
    defer ed.deinit();
    try ed.setText(raw);
    ed.setSelection(0, 0);
    var scratch: std.ArrayList(u8) = .empty;
    defer scratch.deinit(a);
    var after_samples: [500]u64 = undefined;
    for (&after_samples, 0..) |*slot, i| {
        const t0 = nowNs(io);
        if (i % 40 == 39) {
            try ed.insertNewline();
        } else {
            try ed.insertText("a");
        }
        if (ed.eqlText(raw)) sink +%= 1;
        for (0..60) |ln| {
            const s = try ed.lineSliceInto(ln, &scratch, a);
            sink +%= s.len;
        }
        slot.* = elapsedNs(io, t0);
    }
    std.mem.doNotOptimizeAway(&sink);

    const b = computeStats(&before_samples);
    const o = computeStats(&after_samples);
    std.debug.print(
        "[1] EditorCore 200k-line ({d:.1} MB) Head Typing + Dirty + 60-Line Read\n" ++
            "    Before (flat ArrayList + O(N) lines): p50={d:.1} us  p95={d:.1} us\n" ++
            "    After  (GapBuffer + lazy line_delta): p50={d:.2} us  p95={d:.2} us  -> {d:.0}x faster\n",
        .{ @as(f64, @floatFromInt(raw.len)) / (1024.0 * 1024.0), b.p50_us, b.p95_us, o.p50_us, o.p95_us, ratio(b.p50_us, o.p50_us) },
    );
}

// ── [2] VirtualList: Naive O(N) prefix height scan vs Fenwick Tree O(log N) ──
fn benchVirtualList(a: std.mem.Allocator, io: std.Io) !void {
    const n_rows: usize = 100_000;
    const heights = try a.alloc(f64, n_rows);
    defer a.free(heights);
    var list = core.virtual_list.VirtualList.init(a);
    defer list.deinit();
    list.setEstimatedHeight(54.0);
    try list.setItemCount(n_rows);
    for (0..n_rows) |i| {
        const h: f64 = if (i % 7 == 0) 120.0 + @as(f64, @floatFromInt(i % 90)) else 54.0;
        heights[i] = h;
        if (i % 7 == 0) list.updateItemHeight(i, h);
    }
    const max_y = list.totalHeight();
    var sink: usize = 0;

    // BEFORE: O(N) linear scan over 100k row heights.
    const naive_queries: usize = 200;
    const bt0 = nowNs(io);
    for (0..naive_queries) |i| {
        const sy = @mod(@as(f64, @floatFromInt(i)) * 7919.3, @max(1.0, max_y - 800.0));
        const lo_y = @max(0.0, sy - 200.0);
        const hi_y = sy + 1000.0;
        var y: f64 = 0;
        var first: usize = n_rows;
        var last: usize = n_rows;
        for (heights, 0..) |h, idx| {
            const next_y = y + h;
            if (first == n_rows and next_y > lo_y) first = idx;
            if (y >= hi_y) {
                last = idx;
                break;
            }
            y = next_y;
        }
        sink +%= first +% last;
    }
    const before_ns_per = @as(f64, @floatFromInt(elapsedNs(io, bt0))) / @as(f64, @floatFromInt(naive_queries));

    // AFTER: Fenwick Tree O(log N).
    const queries: usize = 20_000;
    const at0 = nowNs(io);
    for (0..queries) |i| {
        list.scroll_y = @mod(@as(f64, @floatFromInt(i)) * 7919.3, @max(1.0, max_y - 800.0));
        const r = list.visibleRange(800.0, 200.0);
        sink +%= r.first +% r.last;
    }
    const after_ns_per = @as(f64, @floatFromInt(elapsedNs(io, at0))) / @as(f64, @floatFromInt(queries));
    std.mem.doNotOptimizeAway(&sink);
    std.debug.print(
        "[2] VirtualList 100k Variable Rows Viewport Query\n" ++
            "    Before (linear scan):   {d:.2} us/query\n" ++
            "    After  (Fenwick tree):  {d:.3} us/query ({d:.0} ns)  -> {d:.0}x faster\n",
        .{ before_ns_per / 1000.0, after_ns_per / 1000.0, after_ns_per, ratio(before_ns_per, after_ns_per) },
    );
}

// ── [3] Streaming Markdown Code Block (400 lines Zig, tail frames 200..400) ──
fn benchStreamingCodeBlock(a: std.mem.Allocator, io: std.Io) !void {
    const c = try ui.widgets.UiContext.init(a, null);
    defer c.deinit();
    var work = try wb.WorkbenchState.init(a);
    defer work.deinit();
    var store = try wb.Store.init(a, "bench");
    defer store.deinit();
    var reveal: ui.stream_text.StreamReveal = .{};
    const total_lines: usize = 400;
    var line_buf: [128]u8 = undefined;
    const key: u64 = 0x57ea1001;

    // BEFORE (Legacy): state = null bypasses StreamingCodeState/StreamingFlow, re-tokenizing + re-laying out all lines every frame.
    var doc_before = rich.markdown.Document.init(a);
    defer doc_before.deinit();
    try doc_before.feed("```zig\n");
    var before_samples: [40]u64 = undefined;
    for (0..total_lines) |i| {
        const chunk = try std.fmt.bufPrint(&line_buf, "pub fn step_{d}(acc: *u64, idx: usize) void {{ acc.* +%= idx * {d} + 7; }}\n", .{ i, (i % 13) + 1 });
        try doc_before.feed(chunk);
        if (i >= 200 and i < 240) {
            const now = @as(f64, @floatFromInt(i + 1)) * 0.016;
            try c.beginFrame(900, 720, 1, now);
            var frame = wb.Frame{ .c = c, .s = &work, .store = &store, .snap = .{} };
            const scroll_y: f32 = -@max(0.0, @as(f32, @floatFromInt(i)) * 19.0 - 520.0);
            const t0 = nowNs(io);
            _ = try wb.markdown_view.paintProse(&frame, key, &doc_before, rect(12, scroll_y, 720, 0), true, null, 15, c.palette.text, .{
                .reveal = &reveal,
                .streaming = true,
            });
            before_samples[i - 200] = elapsedNs(io, t0);
            _ = try c.finishFrame(false);
        }
    }

    // AFTER (Optimized): StreamingCodeState + StreamingFlow incremental 1-line layout + O(1) clip slice.
    var md_state: wb.markdown_view.MarkdownState = .{};
    defer md_state.deinit(a);
    md_state.streaming_key = key;
    var doc_after = rich.markdown.Document.init(a);
    defer doc_after.deinit();
    try doc_after.feed("```zig\n");
    var after_samples: [200]u64 = undefined;
    for (0..total_lines) |i| {
        const chunk = try std.fmt.bufPrint(&line_buf, "pub fn step_{d}(acc: *u64, idx: usize) void {{ acc.* +%= idx * {d} + 7; }}\n", .{ i, (i % 13) + 1 });
        try doc_after.feed(chunk);
        const now = @as(f64, @floatFromInt(i + 1)) * 0.016;
        try c.beginFrame(900, 720, 1, now);
        var frame = wb.Frame{ .c = c, .s = &work, .store = &store, .snap = .{} };
        const scroll_y: f32 = -@max(0.0, @as(f32, @floatFromInt(i)) * 19.0 - 520.0);
        const t0 = nowNs(io);
        _ = try wb.markdown_view.paintProse(&frame, key, &doc_after, rect(12, scroll_y, 720, 0), true, &md_state, 15, c.palette.text, .{
            .reveal = &reveal,
            .streaming = true,
        });
        const dt = elapsedNs(io, t0);
        _ = try c.finishFrame(false);
        if (i >= 200) after_samples[i - 200] = dt;
    }

    const b = computeStats(&before_samples);
    const o = computeStats(&after_samples);
    std.debug.print(
        "[3] Streaming Markdown Code Block (400-line Zig, tail frames)\n" ++
            "    Before (full re-tokenize + re-layout): p50={d:.1} us  p95={d:.1} us\n" ++
            "    After  (StreamingFlow 1-line + slice): p50={d:.1} us  p95={d:.1} us  -> {d:.1}x faster\n",
        .{ b.p50_us, b.p95_us, o.p50_us, o.p95_us, ratio(b.p50_us, o.p50_us) },
    );
}

// ── [4] Long Markdown Scroll (300 blocks): linear block loop vs DocBlockLayout O(log B) skip ──
fn benchLongMarkdownScroll(a: std.mem.Allocator, io: std.Io) !void {
    const c = try ui.widgets.UiContext.init(a, null);
    defer c.deinit();
    c.profiler.setEnabled(true);
    var work = try wb.WorkbenchState.init(a);
    defer work.deinit();
    var store = try wb.Store.init(a, "bench");
    defer store.deinit();
    var md_state: wb.markdown_view.MarkdownState = .{};
    defer md_state.deinit(a);

    var md_src: std.ArrayList(u8) = .empty;
    defer md_src.deinit(a);
    var buf: [160]u8 = undefined;
    for (0..300) |i| {
        const s = if (i % 30 == 0)
            try std.fmt.bufPrint(&buf, "## Architecture Section {d}\n\n", .{i / 30})
        else
            try std.fmt.bufPrint(&buf, "Benchmark paragraph block {d}: verify `CachedFlow` and O(log B) prefix-sum viewport skip.\n\n", .{i});
        try md_src.appendSlice(a, s);
    }
    var doc = try rich.markdown.parse(a, md_src.items);
    defer doc.deinit();

    // Cold frame populates flow_cache + DocBlockLayout.
    try c.beginFrame(900, 720, 1, 1.0);
    var f0 = wb.Frame{ .c = c, .s = &work, .store = &store, .snap = .{} };
    const total_h = try wb.markdown_view.paintWithState(&f0, 0x300b10c, &doc, rect(12, 0, 720, 0), true, &md_state);
    _ = try c.finishFrame(false);

    // BEFORE (pre-#4B): flow_cache warm, but DocBlockLayout bypassed (streaming_key == key) -> visits all 300 blocks.
    md_state.streaming_key = 0x300b10c;
    var before_samples: [120]u64 = undefined;
    var before_hits: u64 = 0;
    for (&before_samples, 0..) |*slot, i| {
        const frac = @as(f32, @floatFromInt(i)) / 120.0;
        const scroll_y = -frac * @max(1.0, total_h - 720.0);
        try c.beginFrame(900, 720, 1, 1.5 + @as(f64, @floatFromInt(i + 1)) * 0.00416);
        var frame = wb.Frame{ .c = c, .s = &work, .store = &store, .snap = .{} };
        const t0 = nowNs(io);
        _ = try wb.markdown_view.paintWithState(&frame, 0x300b10c, &doc, rect(12, scroll_y, 720, 0), true, &md_state);
        slot.* = elapsedNs(io, t0);
        before_hits += c.profiler.current_work.flow_hits;
        _ = try c.finishFrame(false);
    }

    // AFTER (#4B): DocBlockLayout O(log B) binary-search prefix-sum skip.
    md_state.streaming_key = null;
    var after_samples: [120]u64 = undefined;
    var after_hits: u64 = 0;
    for (&after_samples, 0..) |*slot, i| {
        const frac = @as(f32, @floatFromInt(i)) / 120.0;
        const scroll_y = -frac * @max(1.0, total_h - 720.0);
        try c.beginFrame(900, 720, 1, 3.0 + @as(f64, @floatFromInt(i + 1)) * 0.00416);
        var frame = wb.Frame{ .c = c, .s = &work, .store = &store, .snap = .{} };
        const t0 = nowNs(io);
        _ = try wb.markdown_view.paintWithState(&frame, 0x300b10c, &doc, rect(12, scroll_y, 720, 0), true, &md_state);
        slot.* = elapsedNs(io, t0);
        after_hits += c.profiler.current_work.flow_hits;
        _ = try c.finishFrame(false);
    }
    const b = computeStats(&before_samples);
    const o = computeStats(&after_samples);
    std.debug.print(
        "[4] Long Markdown Scroll (300 blocks, 120 warm frames)\n" ++
            "    Before (300-block linear walk): p50={d:.1} us  p95={d:.1} us  (flow_hits={d:.0}/300)\n" ++
            "    After  (O(log B) prefix skip):  p50={d:.1} us  p95={d:.1} us  (flow_hits={d:.1}/300)  -> {d:.2}x faster\n",
        .{ b.p50_us, b.p95_us, @as(f64, @floatFromInt(before_hits)) / 120.0, o.p50_us, o.p95_us, @as(f64, @floatFromInt(after_hits)) / 120.0, ratio(b.p50_us, o.p50_us) },
    );
}

// ── [5] 100-File Large Diff (4,000 lines): Eager all-file tokenize vs Lazy per-file setPatch ──
fn benchLargeDiff(a: std.mem.Allocator, io: std.Io) !void {
    const c = try ui.widgets.UiContext.init(a, null);
    defer c.deinit();

    var patch: std.ArrayList(u8) = .empty;
    defer patch.deinit(a);
    var line_buf: [160]u8 = undefined;
    for (0..100) |fi| {
        const hdr = try std.fmt.bufPrint(&line_buf, "diff --git a/src/mod_{d}.zig b/src/mod_{d}.zig\n--- a/src/mod_{d}.zig\n+++ b/src/mod_{d}.zig\n@@ -1,20 +1,20 @@\n", .{ fi, fi, fi, fi });
        try patch.appendSlice(a, hdr);
        for (0..20) |li| {
            const del = try std.fmt.bufPrint(&line_buf, "-const old_val_{d}: usize = {d}; // comment\n", .{ li, fi * 100 + li });
            try patch.appendSlice(a, del);
            const add = try std.fmt.bufPrint(&line_buf, "+const new_val_{d}: usize = {d}; // updated\n", .{ li, fi * 100 + li + 1 });
            try patch.appendSlice(a, add);
        }
    }

    // BEFORE (Legacy): setPatch + eager tokenization of all 100 files upfront.
    var eager_samples: [10]u64 = undefined;
    var tok_sink: usize = 0;
    for (&eager_samples) |*slot| {
        var diff_before = ws.files_diff.DiffView.init(a);
        defer diff_before.deinit();
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const t0 = nowNs(io);
        try diff_before.setPatch(patch.items);
        var ls: rich.syntax.LineState = .{};
        var it = std.mem.splitScalar(u8, patch.items, '\n');
        while (it.next()) |ln| {
            if (ln.len > 1 and (ln[0] == '+' or ln[0] == '-')) {
                const toks = try rich.syntax.tokenizeLine(arena.allocator(), .zig, ln[1..], &ls);
                tok_sink +%= toks.len;
            }
        }
        slot.* = elapsedNs(io, t0);
    }
    std.mem.doNotOptimizeAway(&tok_sink);

    // AFTER (Optimized): lazy per-file setPatch (defers tokenization to visible files in paintDiff).
    var lazy_samples: [10]u64 = undefined;
    var diff = ws.files_diff.DiffView.init(a);
    defer diff.deinit();
    for (&lazy_samples) |*slot| {
        const t0 = nowNs(io);
        try diff.setPatch(patch.items);
        slot.* = elapsedNs(io, t0);
    }

    var paint_samples: [60]u64 = undefined;
    for (&paint_samples, 0..) |*slot, i| {
        try c.beginFrame(900, 720, 1, 1.0 + @as(f64, @floatFromInt(i)) * 0.008);
        diff.scroll = @as(f32, @floatFromInt(i)) * 8.0;
        const t0 = nowNs(io);
        try ws.files_diff.paintDiff(c, rect(0, 0, 860, 680), &diff, 0, false, 0xd1ff001, .en);
        slot.* = elapsedNs(io, t0);
        _ = try c.finishFrame(false);
    }
    const eb = computeStats(&eager_samples);
    const lb = computeStats(&lazy_samples);
    const ps = computeStats(&paint_samples);
    std.debug.print(
        "[5] 100-File Large Diff (4,000 lines)\n" ++
            "    Before (eager tokenize all 100):  setPatch p50={d:.2} ms\n" ++
            "    After  (lazy per-file setPatch):  setPatch p50={d:.2} ms  -> {d:.2}x faster  (paintDiff p50={d:.1} us)\n",
        .{ eb.p50_us / 1000.0, lb.p50_us / 1000.0, ratio(eb.p50_us, lb.p50_us), ps.p50_us },
    );
}

// ── [6] Stationary Island Retained Display List (32 rows, offscreen renderer) ──
fn paintStationarySidebarMock(c: *ui.widgets.UiContext, bounds: Rect) !void {
    try c.scene.pushClip(c.pixels(bounds), 13 * c.scale);
    defer c.scene.popClip() catch {};
    try c.border(bounds, 14, c.palette.surface, c.palette.border_subtle, 1);
    var label_buf: [48]u8 = undefined;
    for (0..32) |i| {
        const row = rect(bounds.x + 8, bounds.y + 10 + @as(f32, @floatFromInt(i)) * 28, bounds.w - 16, 24);
        if (row.y >= bounds.bottom()) break;
        _ = try c.control(ui.widgets.childId(0x51de0000, i), row, true);
        if (i == 3) try c.box(row, 8, c.palette.surface_hover);
        try c.icon(.message_square, rect(row.x + 8, row.y + 5, 14, 14), c.palette.icon_muted);
        const text = std.fmt.bufPrint(&label_buf, "Session #{d}: Architecture review", .{i + 1}) catch "Session";
        try c.label(rect(row.x + 28, row.y, row.w - 34, row.h), text, 12.5, c.palette.text, false);
    }
}

fn benchStationaryIsland(a: std.mem.Allocator, io: std.Io) !void {
    const renderer: ?*gpu.Renderer = gpu.Renderer.open(null, 1280, 720, 1) catch |err| if (@import("builtin").os.tag == .macos) return err else null;
    defer if (renderer) |r| r.close();

    const c = try ui.widgets.UiContext.init(a, renderer);
    defer c.deinit();
    c.pointer = .{ .x = 900, .y = 400 };
    const sb_bounds = rect(10, 50, 260, 660);
    const isl_id: u64 = 0x151a4d99;

    for (0..3) |w| {
        try c.beginFrame(1280, 720, 1, 0.1 * @as(f64, @floatFromInt(w + 1)));
        try paintStationarySidebarMock(c, sb_bounds);
        _ = try c.finishFrame(false);
    }

    // BEFORE: Immediate-mode rebuild + Wyhash every frame.
    var uncached_ns: [60]u64 = undefined;
    for (&uncached_ns, 0..) |*slot, i| {
        const t0 = nowNs(io);
        try c.beginFrame(1280, 720, 1, 1.0 + @as(f64, @floatFromInt(i)) * 0.016);
        try paintStationarySidebarMock(c, sb_bounds);
        if (i % 2 == 0) try c.box(rect(600, 300, 2, 18), 0, c.palette.accent);
        _ = try c.finishFrame(false);
        slot.* = elapsedNs(io, t0);
    }

    // AFTER: Retained Island Display List + precomputed Stamp replay.
    c.clearIslands();
    try c.beginFrame(1280, 720, 1, 2.5);
    const rec = c.beginIslandRecord(isl_id, sb_bounds, 0xabcdef);
    try paintStationarySidebarMock(c, sb_bounds);
    try c.finishIslandRecord(rec);
    _ = try c.finishFrame(false);

    var cached_ns: [120]u64 = undefined;
    var hits: usize = 0;
    for (&cached_ns, 0..) |*slot, i| {
        const t0 = nowNs(io);
        try c.beginFrame(1280, 720, 1, 3.0 + @as(f64, @floatFromInt(i)) * 0.016);
        if (try c.tryReplayIsland(isl_id, sb_bounds, 0xabcdef)) {
            hits += 1;
        } else {
            try paintStationarySidebarMock(c, sb_bounds);
        }
        if (i % 2 == 0) try c.box(rect(600, 300, 2, 18), 0, c.palette.accent);
        _ = try c.finishFrame(false);
        slot.* = elapsedNs(io, t0);
    }
    const unc = computeStats(&uncached_ns);
    const cac = computeStats(&cached_ns);
    std.debug.print(
        "[6] Stationary 32-Row Sidebar Island (renderer={s}, hits={d}/120)\n" ++
            "    Before (Immediate Mode rebuild):  p50={d:.1} us  p95={d:.1} us\n" ++
            "    After  (Island Retained Replay):  p50={d:.1} us  p95={d:.1} us  -> {d:.2}x faster\n",
        .{ if (renderer) |r| std.mem.sliceTo(&r.stats.adapter_name, 0) else "none", hits, unc.p50_us, unc.p95_us, cac.p50_us, cac.p95_us, ratio(unc.p50_us, cac.p50_us) },
    );
}

// ── [7] Text Engine: layoutLines copy + color-bust reshape vs color-decoupled layoutLinesReadOnly ──
fn benchTextEngine(a: std.mem.Allocator, io: std.Io) !void {
    const c = try ui.widgets.UiContext.init(a, null);
    defer c.deinit();
    const paragraph = "Kephal combines native Core Animation/D3D11/Vulkan rendering with color-decoupled HarfBuzz shaping, zero-copy cached layout borrows, and persistent binary IPC v2 streams for zero-jank AI engineering workflows.";
    const spec_base = ui.text.FontSpec{ .px = 14, .weight = .regular };
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();

    // Warm up caches once.
    {
        var warm = try c.text.layoutLinesReadOnly(arena.allocator(), paragraph, spec_base, 360, .word, false);
        warm.deinit();
    }

    // BEFORE (Legacy layoutLines copying cells/lines/stops on every hit).
    var copy_samples: [200]u64 = undefined;
    var sink: usize = 0;
    for (&copy_samples) |*slot| {
        _ = arena.reset(.retain_capacity);
        const t0 = nowNs(io);
        var lay = try c.text.layoutLines(arena.allocator(), paragraph, spec_base, 360, .word, false);
        sink +%= lay.lines.items.len +% lay.cells.items.len;
        lay.deinit();
        slot.* = elapsedNs(io, t0);
    }

    // AFTER (Optimized layoutLinesReadOnly zero-copy borrow).
    var borrow_samples: [200]u64 = undefined;
    for (&borrow_samples) |*slot| {
        const t0 = nowNs(io);
        var ref = try c.text.layoutLinesReadOnly(arena.allocator(), paragraph, spec_base, 360, .word, false);
        const l = ref.get();
        sink +%= l.lines.items.len +% l.cells.items.len;
        ref.deinit();
        slot.* = elapsedNs(io, t0);
    }

    // Color-decoupled shaping: varying ink color 200 times (hover/shimmer/theme) hits cached ShapeData!
    // Compare against cold HarfBuzz reshape (distinct strings) to show color-change speedup.
    var cold_shape_samples: [200]u64 = undefined;
    var uniq_buf: [80]u8 = undefined;
    for (&cold_shape_samples, 0..) |*slot, i| {
        const txt = try std.fmt.bufPrint(&uniq_buf, "Hover shimmer color item #{d:0>4}: HarfBuzz reshape baseline text", .{i});
        const span = [1]ui.text.InlineSpan{.{ .text = txt, .spec = spec_base, .color = ui.theme.rgba(@intCast((i * 17) & 0xff), 0x80, 0xc0, 1.0) }};
        const t0 = nowNs(io);
        var shaped = try c.text.shapeInline(&span);
        sink +%= @as(usize, @intFromFloat(shaped.width));
        shaped.deinit();
        slot.* = elapsedNs(io, t0);
    }

    var color_samples: [200]u64 = undefined;
    const warm_txt = "Hover shimmer color item #0000: HarfBuzz reshape baseline text";
    for (&color_samples, 0..) |*slot, i| {
        const span = [1]ui.text.InlineSpan{.{ .text = warm_txt, .spec = spec_base, .color = ui.theme.rgba(@intCast((i * 17) & 0xff), 0x80, 0xc0, 1.0) }};
        const t0 = nowNs(io);
        var shaped = try c.text.shapeInline(&span);
        sink +%= @as(usize, @intFromFloat(shaped.width));
        shaped.deinit();
        slot.* = elapsedNs(io, t0);
    }
    std.mem.doNotOptimizeAway(&sink);

    const cp = computeStats(&copy_samples);
    const br = computeStats(&borrow_samples);
    const cs = computeStats(&cold_shape_samples);
    const cl = computeStats(&color_samples);
    std.debug.print(
        "[7] Text Engine Cache, Color Decoupling & Zero-Copy Borrow\n" ++
            "    Layout hit Before (layoutLines 3x copy):        p50={d:.2} us  p95={d:.2} us\n" ++
            "    Layout hit After  (layoutLinesReadOnly borrow): p50={d:.2} us  p95={d:.2} us  -> {d:.2}x faster\n" ++
            "    Color-change Before (reshape on color change):  p50={d:.2} us  p95={d:.2} us\n" ++
            "    Color-change After  (color-decoupled hit):      p50={d:.2} us  p95={d:.2} us  -> {d:.1}x faster\n",
        .{ cp.p50_us, cp.p95_us, br.p50_us, br.p95_us, ratio(cp.p50_us, br.p50_us), cs.p50_us, cs.p95_us, cl.p50_us, cl.p95_us, ratio(cs.p50_us, cl.p50_us) },
    );
}

// ── [8] & [9] Real Local Named Pipe IPC: v1 JSON vs v2 Persistent + 6-Domain RawSegments ──
fn buildRealisticDomains(a: std.mem.Allocator) !struct {
    projects: []u8,
    threads: []u8,
    runs: []u8,
    approvals: []u8,
    tasks: []u8,
    initial_timeline: []u8,
    full_v1_delta_a: []u8,
    full_v1_delta_b: []u8,
    v2_delta_segs_a: []u8,
    v2_delta_segs_b: []u8,
    v2_cold_segs: []u8,
} {
    var projects: std.ArrayList(u8) = .empty;
    errdefer projects.deinit(a);
    try projects.append(a, '[');
    var tmp: [256]u8 = undefined;
    for (0..20) |i| {
        if (i > 0) try projects.append(a, ',');
        const s = try std.fmt.bufPrint(&tmp, "{{\"ID\":\"proj-{d}\",\"Name\":\"Workspace Project {d}\",\"Path\":\"D:/code/project-{d}\",\"DefaultRuntime\":\"codex\"}}", .{ i, i, i });
        try projects.appendSlice(a, s);
    }
    try projects.append(a, ']');

    var threads: std.ArrayList(u8) = .empty;
    errdefer threads.deinit(a);
    try threads.append(a, '[');
    for (0..100) |i| {
        if (i > 0) try threads.append(a, ',');
        const s = try std.fmt.bufPrint(&tmp, "{{\"ID\":\"thread-{d}\",\"ProjectID\":\"proj-{d}\",\"Title\":\"Session {d}: performance & architecture\",\"Runtime\":\"codex\",\"Model\":\"gpt-5.4\",\"UpdatedAt\":\"2026-12-19T11:30:00Z\"}}", .{ i, i % 20, i });
        try threads.appendSlice(a, s);
    }
    try threads.append(a, ']');

    var runs: std.ArrayList(u8) = .empty;
    errdefer runs.deinit(a);
    try runs.append(a, '[');
    for (0..12) |i| {
        if (i > 0) try runs.append(a, ',');
        const state = if (i == 0) "running" else "completed";
        const s = try std.fmt.bufPrint(&tmp, "{{\"ID\":\"run-{d}\",\"ThreadID\":\"thread-{d}\",\"State\":\"{s}\",\"Runtime\":\"codex\",\"Epoch\":{d}}}", .{ i, i, state, i + 1 });
        try runs.appendSlice(a, s);
    }
    try runs.append(a, ']');

    const approvals = try a.dupe(u8, "[]");
    errdefer a.free(approvals);

    var tasks: std.ArrayList(u8) = .empty;
    errdefer tasks.deinit(a);
    try tasks.append(a, '[');
    for (0..40) |i| {
        if (i > 0) try tasks.append(a, ',');
        const s = try std.fmt.bufPrint(&tmp, "{{\"ID\":\"task-{d}\",\"ProjectID\":\"proj-{d}\",\"Title\":\"Optimize subsystem {d}\",\"Status\":\"in_progress\"}}", .{ i, i % 20, i });
        try tasks.appendSlice(a, s);
    }
    try tasks.append(a, ']');

    var init_tl: std.ArrayList(u8) = .empty;
    errdefer init_tl.deinit(a);
    try init_tl.append(a, '[');
    for (0..150) |i| {
        if (i > 0) try init_tl.append(a, ',');
        const kind = if (i % 2 == 0) "input" else "assistant";
        const s = try std.fmt.bufPrint(&tmp, "{{\"ID\":\"e-{d}\",\"Seq\":{d},\"RunID\":\"run-0\",\"Kind\":\"{s}\",\"Text\":\"Conversation message #{d} discussing GPU rendering and IPC v2 streaming.\"}}", .{ i, i + 1, kind, i });
        try init_tl.appendSlice(a, s);
    }
    try init_tl.append(a, ']');

    const tail_entry_a = "[{\"ID\":\"e-149\",\"Seq\":150,\"RunID\":\"run-0\",\"Kind\":\"assistant\",\"Text\":\"Streaming assistant reply token chunk A updated in place with zero full-domain re-serialization.\"}]";
    const tail_entry_b = "[{\"ID\":\"e-149\",\"Seq\":150,\"RunID\":\"run-0\",\"Kind\":\"assistant\",\"Text\":\"Streaming assistant reply token chunk B updated in place with zero full-domain re-serialization.\"}]";

    // Legacy v1 full JSON snapshot carrying all 6 domains + 1-entry timeline delta.
    var v1_a: std.ArrayList(u8) = .empty;
    errdefer v1_a.deinit(a);
    try v1_a.appendSlice(a, "{\"CutoffSeq\":200,\"BrowserRevision\":3,\"Projects\":");
    try v1_a.appendSlice(a, projects.items);
    try v1_a.appendSlice(a, ",\"Threads\":");
    try v1_a.appendSlice(a, threads.items);
    try v1_a.appendSlice(a, ",\"Runs\":");
    try v1_a.appendSlice(a, runs.items);
    try v1_a.appendSlice(a, ",\"Approvals\":");
    try v1_a.appendSlice(a, approvals);
    try v1_a.appendSlice(a, ",\"Tasks\":");
    try v1_a.appendSlice(a, tasks.items);
    try v1_a.appendSlice(a, ",\"TimelineDelta\":true,\"HasOlder\":false,\"Timeline\":");
    const v1_prefix_len = v1_a.items.len;
    try v1_a.appendSlice(a, tail_entry_a);
    try v1_a.append(a, '}');

    var v1_b: std.ArrayList(u8) = .empty;
    errdefer v1_b.deinit(a);
    try v1_b.appendSlice(a, v1_a.items[0..v1_prefix_len]);
    try v1_b.appendSlice(a, tail_entry_b);
    try v1_b.append(a, '}');

    // v2 cold hydration RawSegments (all 5 domains + initial 150-entry timeline).
    var enc: shared.frame.RawSegmentsEncoder = .{};
    defer enc.deinit(a);
    try enc.begin(a, 150, 3);
    try enc.addSegment(a, .{ .domain = .projects, .rev = 2, .bytes = projects.items });
    try enc.addSegment(a, .{ .domain = .threads, .rev = 2, .bytes = threads.items });
    try enc.addSegment(a, .{ .domain = .runs, .rev = 2, .bytes = runs.items });
    try enc.addSegment(a, .{ .domain = .approvals, .rev = 2, .bytes = approvals });
    try enc.addSegment(a, .{ .domain = .tasks, .rev = 2, .bytes = tasks.items });
    try enc.addSegment(a, .{ .domain = .timeline, .flags = .{ .delta = false, .has_older = false }, .rev = 150, .bytes = init_tl.items });
    const v2_cold = try a.dupe(u8, enc.finish());
    errdefer a.free(v2_cold);

    // v2 incremental delta RawSegments (all 5 unchanged domains omitted -> ONLY 1-entry timeline!).
    try enc.begin(a, 200, 3);
    try enc.addSegment(a, .{ .domain = .timeline, .flags = .{ .delta = true, .has_older = false }, .rev = 200, .bytes = tail_entry_a });
    const v2_delta_a = try a.dupe(u8, enc.finish());
    errdefer a.free(v2_delta_a);

    try enc.begin(a, 200, 3);
    try enc.addSegment(a, .{ .domain = .timeline, .flags = .{ .delta = true, .has_older = false }, .rev = 200, .bytes = tail_entry_b });
    const v2_delta_b = try a.dupe(u8, enc.finish());

    return .{
        .projects = try projects.toOwnedSlice(a),
        .threads = try threads.toOwnedSlice(a),
        .runs = try runs.toOwnedSlice(a),
        .approvals = approvals,
        .tasks = try tasks.toOwnedSlice(a),
        .initial_timeline = try init_tl.toOwnedSlice(a),
        .full_v1_delta_a = try v1_a.toOwnedSlice(a),
        .full_v1_delta_b = try v1_b.toOwnedSlice(a),
        .v2_delta_segs_a = v2_delta_a,
        .v2_delta_segs_b = v2_delta_b,
        .v2_cold_segs = v2_cold,
    };
}

fn benchIpcV1VsV2(a: std.mem.Allocator, io: std.Io) !void {
    const dir = try std.fmt.allocPrint(a, "D:\\code\\Akivili\\.bench-ipc-{d}", .{@as(u64, @intCast(@max(0, nowNs(io))))});
    defer a.free(dir);

    const dom = try buildRealisticDomains(a);
    defer {
        a.free(dom.projects);
        a.free(dom.threads);
        a.free(dom.runs);
        a.free(dom.approvals);
        a.free(dom.tasks);
        a.free(dom.initial_timeline);
        a.free(dom.full_v1_delta_a);
        a.free(dom.full_v1_delta_b);
        a.free(dom.v2_delta_segs_a);
        a.free(dom.v2_delta_segs_b);
        a.free(dom.v2_cold_segs);
    }

    var listener = try shared.transport.Listener.bind(a, dir);
    errdefer listener.close();

    const Server = struct {
        listener: *shared.transport.Listener,
        alloc: std.mem.Allocator,
        v1_snap_a: []const u8,
        v1_snap_b: []const u8,
        v2_delta_a: []const u8,
        v2_delta_b: []const u8,
        v1_seq: usize = 0,
        v2_seq: usize = 0,
        stop: std.atomic.Value(bool) = .init(false),

        fn run(s: *@This()) void {
            while (!s.stop.load(.acquire)) {
                var conn = s.listener.accept() catch break;
                defer conn.close(s.alloc);
                const sniff = conn.sniffPrefix() catch continue;
                switch (sniff.version) {
                    .v1 => {
                        const body = conn.readV1BodyWithPrefix(s.alloc, &sniff.first4) catch continue;
                        const req = shared.protocol.parse(shared.protocol.V1Request, s.alloc, body) catch continue;
                        defer req.deinit();
                        const res_bytes = if (std.mem.eql(u8, req.value.method, "snapshot")) blk: {
                            const pick = if (s.v1_seq % 2 == 0) s.v1_snap_a else s.v1_snap_b;
                            s.v1_seq += 1;
                            break :blk pick;
                        } else "{\"Backend\":\"kephal\",\"BuildID\":\"bench:1:1\"}";
                        const reply = std.json.Stringify.valueAlloc(s.alloc, shared.protocol.V1Response{
                            .version = 1,
                            .request_id = req.value.request_id,
                            .result = .{ .bytes = res_bytes },
                        }, .{}) catch continue;
                        defer s.alloc.free(reply);
                        conn.writeV1Frame(s.alloc, reply) catch {};
                    },
                    .v2 => {
                        var first_prefix: ?[4]u8 = sniff.first4;
                        while (!s.stop.load(.acquire)) {
                            const msg = conn.readV2FrameWithPrefix(s.alloc, first_prefix) catch break;
                            first_prefix = null;
                            if (msg.header.kind != .req) continue;
                            const req = shared.frame.V2Request.decode(msg.body) catch break;
                            if (std.mem.eql(u8, req.method, "snapshot")) {
                                const pick = if (s.v2_seq % 2 == 0) s.v2_delta_a else s.v2_delta_b;
                                s.v2_seq += 1;
                                conn.writeV2Frame(s.alloc, .{
                                    .kind = .res_ok,
                                    .codec = .raw_segments,
                                    .stream_id = msg.header.stream_id,
                                    .body_len = 0,
                                }, pick) catch break;
                            } else {
                                conn.writeV2Frame(s.alloc, .{
                                    .kind = .res_ok,
                                    .codec = .json,
                                    .stream_id = msg.header.stream_id,
                                    .body_len = 0,
                                }, "{\"Backend\":\"kephal\",\"BuildID\":\"bench:1:1\"}") catch break;
                            }
                        }
                    },
                }
            }
        }
    };

    var srv: Server = .{
        .listener = &listener,
        .alloc = a,
        .v1_snap_a = dom.full_v1_delta_a,
        .v1_snap_b = dom.full_v1_delta_b,
        .v2_delta_a = dom.v2_delta_segs_a,
        .v2_delta_b = dom.v2_delta_segs_b,
    };
    const th = try std.Thread.spawn(.{}, Server.run, .{&srv});
    defer {
        srv.stop.store(true, .release);
        listener.close();
        th.join();
    }

    const v1_client: app.ipc_client.Client = .{ .io = io, .data_dir = dir };

    // Run all v1 benchmarks BEFORE opening the persistent v2 connection so the
    // single-threaded local server thread never blocks waiting on v2 while v1 dials.
    {
        const r = try v1_client.call(a, "ping", "", "null", 5000);
        r.deinit();
    }

    // [8a] Raw RPC Ping Round-Trip — Before (v1 per-call pipe + JSON envelope).
    var ping_v1: [300]u64 = undefined;
    for (&ping_v1) |*slot| {
        const t0 = nowNs(io);
        const r = try v1_client.call(a, "ping", "", "null", 5000);
        r.deinit();
        slot.* = elapsedNs(io, t0);
    }

    // [9a] End-to-End Streaming Snapshot Sync — Before (v1 pipe + full 6-domain JSON + AppStore.applySnapshot).
    var store_v1 = try app.AppStore.init(a, "bench");
    defer store_v1.deinit();
    try store_v1.select("proj-0", "thread-0");
    {
        var init_v1: std.ArrayList(u8) = .empty;
        defer init_v1.deinit(a);
        try init_v1.appendSlice(a, "{\"CutoffSeq\":150,\"BrowserRevision\":3,\"Projects\":");
        try init_v1.appendSlice(a, dom.projects);
        try init_v1.appendSlice(a, ",\"Threads\":");
        try init_v1.appendSlice(a, dom.threads);
        try init_v1.appendSlice(a, ",\"Runs\":");
        try init_v1.appendSlice(a, dom.runs);
        try init_v1.appendSlice(a, ",\"Approvals\":[],\"Tasks\":");
        try init_v1.appendSlice(a, dom.tasks);
        try init_v1.appendSlice(a, ",\"Timeline\":");
        try init_v1.appendSlice(a, dom.initial_timeline);
        try init_v1.append(a, '}');
        try store_v1.applySnapshot(try app.protocol.parse(app.protocol.Snapshot, a, init_v1.items), "thread-0");
    }

    var snap_v1: [200]u64 = undefined;
    for (&snap_v1) |*slot| {
        const t0 = nowNs(io);
        const res = try v1_client.call(a, "snapshot", "", "{\"ThreadID\":\"thread-0\",\"TimelineEventsAfter\":150}", 5000);
        const parsed = try res.decode(app.protocol.Snapshot, a);
        res.deinit();
        store_v1.timeline_cutoff = 150;
        try store_v1.applySnapshot(parsed, "thread-0");
        slot.* = elapsedNs(io, t0);
    }

    // Now open the persistent IPC v2 connection and run [8b] and [9b].
    var v2 = app.v2_conn.PersistentConn.init(a, io, dir, null);
    defer v2.deinit();
    {
        const r2 = try v2.call(a, "ping", "", "null", 5000);
        r2.deinit();
    }

    var ping_v2: [300]u64 = undefined;
    for (&ping_v2) |*slot| {
        const t0 = nowNs(io);
        const r = try v2.call(a, "ping", "", "null", 5000);
        r.deinit();
        slot.* = elapsedNs(io, t0);
    }

    var store_v2 = try app.AppStore.init(a, "bench");
    defer store_v2.deinit();
    try store_v2.select("proj-0", "thread-0");
    try store_v2.applySnapshotV2(try app.worker.decodeRawSegments(a, dom.v2_cold_segs), "thread-0");

    var snap_v2: [200]u64 = undefined;
    for (&snap_v2) |*slot| {
        const t0 = nowNs(io);
        const res = try v2.call(a, "snapshot", "", "{\"ThreadID\":\"thread-0\",\"TimelineEventsAfter\":150,\"KnownRevs\":[2,2,2,2,2,3]}", 5000);
        const delta = try app.worker.decodeRawSegments(a, res.response.value.result.bytes);
        res.deinit();
        store_v2.timeline_cutoff = 150;
        try store_v2.applySnapshotV2(delta, "thread-0");
        slot.* = elapsedNs(io, t0);
    }

    const pv1 = computeStats(&ping_v1);
    const pv2 = computeStats(&ping_v2);
    std.debug.print(
        "[8] Local Named Pipe RPC Round-Trip (ping x 300)\n" ++
            "    Before (IPC v1 per-call pipe + JSON): p50={d:.1} us  p95={d:.1} us\n" ++
            "    After  (IPC v2 persistent binary KP): p50={d:.1} us  p95={d:.1} us  -> {d:.2}x faster\n",
        .{ pv1.p50_us, pv1.p95_us, pv2.p50_us, pv2.p95_us, ratio(pv1.p50_us, pv2.p50_us) },
    );

    const sv1 = computeStats(&snap_v1);
    const sv2 = computeStats(&snap_v2);
    const wire_ratio = @as(f64, @floatFromInt(dom.full_v1_delta_a.len)) / @as(f64, @floatFromInt(dom.v2_delta_segs_a.len));
    std.debug.print(
        "[9] Streaming Snapshot Sync E2E (20 projects, 100 threads, 12 runs, 40 tasks, 1-entry delta x 200)\n" ++
            "    Wire payload: {d:.1} KiB (v1 full JSON) -> {d} B (v2 RawSegments)  ({d:.1}x smaller)\n" ++
            "    Before (v1 pipe + full JSON parse + 6-domain diff): p50={d:.1} us  p95={d:.1} us\n" ++
            "    After  (v2 persistent + RawSegments + O(1) skip):   p50={d:.1} us  p95={d:.1} us  -> {d:.2}x faster\n",
        .{
            @as(f64, @floatFromInt(dom.full_v1_delta_a.len)) / 1024.0,
            dom.v2_delta_segs_a.len,
            wire_ratio,
            sv1.p50_us,
            sv1.p95_us,
            sv2.p50_us,
            sv2.p95_us,
            ratio(sv1.p50_us, sv2.p50_us),
        },
    );
    // Close persistent connection before tearing down the local server thread.
    v2.disconnect();
}

// ── [10] Heavy Streaming Text: StreamPacer + Full Workbench (offscreen renderer) + Giant Paragraph ──
fn buildHeavyStreamingMarkdown(a: std.mem.Allocator) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var buf: [256]u8 = undefined;
    for (0..32) |sec| {
        const hdr = try std.fmt.bufPrint(&buf, "## Section {d}: High-Throughput Streaming & GPU Pipeline Analysis\n\n", .{sec + 1});
        try out.appendSlice(a, hdr);
        try out.appendSlice(a, "When an AI model streams dense engineering explanations with **bold emphasis**, `inline_code_symbols`, [documentation links](https://example.com/docs), and bilingual text (例如大量中文段落与代码混合输出), both the CPU layout pipeline and the GPU fragment/blur pipeline experience sustained load.\n\n");
        try out.appendSlice(a, "- Check `StreamPacer` incremental scanning cost across long transcripts without full-buffer rescans.\n");
        try out.appendSlice(a, "- Ensure `MarkdownState` skips settled off-screen blocks and never pollutes `flow_cache` during `measureLiveTail`.\n\n");
        if (sec % 3 == 0) {
            try out.appendSlice(a, "```zig\n");
            for (0..10) |ln| {
                const code = try std.fmt.bufPrint(&buf, "pub fn processChunk_{d}_{d}(buf: []const u8, acc: *u64) usize {{ acc.* +%= buf.len * {d}; return buf.len; }}\n", .{ sec, ln, ln + 3 });
                try out.appendSlice(a, code);
            }
            try out.appendSlice(a, "```\n\n");
        }
        if (sec % 4 == 1) {
            try out.appendSlice(a, "| Metric | Baseline | Target | Notes |\n| --- | --- | --- | --- |\n| CPU Frame | 8.2 ms | < 2.0 ms | Zero O(N^2) rescans |\n| GPU Instances | 9500 | < 1500 | Adaptive reveal & scroll-blit |\n\n");
        }
    }
    return out.toOwnedSlice(a);
}

fn benchHeavyStreamingText(a: std.mem.Allocator, io: std.Io) !void {
    const full_md = try buildHeavyStreamingMarkdown(a);
    defer a.free(full_md);

    // [10a] StreamPacer 40KB burst stepping (120 frames @ 45 Hz)
    {
        var pacer: ui.stream_text.StreamPacer = .{};
        const cfg: ui.stream_text.Config = .{};
        var step_ns: [80]u64 = undefined;
        const total_frames: usize = 120;
        for (0..total_frames) |fi| {
            const frac_end = @min(full_md.len, ((fi + 1) * full_md.len) / total_frames);
            const now = 1.0 + @as(f64, @floatFromInt(fi)) * (1.0 / 45.0);
            const t0 = nowNs(io);
            pacer.stepWithConfig(now, full_md[0..frac_end], @intCast(fi + 1), true, fi == 0, false, cfg, .prose, true);
            const dt = elapsedNs(io, t0);
            if (fi >= 40) step_ns[fi - 40] = dt;
        }
        const st = computeStats(&step_ns);
        std.debug.print(
            "[10a] StreamPacer Heavy Markdown Burst ({d:.1} KiB, tail 80 frames @ 45Hz)\n" ++
                "      stepWithConfig: p50={d:.1} us  p95={d:.1} us  max={d:.1} us  (shown={d}/{d})\n",
            .{ @as(f64, @floatFromInt(full_md.len)) / 1024.0, st.p50_us, st.p95_us, st.max_us, pacer.shown, full_md.len },
        );
    }

    // [10b] Full Workbench Offscreen Heavy Streaming (Chat + Sidebar Spinner + L2 Composer Glass)
    const renderer: ?*gpu.Renderer = gpu.Renderer.open(null, 1280, 800, 1) catch |err| if (@import("builtin").os.tag == .macos) return err else null;
    defer if (renderer) |r| r.close();

    for ([_]struct { name: []const u8, effect: ui.stream_text.Effect }{
        .{ .name = "blur_in (default)", .effect = .blur_in },
        .{ .name = "pixel_trail", .effect = .pixel_trail },
    }) |case| {
        const c = try ui.widgets.UiContext.init(a, renderer);
        defer c.deinit();
        c.profiler.setEnabled(true);
        var work = try wb.WorkbenchState.init(a);
        defer work.deinit();
        work.stream_config.effect = case.effect;
        work.stream_config.pace_cps = 220;
        var store = try app.AppStore.init(a, "bench");
        defer store.deinit();
        store.connected = true;
        try store.select("proj-0", "thread-0");

        // Build base snapshot prefix JSON with 20 sidebar threads + active running run + user prompt.
        var json_prefix: std.ArrayList(u8) = .empty;
        defer json_prefix.deinit(a);
        var tmp: [256]u8 = undefined;
        try json_prefix.appendSlice(a, "{\"CutoffSeq\":10,\"Projects\":[{\"ID\":\"proj-0\",\"Name\":\"Kephal\",\"Path\":\"D:/code/Akivili\"}],\"Threads\":[");
        for (0..20) |ti| {
            if (ti > 0) try json_prefix.append(a, ',');
            const s = try std.fmt.bufPrint(&tmp, "{{\"ID\":\"thread-{d}\",\"ProjectID\":\"proj-0\",\"Title\":\"Session {d}\",\"Runtime\":\"codex\",\"UpdatedAt\":\"2026-12-19T12:00:00Z\"}}", .{ ti, ti });
            try json_prefix.appendSlice(a, s);
        }
        try json_prefix.appendSlice(a, "],\"Runs\":[{\"ID\":\"run-0\",\"ThreadID\":\"thread-0\",\"State\":\"running\",\"Runtime\":\"codex\"}],\"Timeline\":[{\"Seq\":1,\"ID\":\"u1\",\"Kind\":\"input\",\"RunID\":\"run-0\",\"Text\":\"Explain the full architecture in detail.\"},{\"Seq\":2,\"ID\":\"a1\",\"Kind\":\"assistant\",\"RunID\":\"run-0\",\"Status\":\"running\",\"Text\":");

        const total_frames: usize = 90;
        const measure_from: usize = 30;
        const sample_count = total_frames - measure_from;
        var cpu_ns: [sample_count]u64 = undefined;
        var sb_ns: [sample_count]u64 = undefined;
        var chat_ns: [sample_count]u64 = undefined;
        var diff_ns: [sample_count]u64 = undefined;
        var comp_ns: [sample_count]u64 = undefined;
        var sub_ns: [sample_count]u64 = undefined;
        var gpu_ns: [sample_count]u64 = undefined;
        var sum_items: u64 = 0;
        var max_items: u32 = 0;
        var sum_gpu_inst: u64 = 0;
        var max_gpu_inst: u32 = 0;
        var sum_draw_calls: u64 = 0;
        var sum_blur_passes: u64 = 0;
        var scroll_blit_frames: u32 = 0;
        var sum_flow_hits: u64 = 0;
        var sum_flow_misses: u64 = 0;

        for (0..total_frames) |fi| {
            // Stream progressively from 4 KiB to full_md.len (~32 KiB) so the chat is full and auto-following.
            const start_bytes = @min(full_md.len, 4096);
            const cur_len = @min(full_md.len, start_bytes + ((fi + 1) * (full_md.len - start_bytes)) / total_frames);
            const quoted = try std.json.Stringify.valueAlloc(a, full_md[0..cur_len], .{});
            defer a.free(quoted);

            var snap_json: std.ArrayList(u8) = .empty;
            defer snap_json.deinit(a);
            try snap_json.appendSlice(a, json_prefix.items);
            try snap_json.appendSlice(a, quoted);
            try snap_json.appendSlice(a, "}]}");

            try store.applySnapshot(try app.protocol.parse(app.protocol.Snapshot, a, snap_json.items), "thread-0");

            const now = 1.0 + @as(f64, @floatFromInt(fi)) * (1.0 / 45.0);
            const t0 = nowNs(io);
            try c.beginFrame(1280, 800, 1, now);
            _ = try wb.paintOnBackdrop(c, &work, &store, rect(0, 0, 1280, 800));
            const had_scroll_blit = c.scene.scroll_blit != null;
            const item_cnt: u32 = @intCast(c.scene.items.items.len);
            _ = try c.finishFrame(false);
            const dt_cpu = elapsedNs(io, t0);
            const dt_gpu: u64 = if (renderer) |r| r.gpuTime(true) else 0;

            if (fi >= measure_from) {
                const si = fi - measure_from;
                cpu_ns[si] = dt_cpu;
                sb_ns[si] = c.profiler.current_ns[@backingInt(core.profiler.Phase.sidebar)];
                chat_ns[si] = c.profiler.current_ns[@backingInt(core.profiler.Phase.chat)];
                diff_ns[si] = c.profiler.current_ns[@backingInt(core.profiler.Phase.scene_diff)];
                comp_ns[si] = c.profiler.current_ns[@backingInt(core.profiler.Phase.scene_compile)];
                sub_ns[si] = c.profiler.current_ns[@backingInt(core.profiler.Phase.gpu_submit)];
                gpu_ns[si] = dt_gpu;
                sum_items += item_cnt;
                if (item_cnt > max_items) max_items = item_cnt;
                if (had_scroll_blit) scroll_blit_frames += 1;
                sum_flow_hits += c.profiler.current_work.flow_hits;
                sum_flow_misses += c.profiler.current_work.flow_misses;
                if (renderer) |r| {
                    sum_gpu_inst += r.stats.instances;
                    if (r.stats.instances > max_gpu_inst) max_gpu_inst = r.stats.instances;
                    sum_draw_calls += r.stats.draw_calls;
                    sum_blur_passes += r.stats.blur_passes;
                }
            }
        }
        const cs = computeStats(&cpu_ns);
        const sbs = computeStats(&sb_ns);
        const chs = computeStats(&chat_ns);
        const dfs = computeStats(&diff_ns);
        const cms = computeStats(&comp_ns);
        const sbs2 = computeStats(&sub_ns);
        const gs = computeStats(&gpu_ns);
        const n_f: f64 = @floatFromInt(sample_count);
        std.debug.print(
            "[10b] Full Workbench Heavy Streaming ({s}, {d:.1} KiB, {d} tail frames, renderer={s})\n" ++
                "      CPU total:  p50={d:.4} ms  p95={d:.4} ms  max={d:.4} ms  (flow hits={d:.1}/miss={d:.1})\n" ++
                "      Phases p50: sidebar={d:.4}ms  chat={d:.4}ms  diff={d:.4}ms  compile={d:.4}ms  submit={d:.4}ms\n" ++
                "      Render time p50={d:.1} us  p95={d:.1} us  max={d:.1} us  | instances avg={d:.0} max={d} | draws={d:.1} | blur_passes={d:.2}/f\n" ++
                "      Scene:      items avg={d:.0} max={d} | scroll_blit={d}/{d} frames\n",
            .{
                case.name,
                @as(f64, @floatFromInt(full_md.len)) / 1024.0,
                sample_count,
                if (renderer) |r| std.mem.sliceTo(&r.stats.adapter_name, 0) else "none",
                cs.p50_us / 1000.0,
                cs.p95_us / 1000.0,
                cs.max_us / 1000.0,
                @as(f64, @floatFromInt(sum_flow_hits)) / n_f,
                @as(f64, @floatFromInt(sum_flow_misses)) / n_f,
                sbs.p50_us / 1000.0,
                chs.p50_us / 1000.0,
                dfs.p50_us / 1000.0,
                cms.p50_us / 1000.0,
                sbs2.p50_us / 1000.0,
                gs.p50_us,
                gs.p95_us,
                gs.max_us,
                @as(f64, @floatFromInt(sum_gpu_inst)) / n_f,
                max_gpu_inst,
                @as(f64, @floatFromInt(sum_draw_calls)) / n_f,
                @as(f64, @floatFromInt(sum_blur_passes)) / n_f,
                @as(f64, @floatFromInt(sum_items)) / n_f,
                max_items,
                scroll_blit_frames,
                sample_count,
            },
        );
    }

    // [10c] Single Giant Continuous 6 KiB Streaming Paragraph (measure + paint per frame)
    {
        const c = try ui.widgets.UiContext.init(a, null);
        defer c.deinit();
        var work = try wb.WorkbenchState.init(a);
        defer work.deinit();
        var store = try wb.Store.init(a, "bench");
        defer store.deinit();
        var md_state: wb.markdown_view.MarkdownState = .{};
        defer md_state.deinit(a);
        var reveal: ui.stream_text.StreamReveal = .{};

        var para: std.ArrayList(u8) = .empty;
        defer para.deinit(a);
        const sentence = "Streaming a very long continuous paragraph without blank lines exercises bidi analysis, grapheme segmentation, HarfBuzz shaping, and greedy line wrapping on every frame. ";
        while (para.items.len < 6000) try para.appendSlice(a, sentence);

        var doc = rich.markdown.Document.init(a);
        defer doc.deinit();
        const frames: usize = 80;
        var tail_ns: [40]u64 = undefined;
        const pkey: u64 = 0x9a4a6000;
        md_state.streaming_key = pkey;
        var fed: usize = 0;
        for (0..frames) |fi| {
            const target = ((fi + 1) * para.items.len) / frames;
            try doc.feed(para.items[fed..target]);
            const now = 1.0 + @as(f64, @floatFromInt(fi)) * 0.022;
            reveal.prune(now);
            reveal.append(fed, target, now);
            fed = target;

            try c.beginFrame(900, 720, 1, now);
            var frame = wb.Frame{ .c = c, .s = &work, .store = &store, .snap = .{} };
            const t0 = nowNs(io);
            // Emulate both measureLiveTail (draw=false) and row() (draw=true) in one frame.
            const h = try wb.markdown_view.paintProse(&frame, pkey, &doc, rect(12, 0, 680, 0), false, &md_state, 15, c.palette.text, .{ .streaming = true });
            const scroll_y: f32 = -@max(0.0, h - 520.0);
            _ = try wb.markdown_view.paintProse(&frame, pkey, &doc, rect(12, scroll_y, 680, 0), true, &md_state, 15, c.palette.text, .{
                .reveal = &reveal,
                .streaming = true,
            });
            const dt = elapsedNs(io, t0);
            _ = try c.finishFrame(false);
            if (fi >= 40) tail_ns[fi - 40] = dt;
        }
        const ps = computeStats(&tail_ns);
        std.debug.print(
            "[10c] Single Giant 6 KiB Continuous Streaming Paragraph (measure + paint, tail 40 frames)\n" ++
                "      per-frame: p50={d:.1} us  p95={d:.1} us  max={d:.1} us\n",
            .{ ps.p50_us, ps.p95_us, ps.max_us },
        );
    }
}

// Exercise the same settings pane and frame arena as the desktop. Evict only
// the parsed notes on alternate frames, keeping the renderer and fonts warm.
fn benchReleaseNotes(a: std.mem.Allocator, io: std.Io) !void {
    const settings = @import("settings");
    const ctx = try ui.widgets.UiContext.init(a, null);
    defer ctx.deinit();
    var state = settings.SettingsState.init(a);
    defer state.deinit();
    var outer: settings.Scroll = .{};
    var frame_id: usize = 0;
    for (@import("bench_notes.zig").cases) |case| {
        var first: [150]u64 = undefined;
        var repeat: [150]u64 = undefined;
        var items: usize = 0;
        for (0..first.len + 5) |index| {
            for (0..2) |pass| {
                if (pass == 0) {
                    if (state.release_document) |*doc| doc.deinit();
                    state.release_document = null;
                }
                frame_id += 1;
                try ctx.beginFrame(900, 720, 1, @as(f64, @floatFromInt(frame_id)) / 60);
                var frame = settings.Frame{ .c = ctx, .s = &state };
                {
                    var pane = try settings.controls.Pane.begin(&frame, ctx.viewport, 680, settings.id("bench.notes"), &outer);
                    defer pane.restore();
                    const start = nowNs(io);
                    try settings.release_notes.paint(&pane, case.source);
                    const elapsed = elapsedNs(io, start);
                    if (index >= 5) {
                        if (pass == 0) first[index - 5] = elapsed else repeat[index - 5] = elapsed;
                    }
                    items = ctx.scene.items.items.len;
                    try pane.finish();
                }
                _ = try ctx.finishFrame(false);
            }
        }
        if (items == 0 or state.release_document == null or state.updater_notes_scroll.height <= 0) return error.MissingReleaseNotes;
        const fresh = computeStats(&first);
        const cached = computeStats(&repeat);
        std.debug.print("[11] Release notes {s} | first paint p50={d:.2} us p95={d:.2} us | cached p50={d:.2} us p95={d:.2} us | items={d} height={d:.1}\n", .{
            case.name, fresh.p50_us, fresh.p95_us, cached.p50_us, cached.p95_us, items, state.updater_notes_scroll.height,
        });
    }
}

pub fn main(init: std.process.Init) !void {
    const a = std.heap.c_allocator;
    const io = init.io;
    std.debug.print("=== Kephal Before-vs-After Architecture Benchmark Suite (ReleaseFast) ===\n", .{});
    try benchEditorGapBuffer(a, io);
    try benchVirtualList(a, io);
    try benchStreamingCodeBlock(a, io);
    try benchLongMarkdownScroll(a, io);
    try benchLargeDiff(a, io);
    try benchStationaryIsland(a, io);
    try benchTextEngine(a, io);
    try benchIpcV1VsV2(a, io);
    try benchHeavyStreamingText(a, io);
    try benchReleaseNotes(a, io);
    std.debug.print("=== Done ===\n", .{});
}
