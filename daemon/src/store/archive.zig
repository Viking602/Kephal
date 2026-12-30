//! Seekable `.karc` Zstd session archive format (bit-for-bit compatible with Go `store/archive.go`).
//! Header (32B): "KARC" | version(u16=1) | flags(u16) | frame_count(u32) | reserved(u32) | index_offset(u64) | index_len(u32) | index_crc32(u32)
//! Frames: raw or Zstd-compressed JSON-lines blocks (~256 KiB target per frame) + trailing JSON frame index.
const std = @import("std");
const format = @import("shared").karc;
const c_libs = @import("../c_libs.zig");
const Allocator = std.mem.Allocator;
const archiveCrc = format.archiveCrc;
pub const magic = format.magic;
pub const version = format.version;
pub const header_size = format.header_size;
pub const codec_raw = format.codec_raw;
pub const codec_zstd = format.codec_zstd;
pub const target_frame_raw = format.target_frame_raw;
pub const FrameIndexEntry = format.FrameIndexEntry;
pub const max_frame_raw = 16 << 20;

test "history writer rolls over at the row limit, validates ranges and enforces its budget" {
    const t = std.testing;
    const a = t.allocator;
    var writer = try Writer.init(a, .{ .level = 1, .row_limit = 2 });
    defer writer.deinit();
    const nested =
        \\{"Kind":"tool","data":[{"Seq":987}],"Seq":14,"Text":"message"}
    ;
    try t.expectEqual(14, try format.entrySeq(a, nested));
    try t.expectError(error.InvalidHistoryEntry, format.entrySeq(a, "{\"data\":{\"Seq\":1}}"));
    try writer.append(nested, 14);
    try writer.append("{\"Seq\":16}", 16);
    try writer.append("{\"Seq\":32}", 32);
    const bytes = try writer.finish(false);
    defer a.free(bytes);
    const idx = try format.parseIndex(a, bytes);
    defer idx.deinit();
    try t.expectEqual(2, idx.value.len);
    try t.expectEqual(2, idx.value[0].count);
    try t.expectEqual(32, idx.value[1].min_seq);
    try t.expectError(error.CorruptKarc, format.readFrame(a, bytes, idx.value[1], 1));
    bytes[bytes.len - 1] ^= 1;
    try t.expectError(error.CorruptKarc, format.parseIndex(a, bytes));

    var too_big = try Writer.init(a, .{ .limit = header_size + 2 });
    defer too_big.deinit();
    try too_big.append(nested, 14);
    try t.expectError(error.HistoryTooLarge, too_big.finish(false));
}

test "only bulk history groups large tool rows into larger seekable frames" {
    const t = std.testing;
    const a = t.allocator;
    const row = try a.alloc(u8, target_frame_raw / 2 + 1);
    defer a.free(row);
    @memset(row, 'a');
    inline for (.{ false, true }) |group| {
        var writer = try Writer.init(a, .{ .group_large_rows = group });
        defer writer.deinit();
        for (1..9) |i| try writer.append(row, @intCast(i));
        const bytes = try writer.finish(false);
        defer a.free(bytes);
        const idx = try format.parseIndex(a, bytes);
        defer idx.deinit();
        try t.expectEqual(if (group) 2 else 8, idx.value.len);
        try t.expectEqual(if (group) 7 else 1, idx.value[0].count);
        for (idx.value) |frame| {
            const decoded = try format.readFrame(a, bytes, frame, 1 << 20);
            defer a.free(decoded);
            try t.expectEqual((row.len + 1) * frame.count, decoded.len);
            try t.expectEqualStrings(row, decoded[0..row.len]);
        }
    }
}

test "KARC frame and index checksums match portable CRC-32" {
    try std.testing.expectEqual(@as(u32, 0xcbf43926), archiveCrc("123456789"));
    var data: [target_frame_raw + 1]u8 = undefined;
    for (&data, 0..) |*byte, i| byte.* = @truncate(i);
    for ([_]usize{ 0, 1, 15, 64, 1023, 8192, target_frame_raw }) |size| {
        const bytes = data[1..][0..size];
        try std.testing.expectEqual(std.hash.Crc32.hash(bytes), archiveCrc(bytes));
    }
}

/// Compress a slice of raw JSON Entry lines into a seekable `.karc` byte image.
pub fn encodeArchiveAlloc(a: Allocator, raw_entries: []const []const u8, seqs: []const i64, compacted: bool) ![]u8 {
    if (raw_entries.len != seqs.len) return error.InvalidArgument;

    var writer = try Writer.init(a, .{});
    defer writer.deinit();
    for (raw_entries, seqs) |line, seq| try writer.append(line, seq);
    return writer.finish(compacted);
}

