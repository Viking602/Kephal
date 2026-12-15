//! Seekable `.karc` Zstd session archive format (bit-for-bit compatible with Go `store/archive.go`).
//! Header (32B): "KARC" | version(u16=1) | flags(u16) | frame_count(u32) | reserved(u32) | index_offset(u64) | index_len(u32) | index_crc32(u32)
//! Frames: raw or Zstd-compressed JSON-lines blocks (~256 KiB target per frame) + trailing JSON frame index.
const std = @import("std");
const c_libs = @import("../c_libs.zig");
const Allocator = std.mem.Allocator;

pub const magic: [4]u8 = .{ 'K', 'A', 'R', 'C' };
pub const version: u16 = 1;
pub const header_size: usize = 32;
pub const codec_raw: u8 = 0;
pub const codec_zstd: u8 = 1;
pub const target_frame_raw: usize = 256 << 10;

pub const FrameIndexEntry = struct {
    offset: u64,
    comp_len: u32,
    raw_len: u32,
    codec: u8,
    min_seq: i64,
    max_seq: i64,
    count: u32,
    crc32: u32,
};

/// Compress a slice of raw JSON Entry lines into a seekable `.karc` byte image.
pub fn encodeArchiveAlloc(a: Allocator, raw_entries: []const []const u8, seqs: []const i64, compacted: bool) ![]u8 {
    if (raw_entries.len != seqs.len) return error.InvalidArgument;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.resize(a, header_size);

    var index: std.ArrayList(FrameIndexEntry) = .empty;
    defer index.deinit(a);

    var block: std.ArrayList(u8) = .empty;
    defer block.deinit(a);

    var i: usize = 0;
    while (i < raw_entries.len) {
        block.clearRetainingCapacity();
        const min_seq = seqs[i];
        var max_seq = seqs[i];
        var count: u32 = 0;
        while (i < raw_entries.len) : (i += 1) {
            if (count > 0 and block.items.len + raw_entries[i].len + 1 > target_frame_raw) break;
            try block.appendSlice(a, raw_entries[i]);
            try block.append(a, '\n');
            max_seq = seqs[i];
            count += 1;
        }
        const raw_bytes = block.items;
        const crc = std.hash.Crc32.hash(raw_bytes);
        const compressed = try c_libs.zstd.compressAlloc(a, raw_bytes, 3);
        defer a.free(compressed);

        const use_zstd = compressed.len < raw_bytes.len;
        const payload = if (use_zstd) compressed else raw_bytes;
        const offset: u64 = out.items.len;
        try out.appendSlice(a, payload);

        try index.append(a, .{
            .offset = offset,
            .comp_len = @intCast(payload.len),
            .raw_len = @intCast(raw_bytes.len),
            .codec = if (use_zstd) codec_zstd else codec_raw,
            .min_seq = min_seq,
            .max_seq = max_seq,
            .count = count,
            .crc32 = crc,
        });
    }

    const index_offset: u64 = out.items.len;
    const index_json = try std.json.Stringify.valueAlloc(a, index.items, .{});
    defer a.free(index_json);
    const index_crc = std.hash.Crc32.hash(index_json);
    try out.appendSlice(a, index_json);

    // Fill 32B KARC header
    @memcpy(out.items[0..4], &magic);
    std.mem.writeInt(u16, out.items[4..6], version, .little);
    std.mem.writeInt(u16, out.items[6..8], if (compacted) 1 else 0, .little);
    std.mem.writeInt(u32, out.items[8..12], @intCast(index.items.len), .little);
    std.mem.writeInt(u32, out.items[12..16], 0, .little);
    std.mem.writeInt(u64, out.items[16..24], index_offset, .little);
    std.mem.writeInt(u32, out.items[24..28], @intCast(index_json.len), .little);
    std.mem.writeInt(u32, out.items[28..32], index_crc, .little);

    return out.toOwnedSlice(a);
}

