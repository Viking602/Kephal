//! Seekable `.karc` Zstd session archive format (bit-for-bit compatible with Go `store/archive.go`).
//! Header (32B): "KARC" | version(u16=1) | flags(u16) | frame_count(u32) | reserved(u32) | index_offset(u64) | index_len(u32) | index_crc32(u32)
//! Frames: raw or Zstd-compressed JSON-lines blocks (~256 KiB target per frame) + trailing JSON frame index.
const std = @import("std");
const builtin = @import("builtin");
const zstd = @import("zstd.zig");
const Allocator = std.mem.Allocator;

pub const magic: [4]u8 = .{ 'K', 'A', 'R', 'C' };
pub const version: u16 = 1;
pub const header_size: usize = 32;
pub const codec_raw: u8 = 0;
pub const codec_zstd: u8 = 1;
pub const target_frame_raw: usize = 256 << 10;

// macOS ships an accelerated IEEE CRC-32 in libz. Keep the same checksum
// on every host and for buffers that do not fit the zlib uInt interface.
pub fn archiveCrc(bytes: []const u8) u32 {
    if (builtin.os.tag == .macos and bytes.len <= std.math.maxInt(c_uint)) {
        const z = struct {
            extern "c" fn crc32(seed: c_ulong, data: [*]const u8, len: c_uint) c_ulong;
        };
        return @truncate(z.crc32(0, bytes.ptr, @intCast(bytes.len)));
    }
    if (Fold.enabled and !@inComptime() and bytes.len >= 128 and Fold.supported()) return ~Fold.run(bytes);
    return ~finish(bytes, 0xffffffff);
}

// Reduce four independent 128-bit blocks at a time. The reflected CRC
// of one followed by N zero bits is the carry-less multiplier for N
// positions. Generate it with the same IEEE polynomial as the table.
// Generic release builds also run on older machines. Check the host
// before using the same accelerated path as a native build.
const Fold = struct {
    const Block = @Vector(2, u64);
    const enabled = builtin.zig_backend == .stage2_llvm and builtin.cpu.arch == .x86_64;
    const Support = enum(u8) { unknown, portable, accelerated };
    var host: std.atomic.Value(Support) = .init(.unknown);

    fn supported() bool {
        if (builtin.cpu.has(.x86, .pclmul)) return true;
        const cached = host.load(.monotonic);
        if (cached != .unknown) return cached == .accelerated;
        // CPUID.01H:ECX[1] reports PCLMULQDQ. Legacy XMM instructions
        // require no AVX state. Every x86-64 processor has CPUID leaf 1.
        var eax: u32 = undefined;
        var ebx: u32 = undefined;
        var ecx: u32 = undefined;
        var edx: u32 = undefined;
        asm volatile ("cpuid"
            : [_] "={eax}" (eax),
              [_] "={ebx}" (ebx),
              [_] "={ecx}" (ecx),
              [_] "={edx}" (edx),
            : [_] "{eax}" (@as(u32, 1)),
              [_] "{ecx}" (@as(u32, 0)),
        );
        const ok = ecx & 2 != 0;
        host.store(if (ok) .accelerated else .portable, .monotonic);
        return ok;
    }

    inline fn mul(a: Block, b: Block, comptime select: u8) Block {
        return asm ("pclmulqdq $" ++ (if (select == 0) "0" else "17") ++ ", %[b], %[v]"
            : [v] "=x" (-> Block),
            : [a] "0" (a),
              [b] "x" (b),
        );
    }

    fn factor(comptime bits: usize) u64 {
        @setEvalBranchQuota(8192);
        var v: u32 = 1;
        for (0..bits) |_| v = (v >> 1) ^ (if (v & 1 != 0) @as(u32, 0xedb88320) else 0);
        return v;
    }

    inline fn combine(comptime bits: usize, a: Block, b: Block) Block {
        const k: Block = comptime .{ factor(bits), factor(bits - 64) };
        return b ^ mul(a, k, 0x00) ^ mul(a, k, 0x11);
    }

    inline fn load(bytes: []const u8, offset: usize) Block {
        const ptr: *align(1) const Block = @ptrCast(bytes[offset..][0..16]);
        return ptr.*;
    }

    fn run(bytes: []const u8) u32 {
        var blocks: [4]Block = undefined;
        inline for (0..4) |i| blocks[i] = load(bytes, 16 * i);
        blocks[0][0] ^= 0xffffffff;
        var rest = bytes[64..];
        while (rest.len >= 64) : (rest = rest[64..]) {
            inline for (0..4) |i| blocks[i] = combine(512, blocks[i], load(rest, 16 * i));
        }
        // Rejoin the staggered blocks, then reduce the last 16 bytes
        // and the short tail with the portable checksum.
        var merged = blocks[0];
        inline for (blocks[1..]) |other| merged = combine(128, merged, other);
        const last: [16]u8 = @bitCast(merged);
        return finish(rest, finish(&last, 0));
    }
};