/// Streaming writer shared by disk compaction and full-history transfers.
/// The only uncompressed data retained between rows is the current block.
pub const Writer = struct {
    a: Allocator,
    level: c_int,
    limit: usize,
    row_limit: usize,
    group_large_rows: bool,
    out: std.ArrayList(u8) = .empty,
    index: std.ArrayList(FrameIndexEntry) = .empty,
    block: std.ArrayList(u8) = .empty,
    first: i64 = 0,
    last: i64 = 0,
    rows: u32 = 0,

    pub fn init(a: Allocator, options: struct {
        level: c_int = 3,
        limit: usize = std.math.maxInt(usize),
        row_limit: usize = std.math.maxInt(u32),
        group_large_rows: bool = false,
    }) !Writer {
        var self = Writer{
            .a = a,
            .level = options.level,
            .limit = options.limit,
            .row_limit = options.row_limit,
            .group_large_rows = options.group_large_rows,
        };
        try self.out.resize(a, header_size);
        return self;
    }

    pub fn deinit(self: *Writer) void {
        self.out.deinit(self.a);
        self.block.deinit(self.a);
        self.index.deinit(self.a);
    }

    pub fn append(self: *Writer, line: []const u8, seq: i64) !void {
        // Readers bound decompression per frame. A single large line cannot
        // roll over into another frame and also needs room for the newline.
        if (line.len >= max_frame_raw) return error.HistoryTooLarge;
        // A pair of long tool logs can exceed the normal block size. Keep a
        // few together so repeated output shares a compression dictionary.
        // Ordinary messages and persistent archives retain the small blocks.
        const target: usize = if (self.group_large_rows and self.rows < 16) 1 << 20 else target_frame_raw;
        if (self.rows != 0 and (self.block.items.len + line.len + 1 > target or self.rows >= self.row_limit)) try self.flush();
        if (self.rows == 0) self.first = seq;
        self.last = seq;
        try self.block.appendSlice(self.a, line);
        try self.block.append(self.a, '\n');
        self.rows += 1;
    }

    fn flush(self: *Writer) !void {
        if (self.rows == 0) return;
        const a = self.a;
        const raw_bytes = self.block.items;
        const crc = archiveCrc(raw_bytes);
        const compressed = try c_libs.zstd.compressAlloc(a, raw_bytes, self.level);
        defer a.free(compressed);

        const use_zstd = compressed.len < raw_bytes.len;
        const payload = if (use_zstd) compressed else raw_bytes;
        if (self.out.items.len + payload.len > self.limit) return error.HistoryTooLarge;
        const offset: u64 = self.out.items.len;
        try self.out.appendSlice(a, payload);

        try self.index.append(a, .{
            .offset = offset,
            .comp_len = @intCast(payload.len),
            .raw_len = @intCast(raw_bytes.len),
            .codec = if (use_zstd) codec_zstd else codec_raw,
            .min_seq = self.first,
            .max_seq = self.last,
            .count = self.rows,
            .crc32 = crc,
        });

        self.rows = 0;
        self.block.clearRetainingCapacity();
    }

    /// Forward an entire frame to a KARC reader. The CRC covers the raw
    /// bytes and survives relocation. The receiver still verifies each CRC.
    pub fn appendEncoded(self: *Writer, source: FrameIndexEntry, payload: []const u8) !void {
        if (source.min_seq <= self.last or source.max_seq < source.min_seq or
            source.count == 0 or source.count > source.max_seq - source.min_seq + 1 or
            source.count > source.raw_len / 9 or source.comp_len != payload.len)
            return error.InvalidHistoryOrder;
        try self.flush();
        if (self.out.items.len + payload.len > self.limit) return error.HistoryTooLarge;
        var entry = source;
        entry.offset = self.out.items.len;
        try self.index.append(self.a, entry);
        try self.out.appendSlice(self.a, payload);
        self.last = entry.max_seq;
    }

    pub fn finish(self: *Writer, compacted: bool) ![]u8 {
        try self.flush();
        const a = self.a;
        const index_offset: u64 = self.out.items.len;
        const index_json = try std.json.Stringify.valueAlloc(a, self.index.items, .{});
        defer a.free(index_json);
        const index_crc = archiveCrc(index_json);
        if (self.out.items.len + index_json.len > self.limit) return error.HistoryTooLarge;
        try self.out.appendSlice(a, index_json);

        // Fill 32B KARC header
        @memcpy(self.out.items[0..4], &magic);
        std.mem.writeInt(u16, self.out.items[4..6], version, .little);
        std.mem.writeInt(u16, self.out.items[6..8], if (compacted) 1 else 0, .little);
        std.mem.writeInt(u32, self.out.items[8..12], @intCast(self.index.items.len), .little);
        std.mem.writeInt(u32, self.out.items[12..16], 0, .little);
        std.mem.writeInt(u64, self.out.items[16..24], index_offset, .little);
        std.mem.writeInt(u32, self.out.items[24..28], @intCast(index_json.len), .little);
        std.mem.writeInt(u32, self.out.items[28..32], index_crc, .little);

        return self.out.toOwnedSlice(a);
    }
};

