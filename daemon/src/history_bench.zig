//! Run from daemon/ with the compiler pinned in ../.zigversion using "zig build bench-history -Doptimize=ReleaseFast".
//! Opt-in only. Writes a synthetic 300 MiB JSONL file and its archive once
//! in a test directory. All runs that follow have a warm filesystem cache.
//! Pass -Dhistory-jsonl=<path> to only read an existing Entry JSONL file.
//! Pass -Dhistory-snapshot-dir=<new directory> to replay the synthetic
//! frames in the GUI's headless bench-snapshot step.
const std = @import("std");
const shared = @import("shared");
const archive = @import("store/archive.zig");
const Store = @import("store/db.zig").Store;
const t = std.testing;
const sqlite = @import("c_libs.zig").sqlite;
extern "c" fn sqlite3_total_changes64(db: *sqlite.Db) i64;
const a = std.heap.c_allocator;
const row_count = 38400;
const size = 300 << 20;
const widths = [_]usize{ 512, 1536, 6144, 24576 };

fn micros() i64 {
    return std.Io.Clock.awake.now(t.io).toMicroseconds();
}

fn makeFiles(dir: std.Io.Dir) !void {
    const file = try dir.createFile(t.io, "conversation.jsonl", .{});
    defer file.close(t.io);
    var out = try archive.Writer.init(a, .{});
    defer out.deinit();
    var staging: std.ArrayList(u8) = .empty;
    defer staging.deinit(a);
    var buf: [24576]u8 = undefined;
    const runtimes = [_][]const u8{ "codex", "claude", "agy", "opencode", "pi", "dimagent" };
    const pattern = "  branch history. test run cli/gpu and tool calls  1/27  ok. status=200 \\n" ++
        "virtual source file under \\\"D:\\\\repo\\\\src\\\".  review output  0123456789. \\t  ";
    var seed: u64 = 0x852893224876;
    for (0..row_count) |i| {
        const runtime = runtimes[(i / 12) % runtimes.len];
        const kind: []const u8 = switch (i % 12) {
            0 => "input",
            1 => "assistant",
            else => "tool",
        };
        const line = buf[0..widths[i % widths.len]];
        const prefix = try std.fmt.bufPrint(
            line,
            "{{\"ID\":\"entry-{d}\",\"ThreadID\":\"t\",\"RunID\":\"r\",\"Runtime\":\"{s}\",\"Seq\":{d}," ++
                "\"Kind\":\"{s}\",\"Title\":\"{s}\",\"Status\":\"completed\",\"Text\":\"{s}{d}\\n",
            .{ i + 1, runtime, i + 1, kind, if (i % 12 >= 2) "Shell · zig build test" else "Reply", if (i % 13 == 0) "文件读取测试 🚀 " else "task ", i * 7919 },
        );
        var pos = prefix.len;
        while (pos + pattern.len <= line.len - 3) : (pos += pattern.len) {
            @memcpy(line[pos..][0..pattern.len], pattern);
            // Vary the sample, including some UTF-8-heavy lines and
            // test identifiers that the compressor cannot deduplicate.
            seed = seed *% 6364136223846793005 +% 1;
            if (i % 7 == 0) @memcpy(line[pos..][0.."检查工具输出".len], "检查工具输出");
            const digits = "0123456789abcdef";
            const n: usize = if ((seed & 1) == 0) 6 else 3;
            for (0..n) |j| line[pos + 22 + j] = digits[(seed >> @intCast(48 - j * 4)) & 15];
        }
        @memset(line[pos .. line.len - 3], @as(u8, @intCast('a' + (i % 26))));
        @memcpy(line[line.len - 3 ..], "\"}\n");
        try out.append(line[0 .. line.len - 1], @intCast(i + 1));
        try staging.appendSlice(a, line);
        if (staging.items.len >= 1 << 20) {
            try file.writeStreamingAll(t.io, staging.items);
            staging.clearRetainingCapacity();
        }
    }
    if (staging.items.len > 0) try file.writeStreamingAll(t.io, staging.items);
    try t.expectEqual(size, try file.length(t.io));
    const packed_bytes = try out.finish(false);
    defer a.free(packed_bytes);
    try dir.createDirPath(t.io, "archives");
    try dir.writeFile(t.io, .{ .sub_path = "archives/t.karc", .data = packed_bytes });
    std.debug.print("\nJSONL {d} bytes, archive {d} bytes, {d} rows, CPU count {d}\n", .{
        size, packed_bytes.len, row_count, try std.Thread.getCpuCount(),
    });
}