/// Decode all raw JSON lines from a `.karc` image whose seq matches `[min_seq_exclusive, before_seq)`.
pub fn decodeRangeAlloc(a: Allocator, karc_bytes: []const u8, after_seq: i64, before_seq: i64) !std.ArrayList([]u8) {
    if (karc_bytes.len < header_size or !std.mem.eql(u8, karc_bytes[0..4], &magic)) return error.InvalidKarc;
    const ver = std.mem.readInt(u16, karc_bytes[4..6], .little);
    if (ver != version) return error.UnsupportedKarcVersion;
    const idx_off: usize = @intCast(std.mem.readInt(u64, karc_bytes[16..24], .little));
    const idx_len: usize = std.mem.readInt(u32, karc_bytes[24..28], .little);
    const idx_crc = std.mem.readInt(u32, karc_bytes[28..32], .little);
    if (idx_off + idx_len > karc_bytes.len) return error.CorruptKarc;
    const idx_slice = karc_bytes[idx_off..][0..idx_len];
    if (std.hash.Crc32.hash(idx_slice) != idx_crc) return error.CorruptKarc;

    const parsed_idx = try std.json.parseFromSlice([]const FrameIndexEntry, a, idx_slice, .{ .ignore_unknown_fields = true });
    defer parsed_idx.deinit();

    var results: std.ArrayList([]u8) = .empty;
    errdefer {
        for (results.items) |it| a.free(it);
        results.deinit(a);
    }

    for (parsed_idx.value) |fe| {
        if (fe.max_seq <= after_seq or fe.min_seq >= before_seq) continue;
        const foff: usize = @intCast(fe.offset);
        if (foff + fe.comp_len > karc_bytes.len) return error.CorruptKarc;
        const payload = karc_bytes[foff..][0..fe.comp_len];
        const raw = if (fe.codec == codec_zstd)
            try c_libs.zstd.decompressAlloc(a, payload, 16 << 20)
        else
            try a.dupe(u8, payload);
        defer a.free(raw);
        if (std.hash.Crc32.hash(raw) != fe.crc32) return error.CorruptKarc;

        var lines = std.mem.splitScalar(u8, raw, '\n');
        while (lines.next()) |line| {
            const trimmed = std.mem.trim(u8, line, " \r\t");
            if (trimmed.len == 0) continue;
            try results.append(a, try a.dupe(u8, trimmed));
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
    const file_len = try f.length(io);
    if (file_len < header_size) return error.InvalidKarc;

    var hdr: [header_size]u8 = undefined;
    if (try f.readPositionalAll(io, &hdr, 0) != header_size) return error.InvalidKarc;
    if (!std.mem.eql(u8, hdr[0..4], &magic)) return error.InvalidKarc;
    const ver = std.mem.readInt(u16, hdr[4..6], .little);
    if (ver != version) return error.UnsupportedKarcVersion;
    const idx_off = std.mem.readInt(u64, hdr[16..24], .little);
    const idx_len = std.mem.readInt(u32, hdr[24..28], .little);
    const idx_crc = std.mem.readInt(u32, hdr[28..32], .little);
    if (idx_len > 16 << 20 or idx_off + idx_len > file_len) return error.CorruptKarc;

    const idx_buf = try a.alloc(u8, idx_len);
    defer a.free(idx_buf);
    if (try f.readPositionalAll(io, idx_buf, idx_off) != idx_len) return error.CorruptKarc;
    if (std.hash.Crc32.hash(idx_buf) != idx_crc) return error.CorruptKarc;

    const parsed_idx = try std.json.parseFromSlice([]const FrameIndexEntry, a, idx_buf, .{ .ignore_unknown_fields = true });
    defer parsed_idx.deinit();
    return a.dupe(FrameIndexEntry, parsed_idx.value);
}

/// Seek directly to ONLY the `.karc` frames overlapping `(after_seq, before_seq)` on disk.
/// When `after_seq <= 0` and `max_entries > 0`, reads frames from newest to oldest and stops
/// as soon as `max_entries` lines are collected, avoiding full-archive I/O and decompression.
pub fn readRangeFromFileAlloc(
    a: Allocator,
    path: []const u8,
    after_seq: i64,
    before_seq: i64,
    max_entries: usize,
) !std.ArrayList([]u8) {
    const io = std.Io.Threaded.global_single_threaded.io();
    const f = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer f.close(io);
    const file_len = try f.length(io);
    if (file_len < header_size) return error.InvalidKarc;

    var hdr: [header_size]u8 = undefined;
    if (try f.readPositionalAll(io, &hdr, 0) != header_size) return error.InvalidKarc;
    if (!std.mem.eql(u8, hdr[0..4], &magic)) return error.InvalidKarc;
    const ver = std.mem.readInt(u16, hdr[4..6], .little);
    if (ver != version) return error.UnsupportedKarcVersion;
    const idx_off = std.mem.readInt(u64, hdr[16..24], .little);
    const idx_len = std.mem.readInt(u32, hdr[24..28], .little);
    const idx_crc = std.mem.readInt(u32, hdr[28..32], .little);
    if (idx_len > 16 << 20 or idx_off + idx_len > file_len) return error.CorruptKarc;

    const idx_buf = try a.alloc(u8, idx_len);
    defer a.free(idx_buf);
    if (try f.readPositionalAll(io, idx_buf, idx_off) != idx_len) return error.CorruptKarc;
    if (std.hash.Crc32.hash(idx_buf) != idx_crc) return error.CorruptKarc;

    const parsed_idx = try std.json.parseFromSlice([]const FrameIndexEntry, a, idx_buf, .{ .ignore_unknown_fields = true });
    defer parsed_idx.deinit();

    var results: std.ArrayList([]u8) = .empty;
    errdefer {
        for (results.items) |it| a.free(it);
        results.deinit(a);
    }

    const frames = parsed_idx.value;
    const reverse = after_seq <= 0 and max_entries > 0;
    var guaranteed_count: usize = 0;
    var step: usize = 0;
    while (step < frames.len) : (step += 1) {
        const fi = if (reverse) frames.len - 1 - step else step;
        const fe = frames[fi];
        if (fe.max_seq <= after_seq or fe.min_seq >= before_seq) continue;
        if (fe.comp_len > 32 << 20 or fe.offset + fe.comp_len > file_len) return error.CorruptKarc;

        const comp_buf = try a.alloc(u8, fe.comp_len);
        defer a.free(comp_buf);
        if (try f.readPositionalAll(io, comp_buf, fe.offset) != fe.comp_len) return error.CorruptKarc;
        const raw = if (fe.codec == codec_zstd)
            try c_libs.zstd.decompressAlloc(a, comp_buf, 16 << 20)
        else
            try a.dupe(u8, comp_buf);
        defer a.free(raw);
        if (std.hash.Crc32.hash(raw) != fe.crc32) return error.CorruptKarc;

        var frame_lines: usize = 0;
        var lines = std.mem.splitScalar(u8, raw, '\n');
        while (lines.next()) |line| {
            const trimmed = std.mem.trim(u8, line, " \r\t");
            if (trimmed.len == 0) continue;
            try results.append(a, try a.dupe(u8, trimmed));
            frame_lines += 1;
        }
        // Only count frames strictly interior to (after_seq, before_seq) toward early stop
        // so boundary frames with out-of-range rows never truncate the requested page.
        if (fe.min_seq > after_seq and fe.max_seq < before_seq) {
            guaranteed_count += frame_lines;
        }
        if (max_entries > 0 and guaranteed_count >= max_entries) break;
    }
    return results;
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

    var seeked = try readRangeFromFileAlloc(a, full, 0, 100, 2);
    defer {
        for (seeked.items) |it| a.free(it);
        seeked.deinit(a);
    }
    try std.testing.expectEqual(@as(usize, 3), seeked.items.len);
    try std.testing.expectEqualStrings(entries[2], seeked.items[2]);
}