/// Decode all raw JSON lines from a `.karc` image whose seq matches `(after_seq, before_seq)`.
pub fn decodeRangeAlloc(a: Allocator, karc_bytes: []const u8, after_seq: i64, before_seq: i64) !std.ArrayList([]u8) {
    const parsed_idx = try format.parseIndex(a, karc_bytes);
    defer parsed_idx.deinit();

    var results: std.ArrayList([]u8) = .empty;
    errdefer {
        for (results.items) |it| a.free(it);
        results.deinit(a);
    }

    for (parsed_idx.value) |fe| {
        if (fe.max_seq <= after_seq or fe.min_seq >= before_seq) continue;
        const raw = try format.readFrame(a, karc_bytes, fe, max_frame_raw);
        defer a.free(raw);

        var lines = std.mem.splitScalar(u8, raw, '\n');
        while (lines.next()) |line| {
            const trimmed = std.mem.trim(u8, line, " \r\t");
            if (trimmed.len == 0) continue;
            if (fe.min_seq <= after_seq or fe.max_seq >= before_seq) {
                const seq = try format.entrySeq(a, trimmed);
                if (seq <= after_seq or seq >= before_seq) continue;
            }
            const copy = try a.dupe(u8, trimmed);
            errdefer a.free(copy);
            try results.append(a, copy);
        }
    }
    return results;
}

/// Read ONLY the 32B header and trailing JSON frame index from a `.karc` file on disk
/// (no full-file read and zero Zstd frame decompression).
pub fn readIndexFromFileAlloc(a: Allocator, path: []const u8) ![]FrameIndexEntry {
    const io = std.Io.Threaded.global_single_threaded.io();
    const f = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer f.close(io);
    return readIndex(a, io, f, try f.length(io));
}

pub fn readIndex(a: Allocator, io: std.Io, f: std.Io.File, file_len: u64) ![]FrameIndexEntry {
    if (file_len < header_size) return error.InvalidKarc;

    var hdr: [header_size]u8 = undefined;
    if (try f.readPositionalAll(io, &hdr, 0) != header_size) return error.InvalidKarc;
    if (!std.mem.eql(u8, hdr[0..4], &magic)) return error.InvalidKarc;
    const ver = std.mem.readInt(u16, hdr[4..6], .little);
    if (ver != version) return error.UnsupportedKarcVersion;
    const idx_off = std.mem.readInt(u64, hdr[16..24], .little);
    const idx_len = std.mem.readInt(u32, hdr[24..28], .little);
    const idx_crc = std.mem.readInt(u32, hdr[28..32], .little);
    if (idx_len > 16 << 20 or idx_off < header_size or idx_off > file_len or idx_len > file_len - idx_off) return error.CorruptKarc;

    const idx_buf = try a.alloc(u8, idx_len);
    defer a.free(idx_buf);
    if (try f.readPositionalAll(io, idx_buf, idx_off) != idx_len) return error.CorruptKarc;
    if (archiveCrc(idx_buf) != idx_crc) return error.CorruptKarc;

    const parsed_idx = try @import("shared").timeline_json.parse([]const FrameIndexEntry, a, idx_buf, .{ .ignore_unknown_fields = true });
    defer parsed_idx.deinit();
    if (parsed_idx.value.len != std.mem.readInt(u32, hdr[8..12], .little)) return error.CorruptKarc;
    var end: u64 = header_size;
    for (parsed_idx.value) |fe| {
        if (fe.offset < end or fe.offset > idx_off or fe.comp_len > idx_off - fe.offset or
            fe.comp_len == 0 or fe.raw_len == 0 or
            (fe.codec != codec_raw and fe.codec != codec_zstd) or
            (fe.codec == codec_raw and fe.comp_len != fe.raw_len)) return error.CorruptKarc;
        end = fe.offset + fe.comp_len;
    }
    return a.dupe(FrameIndexEntry, parsed_idx.value);
}