const Totals = struct {
    rows: usize = 0,
    bytes: usize = 0,
    hash: u64 = 0,
};

fn Visitor(comptime fast: bool) type {
    return struct {
        total: Totals = .{},
        pub fn onLine(self: *@This(), arena: std.mem.Allocator, line: []const u8, offset: u64) !void {
            const opts = std.json.ParseOptions{ .ignore_unknown_fields = true, .duplicate_field_behavior = .use_last };
            const row = if (fast)
                try shared.timeline_json.parseLeaky(shared.protocol.Entry, arena, line, opts)
            else
                try std.json.parseFromSliceLeaky(shared.protocol.Entry, arena, line, opts);
            if (row.Kind.len == 0 or row.Seq < 0) return error.ExpectedTimelineEntry;
            self.total.rows += 1;
            self.total.bytes += row.Text.len;
            self.total.hash +%= std.hash.Wyhash.hash(offset + @as(u64, @intCast(row.Seq)), row.Text);
        }
    };
}

fn decode(allocator: std.mem.Allocator, file: std.Io.File, comptime fast: bool, lanes: usize) !Totals {
    var workers: [8]Visitor(fast) = @splat(.{});
    try shared.json_lines.visit(allocator, t.io, file, .{}, workers[0..lanes]);
    var total: Totals = .{};
    for (workers[0..lanes]) |w| {
        total.rows += w.total.rows;
        total.bytes += w.total.bytes;
        total.hash +%= w.total.hash;
    }
    return total;
}

/// Measure live bytes requested through the Zig allocator in separate runs.
/// This deliberately excludes SQLite/Zstd internals, stacks and the OS cache.
const Meter = struct {
    const Alignment = std.mem.Alignment;
    live: std.atomic.Value(usize) = .init(0),
    peak: std.atomic.Value(usize) = .init(0),

    fn allocator(self: *Meter) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn record(ctx: *anyopaque, old: usize, new: usize) void {
        const self: *Meter = @ptrCast(@alignCast(ctx));
        if (old >= new) {
            _ = self.live.fetchSub(old - new, .monotonic);
        } else {
            const increment = new - old;
            const now = self.live.fetchAdd(increment, .monotonic) + increment;
            _ = self.peak.fetchMax(now, .monotonic);
        }
    }

    fn alloc(ctx: *anyopaque, n: usize, alignment: Alignment, ret: usize) ?[*]u8 {
        const result = a.rawAlloc(n, alignment, ret) orelse return null;
        record(ctx, 0, n);
        return result;
    }

    fn resize(ctx: *anyopaque, bytes: []u8, alignment: Alignment, n: usize, ret: usize) bool {
        if (!a.rawResize(bytes, alignment, n, ret)) return false;
        record(ctx, bytes.len, n);
        return true;
    }

    fn remap(ctx: *anyopaque, bytes: []u8, alignment: Alignment, n: usize, ret: usize) ?[*]u8 {
        const result = a.rawRemap(bytes, alignment, n, ret) orelse return null;
        record(ctx, bytes.len, n);
        return result;
    }

    fn free(ctx: *anyopaque, bytes: []u8, alignment: Alignment, ret: usize) void {
        record(ctx, bytes.len, 0);
        a.rawFree(bytes, alignment, ret);
    }
};