fn finish(bytes: []const u8, seed: u32) u32 {
    // Eight independent table lookups per step remove the byte-at-a-time
    // dependency chain on platforms without a system zlib.
    var remaining = bytes;
    var crc: u32 = seed;
    while (remaining.len >= 8) : (remaining = remaining[8..]) {
        const word = std.mem.readInt(u64, remaining[0..8], .little) ^ crc;
        var next: u32 = 0;
        inline for (0..8) |i| next ^= crc_tables[7 - i][@as(u8, @truncate(word >> (8 * i)))];
        crc = next;
    }
    for (remaining) |b| crc = crc_tables[0][@as(u8, @truncate(crc ^ b))] ^ (crc >> 8);
    return crc;
}

const crc_tables: [8][256]u32 = blk: {
    @setEvalBranchQuota(50000);
    var tables: [8][256]u32 = undefined;
    for (0..256) |byte| {
        var v: u32 = byte;
        for (0..8) |i| {
            for (0..8) |_| v = (v >> 1) ^ (if (v & 1 != 0) @as(u32, 0xedb88320) else 0);
            tables[i][byte] = v;
        }
    }
    break :blk tables;
};

test "archive CRC agrees with the portable reference across unaligned blocks and tails" {
    var sample: [8192]u8 = undefined;
    var random = std.Random.DefaultPrng.init(57219);
    random.random().bytes(&sample);
    for (0..64) |start| {
        for ([_]usize{ 0, 1, 7, 8, 16, 63, 64, 127, 128, 129, 191, 192, 521, 4096 + start }) |len| {
            const data = sample[start..][0..len];
            const expected = std.hash.Crc32.hash(data);
            try std.testing.expectEqual(expected, ~finish(data, 0xffffffff));
            try std.testing.expectEqual(expected, archiveCrc(data));
        }
    }
}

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

/// The budget is for eager IPC transfers only. Disk archives may be larger.
pub const max_history_bytes = 18 << 20;
pub const max_history_raw = 512 << 20;
pub const max_history_frame = 4 << 20;
/// Limit the *decoded* live tail and each historical viewport independently.
/// A single larger row must still be reachable and is never truncated.
pub const window_bytes = 2 << 20;

/// Read just the top-level sequence. Text, nested tool arguments and JSON
/// escaped into output fields must never participate in the index.
pub fn entrySeq(a: Allocator, line: []const u8) !i64 {
    var scanner = @import("timeline_json.zig").Source.init(a, line);
    defer scanner.deinit();
    if (try scanner.next() != .object_begin) return error.InvalidHistoryEntry;
    while (try scanner.peekNextTokenType() != .object_end) {
        const key = try scanner.next();
        if (key != .string) return error.InvalidHistoryEntry;
        if (std.mem.eql(u8, key.string, "Seq")) {
            const value = try scanner.next();
            if (value != .number) return error.InvalidHistoryEntry;
            return std.fmt.parseInt(i64, value.number, 10);
        }
        try scanner.skipValue();
    }
    return error.InvalidHistoryEntry;
}

pub fn parseIndex(a: Allocator, karc_bytes: []const u8) !std.json.Parsed([]const FrameIndexEntry) {
    if (karc_bytes.len < header_size or !std.mem.eql(u8, karc_bytes[0..4], &magic)) return error.InvalidKarc;
    const ver = std.mem.readInt(u16, karc_bytes[4..6], .little);
    if (ver != version) return error.UnsupportedKarcVersion;
    const idx_off = std.math.cast(usize, std.mem.readInt(u64, karc_bytes[16..24], .little)) orelse return error.CorruptKarc;
    const idx_len: usize = std.mem.readInt(u32, karc_bytes[24..28], .little);
    const idx_crc = std.mem.readInt(u32, karc_bytes[28..32], .little);
    if (idx_off > karc_bytes.len or idx_len > karc_bytes.len - idx_off) return error.CorruptKarc;
    const idx_slice = karc_bytes[idx_off..][0..idx_len];
    if (archiveCrc(idx_slice) != idx_crc) return error.CorruptKarc;

    const parsed = try @import("timeline_json.zig").parse([]const FrameIndexEntry, a, idx_slice, .{ .ignore_unknown_fields = true });
    errdefer parsed.deinit();
    if (parsed.value.len != std.mem.readInt(u32, karc_bytes[8..12], .little)) return error.CorruptKarc;
    for (parsed.value) |fe| {
        if (fe.offset < header_size or fe.offset > idx_off or fe.comp_len > idx_off - fe.offset) return error.CorruptKarc;
        if (fe.codec != codec_raw and fe.codec != codec_zstd) return error.CorruptKarc;
    }
    return parsed;
}

/// Decode one indexed block. Check the length before allocating any output.
pub fn readFrame(a: Allocator, bytes: []const u8, fe: FrameIndexEntry, limit: usize) ![]u8 {
    const offset = std.math.cast(usize, fe.offset) orelse return error.CorruptKarc;
    if (offset > bytes.len or fe.comp_len > bytes.len - offset or fe.raw_len > limit) return error.CorruptKarc;
    const payload = bytes[offset..][0..fe.comp_len];
    const raw = switch (fe.codec) {
        codec_raw => if (payload.len == fe.raw_len) try a.dupe(u8, payload) else return error.CorruptKarc,
        codec_zstd => try zstd.decompressAlloc(a, payload, fe.raw_len),
        else => return error.CorruptKarc,
    };
    errdefer a.free(raw);
    if (raw.len != fe.raw_len or archiveCrc(raw) != fe.crc32) return error.CorruptKarc;
    return raw;
}