/// A display projection belongs to the same immutable file and frame as its
/// compressed bytes. Never cache a query's range, hot edits or enriched rows.
/// Full-detail requests always use the original payload.
pub const Projection = struct {
    pub const Row = struct { seq: i64, id: []const u8, raw: []const u8, source_len: usize };
    // Published frames are immutable. The cache holds one reference, and
    // a page can hold another until it has merged and serialized the rows.
    refs: std.atomic.Value(usize) = .init(1),
    arena: std.heap.ArenaAllocator,
    rows: std.ArrayList(Row) = .empty,
    source_bytes: usize = 0,
    stored: usize = 0,
    complete: bool = true,

    fn create(a: Allocator) ?*Projection {
        const frame = a.create(Projection) catch return null;
        frame.* = .{ .arena = .init(a) };
        return frame;
    }

    fn retain(self: *Projection) void {
        _ = self.refs.fetchAdd(1, .monotonic);
    }

    fn cost(self: *const Projection) usize {
        return @sizeOf(Projection) + self.arena.queryCapacity();
    }

    fn release(self: *Projection) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        const a = self.arena.child_allocator;
        self.arena.deinit();
        a.destroy(self);
    }

    /// A page may finish after the cache lock has been released, even
    /// after replacement of the entire archive. Only pin under that lock.
    /// Bound the lifetime extension per query to one cache's worth of data.
    pub const Pins = struct {
        frames: [ReadCache.max_frames]*Projection = undefined,
        count: usize = 0,
        bytes: usize = 0,

        pub fn pin(self: *Pins, frame: *Projection) bool {
            const size = frame.cost();
            if (self.count == self.frames.len or size > ReadCache.budget - self.bytes) return false;
            frame.retain();
            self.frames[self.count] = frame;
            self.count += 1;
            self.bytes += size;
            return true;
        }

        pub fn deinit(self: *Pins) void {
            for (self.frames[0..self.count]) |frame| frame.release();
            self.* = .{};
        }
    };

    pub fn remember(self: *Projection, row: Row) void {
        std.debug.assert(self.complete and self.refs.load(.monotonic) == 1);
        // Large unabridged frames are a poor trade for compressed cache
        // space. Failure to populate this optional index never fails a read.
        self.stored += row.id.len + row.raw.len + @sizeOf(Row);
        if (self.stored > ReadCache.budget / 16) {
            self.complete = false;
            return;
        }
        const a = self.arena.allocator();
        self.rows.ensureUnusedCapacity(a, 1) catch {
            self.complete = false;
            return;
        };
        const data = a.alloc(u8, row.id.len + row.raw.len) catch {
            self.complete = false;
            return;
        };
        @memcpy(data[0..row.id.len], row.id);
        @memcpy(data[row.id.len..], row.raw);
        self.rows.appendAssumeCapacity(.{ .id = data[0..row.id.len], .seq = row.seq, .raw = data[row.id.len..], .source_len = row.source_len });
        self.source_bytes += row.source_len;
    }
};

/// Optional benchmark counters. Normal daemon reads do not sample the clock.
pub const ReadStats = struct {
    frames: usize = 0,
    projected_hits: usize = 0,
    read_bytes: usize = 0,
    decoded_bytes: usize = 0,
    read_ns: i64 = 0,
    decode_ns: i64 = 0,
    rows_ns: i64 = 0,

    fn now(io: std.Io) i64 {
        return @intCast(std.Io.Clock.awake.now(io).toNanoseconds());
    }
};

/// One shared budget for the active archive, regardless of runtime. Archives
/// are replaced atomically. Check the opened file, not the path before open.
/// A busy reader must never block a snapshot on the actor.
pub const ReadCache = struct {
    const Slot = struct {
        offset: u64,
        payload: []u8,
        projection: ?*Projection = null,

        fn release(self: Slot, a: Allocator) usize {
            const cost = self.payload.len + if (self.projection) |p| p.cost() else 0;
            if (self.projection) |p| p.release();
            a.free(self.payload);
            return cost;
        }
    };
    const budget = 2 << 20;
    const max_frames = 32;
    mutex: std.Io.Mutex = .init,
    path: []u8 = &.{},
    stat: ?std.Io.File.Stat = null,
    index: []FrameIndexEntry = &.{},
    ordered: bool = false,
    blocks: std.ArrayList(Slot) = .empty, // oldest first
    used: usize = 0,
    stats: ?*ReadStats = null,

    pub fn deinit(self: *ReadCache, a: Allocator) void {
        for (self.blocks.items) |slot| _ = slot.release(a);
        self.blocks.deinit(a);
        a.free(self.index);
        a.free(self.path);
        self.blocks = .empty;
        self.index = &.{};
        self.path = &.{};
        self.used = 0;
        self.stat = null;
    }

    fn matches(self: *ReadCache, path: []const u8, st: std.Io.File.Stat) bool {
        const prev = self.stat orelse return false;
        return prev.inode == st.inode and prev.size == st.size and
            prev.mtime.toNanoseconds() == st.mtime.toNanoseconds() and
            prev.ctime.toNanoseconds() == st.ctime.toNanoseconds() and std.mem.eql(u8, self.path, path);
    }

    fn find(self: *ReadCache, offset: u64) ?*Slot {
        for (self.blocks.items, 0..) |slot, i| {
            if (slot.offset == offset) {
                const hit = self.blocks.orderedRemove(i);
                self.blocks.appendAssumeCapacity(hit);
                return &self.blocks.items[self.blocks.items.len - 1];
            }
        }
        return null;
    }

    fn keep(self: *ReadCache, a: Allocator, offset: u64, payload: []u8) bool {
        if (payload.len > budget / 2) return false;
        while (self.blocks.items.len >= max_frames or self.used + payload.len > budget) {
            self.used -= self.blocks.orderedRemove(0).release(a);
        }
        self.blocks.append(a, .{ .offset = offset, .payload = payload }) catch return false;
        self.used += payload.len;
        return true;
    }

    /// find and keep both put the current frame at the back of the LRU.
    fn keepProjection(self: *ReadCache, a: Allocator, projection: *Projection) void {
        const cost = projection.cost();
        if (cost > budget / 8) return;
        while (self.used + cost > budget) {
            if (self.blocks.items.len == 1) return;
            self.used -= self.blocks.orderedRemove(0).release(a);
        }
        const current = &self.blocks.items[self.blocks.items.len - 1];
        std.debug.assert(current.projection == null);
        projection.retain();
        current.projection = projection;
        self.used += cost;
    }
};