fn measureMemory(file: std.Io.File, path: ?[]const u8, reference: Totals) !void {
    for ([_]usize{ 1, 8 }) |lanes| {
        var meter: Meter = .{};
        const result = try decode(meter.allocator(), file, true, lanes);
        try t.expectEqualDeep(reference, result);
        try t.expectEqual(0, meter.live.load(.monotonic));
        std.debug.print("stream x{d} Zig peak {d} bytes\n", .{ lanes, meter.peak.load(.monotonic) });
    }
    const db_dir = path orelse return;
    {
        var meter: Meter = .{};
        {
            var reader = try Store.openReader(meter.allocator(), db_dir);
            defer reader.close();
            const image = try reader.exportHistory("t", row_count - 239, true);
            defer reader.allocator.free(image);
        }
        try t.expectEqual(0, meter.live.load(.monotonic));
        std.debug.print("daemon whole summaries Zig peak {d} bytes\n", .{meter.peak.load(.monotonic)});
    }
    for ([_]bool{ true, false }) |summaries| {
        var meter: Meter = .{};
        var first: usize = 0;
        var warm: usize = 0;
        {
            var reader = try Store.openReader(meter.allocator(), db_dir);
            defer reader.close();
            for ([_]*usize{ &first, &warm }) |peak| {
                meter.peak.store(meter.live.load(.monotonic), .monotonic);
                const reply = try reader.snapshotSegments("t", 0, 0, @splat(0), summaries);
                defer reader.allocator.free(reply);
                peak.* = meter.peak.load(.monotonic);
            }
            // Measure the tail immediately, before other page reads can
            // replace its frames. Both returned buffers have been released.
            try t.expect(reader.archive_cache.used <= 2 << 20);
            std.debug.print("daemon {s} after release {d} bytes, archive cache {d} bytes in {d} frames\n", .{
                if (summaries) "summaries" else "full",
                meter.live.load(.monotonic),
                reader.archive_cache.used,
                reader.archive_cache.blocks.items.len,
            });
        }
        try t.expectEqual(0, meter.live.load(.monotonic));
        std.debug.print("daemon {s} Zig peak first {d} warm {d} bytes\n", .{
            if (summaries) "summaries" else "full", first, warm,
        });
    }
}

fn report(label: []const u8, timings: []i64, bytes: u64) void {
    const first = timings[0];
    std.mem.sort(i64, timings, {}, std.sort.asc(i64));
    std.debug.print("{s}  n={d}  first={d} us  median={d} us  p95={d} us  bytes={d}\n", .{
        label, timings.len, first, timings[timings.len / 2], timings[(timings.len * 95 - 1) / 100], bytes,
    });
}

fn checkEntries(bytes: []const u8) !usize {
    const rows = try shared.timeline_json.parse([]const shared.protocol.Entry, a, bytes, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = true,
    });
    defer rows.deinit();
    try t.expect(rows.value.len != 0);
    std.mem.doNotOptimizeAway(rows.value[0]);
    return rows.arena.queryCapacity();
}

// Verify the actual wire contents, including every Seq across all frames.
// This measures decoding with row scratch. UI ownership, IPC and layout are separate.
fn checkPrefix(image: []const u8) !usize {
    const index = try shared.karc.parseIndex(a, image);
    defer index.deinit();
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    var count: usize = 0;
    var size_raw: usize = 0;
    for (index.value) |fe| {
        const bytes = try shared.karc.readFrame(a, image, fe, shared.karc.max_history_frame);
        defer a.free(bytes);
        size_raw += bytes.len;
        var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
        while (lines.next()) |line| {
            _ = scratch.reset(.retain_capacity);
            const entry = try shared.timeline_json.parseLeaky(shared.protocol.Entry, scratch.allocator(), line, .{
                .allocate = .alloc_if_needed,
                .ignore_unknown_fields = true,
            });
            try t.expectEqual(@as(i64, @intCast(count + 1)), entry.Seq);
            const deferred = widths[count % widths.len] >= 4096;
            try t.expectEqual(deferred, entry.DetailDeferred orelse false);
            try t.expectEqual(deferred, entry.Text.len == 0);
            count += 1;
        }
    }
    try t.expectEqual(row_count - 240, count);
    return size_raw;
}

const SnapshotSample = struct {
    segments_us: i64 = 0,
    decode_us: i64 = 0,
    archive: archive.ReadStats = .{},

    fn print(self: SnapshotSample, label: []const u8) void {
        const m = self.archive;
        std.debug.print("{s} segments={d} us JSON={d} us frames={d} summary_hits={d} compressed_read={d} B decompressed={d} B read={d} ns unpack_crc={d} ns rows={d} ns\n", .{
            label,           self.segments_us, self.decode_us, m.frames,  m.projected_hits, m.read_bytes,
            m.decoded_bytes, m.read_ns,        m.decode_ns,    m.rows_ns,
        });
    }
};

