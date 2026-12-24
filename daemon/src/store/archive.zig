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

/// Decode all raw JSON lines from a `.karc` image whose seq matches `[min_seq_exclusive, before_seq)`.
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
        const raw = try format.readFrame(a, karc_bytes, fe, 16 << 20);
        defer a.free(raw);

        var lines = std.mem.splitScalar(u8, raw, '\n');
        while (lines.next()) |line| {
            const trimmed = std.mem.trim(u8, line, " \r\t");
            if (trimmed.len == 0) continue;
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

fn readIndex(a: Allocator, io: std.Io, f: std.Io.File, file_len: u64) ![]FrameIndexEntry {
    if (file_len < header_size) return error.InvalidKarc;

    var hdr: [header_size]u8 = undefined;
    if (try f.readPositionalAll(io, &hdr, 0) != header_size) return error.InvalidKarc;
    if (!std.mem.eql(u8, hdr[0..4], &magic)) return error.InvalidKarc;
    const ver = std.mem.readInt(u16, hdr[4..6], .little);
    if (ver != version) return error.UnsupportedKarcVersion;
    const idx_off = std.mem.readInt(u64, hdr[16..24], .little);
    const idx_len = std.mem.readInt(u32, hdr[24..28], .little);
    const idx_crc = std.mem.readInt(u32, hdr[28..32], .little);
    if (idx_len > 16 << 20 or idx_off > file_len or idx_len > file_len - idx_off) return error.CorruptKarc;

    const idx_buf = try a.alloc(u8, idx_len);
    defer a.free(idx_buf);
    if (try f.readPositionalAll(io, idx_buf, idx_off) != idx_len) return error.CorruptKarc;
    if (archiveCrc(idx_buf) != idx_crc) return error.CorruptKarc;

    const parsed_idx = try std.json.parseFromSlice([]const FrameIndexEntry, a, idx_buf, .{ .ignore_unknown_fields = true });
    defer parsed_idx.deinit();
    return a.dupe(FrameIndexEntry, parsed_idx.value);
}

pub const RangeLimit = struct { rows: usize = 0, bytes: usize = 0 };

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
        lines: std.ArrayList([]u8) = .empty,

        pub fn onLine(self: *@This(), line: []const u8) !void {
            const copy = try self.allocator.dupe(u8, line);
            errdefer self.allocator.free(copy);
            try self.lines.append(self.allocator, copy);
        }
    };
    var result = Collector{ .allocator = a };
    errdefer {
        for (result.lines.items) |it| a.free(it);
        result.lines.deinit(a);
    }
    try visitRangeFromFile(a, path, after_seq, before_seq, limit, &result);
    return result.lines;
}

/// Deliver lines from matching frames in the same order as readRangeFromFileAlloc.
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
    const file_len = try f.length(io);
    const frames = try readIndex(a, io, f, file_len);
    defer a.free(frames);
    const reverse = after_seq <= 0 and (limit.rows > 0 or limit.bytes > 0);
    var guaranteed_count: usize = 0;
    var guaranteed_bytes: usize = 0;
    var step: usize = 0;
    while (step < frames.len) : (step += 1) {
        const fi = if (reverse) frames.len - 1 - step else step;
        const fe = frames[fi];
        if (fe.max_seq <= after_seq or fe.min_seq >= before_seq) continue;
        if (fe.comp_len > 32 << 20 or fe.offset > file_len or fe.comp_len > file_len - fe.offset) return error.CorruptKarc;

        const comp_buf = try a.alloc(u8, fe.comp_len);
        defer a.free(comp_buf);
        if (try f.readPositionalAll(io, comp_buf, fe.offset) != fe.comp_len) return error.CorruptKarc;
        const decoded = if (fe.codec == codec_zstd) try c_libs.zstd.decompressAlloc(a, comp_buf, 16 << 20) else null;
        defer if (decoded) |buf| a.free(buf);
        const raw = decoded orelse comp_buf;
        if (archiveCrc(raw) != fe.crc32) return error.CorruptKarc;

        var frame_lines: usize = 0;
        var frame_bytes: usize = 0;
        var lines = std.mem.splitScalar(u8, raw, '\n');
        while (lines.next()) |line| {
            const trimmed = std.mem.trim(u8, line, " \r\t");
            if (trimmed.len == 0) continue;
            try visitor.onLine(trimmed);
            frame_lines += 1;
            frame_bytes += trimmed.len;
        }
        // Only count frames strictly interior to (after_seq, before_seq) toward early stop
        // so boundary frames with out-of-range rows never truncate the requested page.
        if (fe.min_seq > after_seq and fe.max_seq < before_seq) {
            guaranteed_count += frame_lines;
            guaranteed_bytes += frame_bytes;
        }
        if (limit.rows > 0 and guaranteed_count >= limit.rows) break;
        if (limit.bytes > 0 and guaranteed_count > 1 and guaranteed_bytes > limit.bytes) break;
    }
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
}