test "pinned frame survives eviction, respects both limits and releases on the last reader" {
    const t = std.testing;
    const a = t.allocator;
    var cache: ReadCache = .{};
    defer cache.deinit(a);
    const payload = try a.dupe(u8, "compressed");
    if (!cache.keep(a, 1, payload)) {
        a.free(payload);
        return error.NotCached;
    }
    {
        const frame = Projection.create(a) orelse return error.OutOfMemory;
        defer frame.release();
        frame.remember(.{ .seq = 8, .id = "row", .raw = "{}", .source_len = 100 });
        cache.keepProjection(a, frame);
    }
    const p = cache.find(1).?.projection.?;
    var first: Projection.Pins = .{};
    defer first.deinit();
    var last: Projection.Pins = .{};
    defer last.deinit();
    try t.expect(first.pin(p));
    for (0..ReadCache.max_frames) |_| try t.expect(last.pin(p));
    try t.expect(!last.pin(p));
    var full = Projection.Pins{ .bytes = ReadCache.budget - p.cost() + 1 };
    try t.expect(!full.pin(p));
    try t.expectEqual(0, full.count);
    cache.deinit(a);
    try t.expectEqual(0, cache.used);
    first.deinit();
    try t.expectEqual(ReadCache.max_frames, p.refs.load(.acquire));
    try t.expectEqualStrings("row", p.rows.items[0].id);
    try t.expectEqualStrings("{}", p.rows.items[0].raw);
}

pub const RangeLimit = struct {
    rows: usize = 0,
    bytes: usize = 0,
    /// A descending query can have a positive lower bound when a newer
    /// edit is stored outside the archive.
    newest_first: bool = false,
    /// Owned by the daemon. Only pass this for bounded reads with its allocator.
    cache: ?*ReadCache = null,
};

/// Seek just the frames overlapping the requested sequence range. Bounded
/// tail queries start at the end of the file. A zero limit is unbounded.
pub fn readRangeFromFileAlloc(
    a: Allocator,
    path: []const u8,
    after_seq: i64,
    before_seq: i64,
    limit: RangeLimit,
) !std.ArrayList([]u8) {
    const Collector = struct {
        allocator: Allocator,
        after: i64,
        before: i64,
        lines: std.ArrayList([]u8) = .empty,

        pub fn onLine(self: *@This(), line: []const u8) !void {
            const seq = try format.entrySeq(self.allocator, line);
            if (seq <= self.after or seq >= self.before) return;
            const copy = try self.allocator.dupe(u8, line);
            errdefer self.allocator.free(copy);
            try self.lines.append(self.allocator, copy);
        }
    };
    var result = Collector{ .allocator = a, .after = after_seq, .before = before_seq };
    errdefer {
        for (result.lines.items) |it| a.free(it);
        result.lines.deinit(a);
    }
    try visitRangeFromFile(a, path, after_seq, before_seq, limit, &result);
    return result.lines;
}

/// Bulk exports read adjacent compressed frames in a single bounded I/O.
pub fn visitEncodedPrefix(a: Allocator, path: []const u8, before: i64, visitor: anytype) !void {
    const io = std.Io.Threaded.global_single_threaded.io();
    const f = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer f.close(io);
    const frames = try readIndex(a, io, f, try f.length(io));
    defer a.free(frames);
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);
    var first: usize = 0;
    while (first < frames.len) {
        if (frames[first].min_seq >= before) {
            first += 1;
            continue;
        }
        if (frames[first].comp_len > 32 << 20) return error.HistoryTooLarge;
        const offset = frames[first].offset;
        var len: usize = frames[first].comp_len;
        var end = first + 1;
        while (end < frames.len) : (end += 1) {
            const next = frames[end];
            if (next.min_seq >= before or next.offset != offset + len or len + next.comp_len > 1 << 20) break;
            len += next.comp_len;
        }
        try buf.resize(a, len);
        if (try f.readPositionalAll(io, buf.items, offset) != len) return error.CorruptKarc;
        for (frames[first..end]) |fe| {
            const at: usize = @intCast(fe.offset - offset);
            try visitor.onFrame(fe, buf.items[at..][0..fe.comp_len]);
        }
        first = end;
    }
}

// The writer orders frames by sequence. Older custom archives with
// overlapping ranges can still use a linear scan.
fn orderedFrames(frames: []const FrameIndexEntry) bool {
    for (frames, 0..) |fe, i| {
        if (fe.min_seq > fe.max_seq or (i > 0 and frames[i - 1].max_seq >= fe.min_seq)) return false;
    }
    return true;
}