fn snapshot(db: *Store, summaries: bool, decoded: *usize, sample: *SnapshotSample) !usize {
    const start = micros();
    db.archive_cache.stats = &sample.archive;
    defer db.archive_cache.stats = null;
    const reply = try db.snapshotSegments("t", 0, 0, @splat(0), summaries);
    defer a.free(reply);
    sample.segments_us = micros() - start;
    const view = try shared.frame.RawSegmentsView.parse(reply);
    var it = view.iterator();
    while (try it.next()) |seg| if (seg.domain == .timeline) {
        try t.expect(seg.flags.has_older);
        const decode_start = micros();
        decoded.* = try checkEntries(seg.bytes);
        sample.decode_us = micros() - decode_start;
        return seg.bytes.len;
    };
    return error.NoTimeline;
}

fn benchmarkJsonLines(file: std.Io.File) !Totals {
    const length = try file.length(t.io);
    if (length == 0) return error.EmptyJsonLines;
    var reference: ?Totals = null;
    inline for (.{ false, true }) |fast| {
        inline for (.{ 1, 8 }) |workers| {
            var timings: [5]i64 = undefined;
            for (&timings) |*us| {
                const start = micros();
                const total = try decode(a, file, fast, workers);
                us.* = micros() - start;
                if (reference) |previous| try t.expectEqualDeep(previous, total) else reference = total;
            }
            const name = if (fast) "timeline_json" else "std.json";
            report(std.fmt.comptimePrint("{s} x{d}", .{ name, workers }), &timings, length);
        }
    }
    const total = reference.?;
    if (total.rows == 0) return error.EmptyJsonLines;
    std.debug.print("matched {d} rows, decoded Text {d} bytes\n", .{ total.rows, total.bytes });
    return total;
}

// Called only for the synthetic DB, after the read-only and WAL assertions.
// Generate real snapshot bytes for the GUI replay. Only the first snapshot
// asks for all domains. The incremental one has a single new timeline row.
fn exportSnapshots(db: *Store, path: []const u8) !void {
    try std.Io.Dir.cwd().createDir(t.io, path, .default_dir);
    var dir = try std.Io.Dir.cwd().openDir(t.io, path, .{});
    defer dir.close(t.io);
    const cursor = try db.emitEvent("EntryUpdated", "codex", "t", "r", 0, row_count);
    const first = try db.snapshotSegments("t", 0, 0, @splat(0), true);
    defer a.free(first);
    try dir.writeFile(t.io, .{ .sub_path = "summaries.bin", .data = first });
    const full = try db.snapshotSegments("t", 0, 0, @splat(0), false);
    defer a.free(full);
    try dir.writeFile(t.io, .{ .sub_path = "full.bin", .data = full });
    var revs: [6]u64 = @splat(0);
    const view = try shared.frame.RawSegmentsView.parse(first);
    var it = view.iterator();
    while (try it.next()) |segment| {
        const i = @backingInt(segment.domain);
        if (i < revs.len) revs[i] = segment.rev;
    }
    revs[5] = view.browser_rev;
    const update = try std.json.Stringify.valueAlloc(a, .{
        .ID = "stream-new",
        .ThreadID = "t",
        .RunID = "r",
        .Seq = row_count + 1,
        .Kind = "assistant",
        .Text = "incremental\nreply",
    }, .{});
    defer a.free(update);
    const latest = try db.upsertTimelineEntryWithEvent("stream-new", "t", "r", row_count + 1, update, "EntryUpdated", "codex", 0);
    var times: [41]i64 = undefined;
    var n: usize = 0;
    for (&times, 0..) |*us, i| {
        const start = micros();
        const delta = try db.snapshotSegments("t", 0, cursor, revs, true);
        defer a.free(delta);
        us.* = micros() - start;
        const frame = try shared.frame.RawSegmentsView.parse(delta);
        var parts = frame.iterator();
        var timeline = false;
        while (try parts.next()) |part| if (part.domain == .timeline) {
            try t.expect(part.flags.delta);
            const items = try shared.timeline_json.parse([]const shared.protocol.Entry, a, part.bytes, .{});
            defer items.deinit();
            try t.expectEqual(1, items.value.len);
            try t.expectEqualStrings("stream-new", items.value[0].ID);
            timeline = true;
        };
        try t.expect(timeline);
        if (i == 0) try dir.writeFile(t.io, .{ .sub_path = "increment.bin", .data = delta });
        n = delta.len;
    }
    report("incremental snapshotSegments", &times, n);
    for (&times, 0..) |*us, i| {
        const start = micros();
        const bytes = try db.snapshotSegments("t", 0, latest, revs, true);
        defer a.free(bytes);
        us.* = micros() - start;
        const frame = try shared.frame.RawSegmentsView.parse(bytes);
        var parts = frame.iterator();
        const only = (try parts.next()) orelse return error.NoTimeline;
        try t.expect(only.domain == .timeline and only.flags.delta and try parts.next() == null);
        try t.expectEqualStrings("[]", only.bytes);
        if (i == 0) try dir.writeFile(t.io, .{ .sub_path = "unchanged.bin", .data = bytes });
        n = bytes.len;
    }
    report("unchanged snapshotSegments", &times, n);
}