fn intersectingFrames(frames: []const FrameIndexEntry, after: i64, before: i64) []const FrameIndexEntry {
    var lo: usize = 0;
    var hi = frames.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (frames[mid].max_seq <= after) lo = mid + 1 else hi = mid;
    }
    const first = lo;
    hi = frames.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (frames[mid].min_seq < before) lo = mid + 1 else hi = mid;
    }
    return frames[first..lo];
}

/// Deliver complete matching frames. Each visitor filters its boundary
/// entries, avoiding a second parse when it already needs the sequence.
/// The visitor borrows each line until onLine returns. At most one decompressed
/// frame is live, including when building an index for the entire archive.
pub fn visitRangeFromFile(
    a: Allocator,
    path: []const u8,
    after_seq: i64,
    before_seq: i64,
    limit: RangeLimit,
    visitor: anytype,
) !void {
    const io = std.Io.Threaded.global_single_threaded.io();
    const f = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer f.close(io);
    const st = try f.stat(io);
    const locked = if (limit.cache) |c| (if (c.mutex.tryLock()) c else null) else null;
    defer if (locked) |c| c.mutex.unlock(io);
    var cache: ?*ReadCache = null;
    const frames = blk: {
        if (locked) |c| {
            if (c.matches(path, st)) {
                cache = c;
                break :blk c.index;
            }
            c.deinit(a);
        }
        const entries = try readIndex(a, io, f, st.size);
        if (locked) |c| {
            const cost = entries.len * @sizeOf(FrameIndexEntry);
            if (cost <= ReadCache.budget / 2) {
                c.path = a.dupe(u8, path) catch break :blk entries;
                c.stat = st;
                c.index = entries;
                c.ordered = orderedFrames(entries);
                c.used = cost;
                cache = c;
            }
        }
        break :blk entries;
    };
    defer if (cache == null) a.free(frames);
    const candidates = if (cache != null and cache.?.ordered) intersectingFrames(frames, after_seq, before_seq) else frames;
    const reverse = limit.newest_first or (after_seq <= 0 and (limit.rows > 0 or limit.bytes > 0));
    var guaranteed_count: usize = 0;
    var guaranteed_bytes: usize = 0;
    var step: usize = 0;
    while (step < candidates.len) : (step += 1) {
        const fi = if (reverse) candidates.len - 1 - step else step;
        const fe = candidates[fi];
        if (fe.max_seq <= after_seq or fe.min_seq >= before_seq) continue;
        if (fe.raw_len > max_frame_raw or fe.comp_len > 32 << 20) return error.HistoryTooLarge;

        const counts = try visitFrame(a, io, f, fe, cache, visitor);
        // Only count frames strictly interior to (after_seq, before_seq) toward early stop
        // so boundary frames with out-of-range rows never truncate the requested page.
        if (fe.min_seq > after_seq and fe.max_seq < before_seq) {
            guaranteed_count += counts.rows;
            guaranteed_bytes += counts.bytes;
        }
        if (limit.rows > 0 and guaranteed_count >= limit.rows) break;
        if (limit.bytes > 0 and guaranteed_count > 1 and guaranteed_bytes > limit.bytes) break;
    }
}

const FrameCounts = struct { rows: usize, bytes: usize };

fn visitFrame(a: Allocator, io: std.Io, f: std.Io.File, fe: FrameIndexEntry, cache: ?*ReadCache, visitor: anytype) !FrameCounts {
    const project = comptime @hasDecl(@TypeOf(visitor.*), "onProjectedRows");
    const stats = if (cache) |c| c.stats else null;
    const start = if (stats != null) ReadStats.now(io) else 0;
    if (stats) |m| m.frames += 1;
    const hit = if (cache) |c| c.find(fe.offset) else null;
    if (project and visitor.summaries and hit != null) {
        if (hit.?.projection) |p| {
            try visitor.onProjectedRows(p);
            if (stats) |m| {
                m.projected_hits += 1;
                m.rows_ns += ReadStats.now(io) - start;
            }
            return .{ .rows = p.rows.items.len, .bytes = p.source_bytes };
        }
    }

    const comp_buf = if (hit) |slot| slot.payload else try a.alloc(u8, fe.comp_len);
    var borrowed = hit != null;
    defer if (!borrowed) a.free(comp_buf);
    if (!borrowed and try f.readPositionalAll(io, comp_buf, fe.offset) != fe.comp_len) return error.CorruptKarc;
    const loaded = if (stats != null) ReadStats.now(io) else 0;
    if (stats) |m| {
        if (!borrowed) m.read_bytes += fe.comp_len;
        m.read_ns += loaded - start;
    }
    const decoded = if (fe.codec == codec_zstd) try c_libs.zstd.decompressAlloc(a, comp_buf, max_frame_raw) else null;
    defer if (decoded) |buf| a.free(buf);
    const raw = decoded orelse comp_buf;
    // Cached bytes entered this cache only after the checksum passed for
    // this exact file version and frame.
    if (raw.len != fe.raw_len or (!borrowed and archiveCrc(raw) != fe.crc32)) return error.CorruptKarc;
    if (!borrowed and fe.codec == codec_zstd) {
        if (cache) |c| borrowed = c.keep(a, fe.offset, comp_buf);
    }
    const unpacked = if (stats != null) ReadStats.now(io) else 0;
    if (stats) |m| {
        if (decoded != null) m.decoded_bytes += raw.len;
        m.decode_ns += unpacked - loaded;
    }

    const capture = project and visitor.summaries and borrowed and fe.raw_len <= format.target_frame_raw * 2;
    const projection = if (capture) Projection.create(a) else null;
    defer if (projection) |p| p.release();
    var counts: FrameCounts = .{ .rows = 0, .bytes = 0 };
    var lines = std.mem.splitScalar(u8, raw, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \r\t");
        if (trimmed.len == 0) continue;
        if (project and projection != null and projection.?.complete) {
            try visitor.onSummaryLine(trimmed, projection);
        } else try visitor.onLine(trimmed);
        counts.rows += 1;
        counts.bytes += trimmed.len;
    }
    // Use the same immutable rows on the first read and subsequent hits.
    // An incomplete capture was already flushed by the visitor. It never
    // becomes a cache entry, even when the omitted row was out of range.
    if (project and projection != null and projection.?.complete) {
        const p = projection.?;
        try visitor.onProjectedRows(p);
        if (p.rows.items.len == counts.rows and p.source_bytes == counts.bytes)
            cache.?.keepProjection(a, p);
    }
    if (stats) |m| m.rows_ns += ReadStats.now(io) - unpacked;
    return counts;
}

test "binary frame lookup respects exclusive bounds and sparse sequence numbers" {
    const t = std.testing;
    var frames: [31]FrameIndexEntry = undefined;
    for (&frames, 0..) |*fe, i| {
        fe.min_seq = @intCast(i * 100 + 1);
        fe.max_seq = fe.min_seq + 49;
    }
    try t.expect(orderedFrames(&frames));
    try t.expectEqual(0, intersectingFrames(&frames, 50, 101).len);
    try t.expectEqual(2, intersectingFrames(&frames, 149, 202).len);
    try t.expectEqual(201, intersectingFrames(&frames, 150, 301)[0].min_seq);
    try t.expectEqual(31, intersectingFrames(&frames, 0, 3051).len);
    try t.expectEqual(0, intersectingFrames(&frames, 3050, 3100).len);
    frames[1].min_seq = 50;
    try t.expect(!orderedFrames(&frames));
}

test "bounded archive cache keeps only compressed bytes and notices atomic replacement" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var cache: ReadCache = .{};
    defer cache.deinit(a);
    const line: [800]u8 = @splat('x');
    const bytes = try encodeArchiveAlloc(a, &.{&line}, &.{1}, false);
    defer a.free(bytes);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "test.karc", .data = bytes });
    const path = try tmp.dir.realPathFileAlloc(t.io, "test.karc", a);
    defer a.free(path);
    const Visitor = struct {
        want: []const u8,
        pub fn onLine(self: *@This(), got: []const u8) !void {
            try std.testing.expectEqualStrings(self.want, got);
        }
    };
    var v = Visitor{ .want = &line };
    const range = RangeLimit{ .rows = 1, .cache = &cache };
    try visitRangeFromFile(a, path, 0, 2, range, &v);
    try t.expectEqual(1, cache.blocks.items.len);
    const buf = cache.blocks.items[0].payload;
    try visitRangeFromFile(a, path, 0, 2, range, &v);
    try t.expect(cache.blocks.items[0].payload.ptr == buf.ptr);
    try t.expect(cache.used < line.len);
    {
        try t.expect(cache.mutex.tryLock());
        defer cache.mutex.unlock(t.io);
        try visitRangeFromFile(a, path, 0, 2, range, &v);
    }
    const changed: [800]u8 = @splat('y');
    v.want = &changed;
    const replacement = try encodeArchiveAlloc(a, &.{v.want}, &.{1}, false);
    defer a.free(replacement);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "new.karc", .data = replacement });
    try std.Io.Dir.rename(tmp.dir, "new.karc", tmp.dir, "test.karc", t.io);
    try visitRangeFromFile(a, path, 0, 2, range, &v);
    replacement[replacement.len - 1] ^= 1;
    try tmp.dir.writeFile(t.io, .{ .sub_path = "bad.karc", .data = replacement });
    try std.Io.Dir.rename(tmp.dir, "bad.karc", tmp.dir, "test.karc", t.io);
    try t.expectError(error.CorruptKarc, visitRangeFromFile(a, path, 0, 2, range, &v));
    try t.expectEqual(0, cache.used);
}

test "archive cache enforces byte budget and promotes a recently used block" {
    const t = std.testing;
    const a = t.allocator;
    var c: ReadCache = .{};
    defer c.deinit(a);
    for (0..4) |i| try t.expect(c.keep(a, i, try a.alloc(u8, ReadCache.budget / 4)));
    try t.expect(c.find(0) != null);
    try t.expect(c.keep(a, 4, try a.alloc(u8, ReadCache.budget / 4)));
    try t.expect(c.find(1) == null and c.find(0) != null);
    try t.expectEqual(ReadCache.budget, c.used);
}