test "benchmark selected history and streaming JSONL" {
    shared.timeline_json.enableAcceleration(t.io);
    // Supplying a file skips every fixture, database and archive operation.
    // Do not print paths, conversation data or content hashes for user files.
    if (t.environ.getAlloc(a, "KEPHAL_BENCH_JSONL")) |input| {
        defer a.free(input);
        if (input.len != 0) {
            const provided = try std.Io.Dir.cwd().openFile(t.io, input, .{});
            defer provided.close(t.io);
            const total = try benchmarkJsonLines(provided);
            return measureMemory(provided, null, total);
        }
    } else |err| switch (err) {
        error.EnvironmentVariableMissing => {},
        else => return err,
    }
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    defer a.free(path);
    var db = try Store.open(a, path);
    defer db.close();
    try db.upsertProject("p", "/repo", "{\"ID\":\"p\"}");
    const thread = "{\"ID\":\"t\",\"ProjectID\":\"p\"}";
    const run = "{\"ID\":\"r\",\"ThreadID\":\"t\",\"Runtime\":\"codex\",\"State\":\"completed\"}";
    try db.upsertThread("t", "p", "/repo", 1, "hot", "", thread, thread);
    try db.upsertRun("r", "t", "completed", 1, run, run);
    try makeFiles(tmp.dir);
    const file = try tmp.dir.openFile(t.io, "conversation.jsonl", .{});
    defer file.close(t.io);
    const reference = try benchmarkJsonLines(file);
    try t.expectEqual(row_count, reference.rows);
    std.debug.print("fixture fingerprint {x}\n", .{reference.hash});
    const wal_before = (try tmp.dir.statFile(t.io, "kephal.sqlite-wal", .{})).size;
    const changes_before = sqlite3_total_changes64(db.db);
    var reply_len: usize = 0;
    var decoded: usize = 0;
    var samples: [41]i64 = undefined;
    inline for (.{ true, false }) |summaries| {
        var breakdown: [samples.len]SnapshotSample = @splat(.{});
        var segment_times: [samples.len]i64 = undefined;
        var decode_times: [samples.len]i64 = undefined;
        for (&samples, &breakdown, &segment_times, &decode_times) |*us, *sample, *build, *read| {
            const start = micros();
            reply_len = try snapshot(&db, summaries, &decoded, sample);
            us.* = micros() - start;
            build.* = sample.segments_us;
            read.* = sample.decode_us;
        }
        report(if (summaries) "tail summaries" else "tail full", &samples, reply_len);
        report("  snapshotSegments", &segment_times, reply_len);
        report("  timeline JSON decode + release", &decode_times, reply_len);
        breakdown[0].print("  first");
        breakdown[breakdown.len - 1].print("  last");
        if (summaries) {
            const warm = breakdown[breakdown.len - 1].archive;
            try t.expect(warm.frames != 0 and warm.frames == warm.projected_hits);
            try t.expectEqual(0, warm.decoded_bytes);
        } else {
            try t.expectEqual(0, breakdown[breakdown.len - 1].archive.projected_hits);
        }
        std.debug.print("decoded entries arena capacity {d} bytes\n", .{decoded});
    }
    for (&samples, 0..) |*us, i| {
        const start = micros();
        const seq: i64 = @intCast(1000 + 800 * i);
        const page = try db.compactHistory("t", row_count - 240, seq, 128, true);
        defer a.free(page.entries_json);
        _ = try checkEntries(page.entries_json);
        try t.expect(page.first_seq <= seq and page.before > seq);
        reply_len = page.entries_json.len;
        us.* = micros() - start;
    }
    report("compact range", &samples, reply_len);
    for (&samples, 0..) |*us, i| {
        const start = micros();
        const seq: i64 = @intCast(1000 + 800 * i);
        const page = try db.forwardHistory("t", seq - 1, seq + 1, 1, false);
        defer a.free(page.entries_json);
        _ = try checkEntries(page.entries_json);
        try t.expect(page.first_seq == seq and !page.has_newer);
        reply_len = page.entries_json.len;
        us.* = micros() - start;
    }
    report("random tool detail", &samples, reply_len);
    var exports: [5]i64 = undefined;
    var decodes: [5]i64 = undefined;
    var total: [5]i64 = undefined;
    var raw_size: usize = 0;
    for (&exports, &decodes, &total) |*us, *read, *both| {
        const start = micros();
        const image = try db.exportHistory("t", row_count - 239, true);
        defer a.free(image);
        const sent = micros();
        reply_len = image.len;
        raw_size = try checkPrefix(image);
        const end = micros();
        us.* = sent - start;
        read.* = end - sent;
        both.* = end - start;
    }
    report("prefix summaries export", &exports, reply_len);
    report("prefix summaries decode", &decodes, raw_size);
    report("prefix summaries export+decode", &total, reply_len);
    for (&exports) |*us| {
        const start = micros();
        const image = try db.exportHistory("t", row_count - 239, false);
        defer a.free(image);
        reply_len = image.len;
        us.* = micros() - start;
        const frames = try shared.karc.parseIndex(a, image);
        defer frames.deinit();
        try t.expectEqual(row_count - 240, frames.value[frames.value.len - 1].max_seq);
    }
    report("whole export", &exports, reply_len);
    try measureMemory(file, path, reference);
    const wal_after = (try tmp.dir.statFile(t.io, "kephal.sqlite-wal", .{})).size;
    const changes = sqlite3_total_changes64(db.db) - changes_before;
    try t.expectEqual(0, changes);
    try t.expectEqual(wal_before, wal_after);
    std.debug.print("SQLite row changes {d}\n", .{changes});
    std.debug.print("WAL size {d} -> {d}, archive index + payload + projections retained {d} bytes\n", .{ wal_before, wal_after, db.archive_cache.used });

    // An old conversation without a ready navigation index performs the
    // existing backfill. Account for its writes separately from page reads.
    var reader = try Store.openReader(a, path);
    defer reader.close();
    var writer_lock: std.Io.Mutex = .init;
    const began = micros();
    const markers = try reader.readNavMarkers(&db, &writer_lock, "t");
    defer a.free(markers);
    const elapsed = micros() - began;
    const rebuilt = sqlite3_total_changes64(db.db);
    const wal_indexed = (try tmp.dir.statFile(t.io, "kephal.sqlite-wal", .{})).size;
    std.debug.print("one-time navigation index {d} us, SQLite row changes {d}, WAL size {d} -> {d}\n", .{
        elapsed, rebuilt - changes_before, wal_after, wal_indexed,
    });
    try t.expectEqual(row_count / 12, std.mem.count(u8, markers, "\"Kind\":\"input\""));
    for (&samples) |*us| {
        const start = micros();
        const again = try reader.readNavMarkers(&db, &writer_lock, "t");
        defer a.free(again);
        us.* = micros() - start;
        try t.expectEqualStrings(markers, again);
    }
    report("indexed navigation", &samples, markers.len);
    try t.expectEqual(rebuilt, sqlite3_total_changes64(db.db));
    try t.expectEqual(wal_indexed, (try tmp.dir.statFile(t.io, "kephal.sqlite-wal", .{})).size);
    if (t.environ.getAlloc(a, "KEPHAL_BENCH_SNAPSHOT_DIR")) |output| {
        defer a.free(output);
        if (output.len != 0) try exportSnapshots(&db, output);
    } else |err| if (err != error.EnvironmentVariableMissing) return err;
}