test "archive visitor borrows one frame at a time and propagates early failure" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(path);
    const full = try std.fs.path.join(t.allocator, &.{ path, "many.karc" });
    defer t.allocator.free(full);
    const line = try t.allocator.alloc(u8, target_frame_raw / 2 + 10);
    defer t.allocator.free(line);
    @memset(line, 'a');
    const entries = [_][]const u8{ line, line, line, "last" };
    const file = try encodeArchiveAlloc(t.allocator, &entries, &.{ 1, 2, 3, 4 }, true);
    defer t.allocator.free(file);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "many.karc", .data = file });
    const Visitor = struct {
        count: usize = 0,
        stop_at: usize = 0,
        pub fn onLine(v: *@This(), bytes: []const u8) !void {
            v.count += 1;
            if (v.count == v.stop_at) return error.Interrupted;
            if (v.count < 4) {
                try std.testing.expectEqual(target_frame_raw / 2 + 10, bytes.len);
            } else {
                try std.testing.expectEqualStrings("last", bytes);
            }
        }
    };
    var visitor = Visitor{ .stop_at = 2 };
    try t.expectError(error.Interrupted, visitRangeFromFile(t.allocator, full, 0, 5, .{}, &visitor));
    try t.expectEqual(2, visitor.count);
    visitor = .{};
    try visitRangeFromFile(t.allocator, full, 0, 5, .{}, &visitor);
    try t.expectEqual(4, visitor.count);
}

test "KARC seekable zstd archive roundtrip with CRC verification" {
    const a = std.testing.allocator;
    const entries = [_][]const u8{
        "{\"ID\":\"e1\",\"Seq\":1,\"Text\":\"hello world hello world hello world\"}",
        "{\"ID\":\"e2\",\"Seq\":2,\"Text\":\"second entry second entry second entry\"}",
        "{\"ID\":\"e3\",\"Seq\":3,\"Text\":\"third entry third entry third entry\"}",
    };
    const seqs = [_]i64{ 1, 2, 3 };
    const karc = try encodeArchiveAlloc(a, &entries, &seqs, false);
    defer a.free(karc);

    var decoded = try decodeRangeAlloc(a, karc, 0, 100);
    defer {
        for (decoded.items) |it| a.free(it);
        decoded.deinit(a);
    }
    try std.testing.expectEqual(@as(usize, 3), decoded.items.len);
    try std.testing.expectEqualStrings(entries[0], decoded.items[0]);
    try std.testing.expectEqualStrings(entries[2], decoded.items[2]);

    // Verify positional file index & seekable range read on disk.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.Io.Threaded.global_single_threaded.io();
    try tmp.dir.writeFile(io, .{ .sub_path = "sample.karc", .data = karc });
    const full = try tmp.dir.realPathFileAlloc(io, "sample.karc", a);
    defer a.free(full);

    const idx = try readIndexFromFileAlloc(a, full);
    defer a.free(idx);
    try std.testing.expectEqual(@as(usize, 1), idx.len);
    try std.testing.expectEqual(@as(i64, 1), idx[0].min_seq);
    try std.testing.expectEqual(@as(i64, 3), idx[0].max_seq);

    var seeked = try readRangeFromFileAlloc(a, full, 0, 100, .{ .rows = 2 });
    defer {
        for (seeked.items) |it| a.free(it);
        seeked.deinit(a);
    }
    try std.testing.expectEqual(@as(usize, 3), seeked.items.len);
    try std.testing.expectEqualStrings(entries[2], seeked.items[2]);
    var middle = try readRangeFromFileAlloc(a, full, 1, 3, .{});
    defer {
        for (middle.items) |it| a.free(it);
        middle.deinit(a);
    }
    try std.testing.expectEqual(1, middle.items.len);
    try std.testing.expectEqualStrings(entries[1], middle.items[0]);
}

test "archive ranges exclude the boundaries even inside the same frame" {
    const t = std.testing;
    const a = t.allocator;
    const entries = [_][]const u8{ "{\"Seq\":1}", "{\"Seq\":4}", "{\"Seq\":9}" };
    const karc = try encodeArchiveAlloc(a, &entries, &.{ 1, 4, 9 }, false);
    defer a.free(karc);
    var decoded = try decodeRangeAlloc(a, karc, 1, 9);
    defer {
        for (decoded.items) |item| a.free(item);
        decoded.deinit(a);
    }
    try t.expectEqual(1, decoded.items.len);
    try t.expectEqualStrings(entries[1], decoded.items[0]);
}

test "archive writer refuses a row that cannot fit in a readable frame with its newline" {
    const a = std.testing.allocator;
    const row = try a.alloc(u8, 16 << 20);
    defer a.free(row);
    @memset(row, 'x');
    var writer = try Writer.init(a, .{});
    defer writer.deinit();
    try std.testing.expectError(error.HistoryTooLarge, writer.append(row, 1));
}
