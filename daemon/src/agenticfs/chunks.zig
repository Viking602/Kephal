//! Content-defined splitting for repeatedly edited large blobs. Every chunk
//! is an independent Zstd frame. No revision chains or source paths are
//! needed to read an old manifest after the policy is turned off.
const std = @import("std");
const fs = @import("path.zig");
const Db = @import("db.zig");
const Str = []const u8;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const threshold = 128 << 10;
const minimum = 8 << 10;
const target = 16 << 10;
pub const maximum = 32 << 10;
const magic = "KFC1";
const header = 8;
const stride = 34; // little-endian u16 length, then the 32-byte content ID
pub const Ids = std.StringHashMapUnmanaged(void);

/// A highly repetitive file can cost fewer bytes as one frame than even
/// the manifest and one extra record. Preserve those whole-file wins.
pub fn worthwhile(length: usize, compressed: usize) bool {
    return compressed > 1024 + header + stride * ((length + target - 1) / target);
}

const gear = blk: {
    @setEvalBranchQuota(30_000);
    var table: [256]u32 = undefined;
    for (&table, 0..) |*word, i| word.* = std.hash.int(@as(u32, @intCast(i)) + 1);
    break :blk table;
};

/// Locate the next boundary by content. After the minimum size a cut
/// is expected every 8 KiB. Only the low bits affect boundary decisions,
/// so local insertions do not permanently shift later boundaries.
fn cut(bytes: Str) usize {
    const n = @min(bytes.len, maximum);
    if (n <= minimum) return n;
    var rolling: u32 = 0;
    for (bytes[minimum - 32 .. n], minimum - 32..) |byte, i| {
        rolling = (rolling << 1) +% gear[byte];
        if (i + 1 >= minimum and rolling & ((target - minimum) - 1) == 0) return i + 1;
    }
    return n;
}

pub fn encode(db: Db, raw: Str) anyerror!Str {
    var result: std.ArrayList(u8) = .empty;
    defer result.deinit(db.a);
    const prefix = try result.addManyAsSlice(db.a, header);
    @memcpy(prefix[0..4], magic);
    std.mem.writeInt(u32, prefix[4..8], @intCast(raw.len), .little);
    var remaining = raw;
    while (remaining.len > 0) {
        const n = cut(remaining);
        const id = try db.intern("chunk", remaining[0..n]);
        defer db.a.free(id);
        const entry = try result.addManyAsSlice(db.a, stride);
        std.mem.writeInt(u16, entry[0..2], @intCast(n), .little);
        _ = try std.fmt.hexToBytes(entry[2..], id);
        remaining = remaining[n..];
    }
    return result.toOwnedSlice(db.a);
}

/// A GC walk streams exactly the same length and integrity checks as a
/// read. Never sweep if a corrupt manifest could hide a live reference.
pub fn decode(db: Db, id: Str, manifest: Str, live: ?*Ids) anyerror!Str {
    if (manifest.len <= header or (manifest.len - header) % stride != 0 or !fs.eq(manifest[0..4], magic))
        return error.CorruptAgenticObject;
    const total: usize = std.mem.readInt(u32, manifest[4..8], .little);
    if (total < threshold or total > Db.object_limit or (manifest.len - header) / stride > (total + minimum - 1) / minimum)
        return error.CorruptAgenticObject;
    const output = try db.a.alloc(u8, if (live == null) total else 0);
    errdefer db.a.free(output);
    const tmp = db.withAllocator(std.heap.smp_allocator);
    var hash = Sha256.init(.{});
    var index: usize = 0;
    var entries = manifest[header..];
    while (entries.len > 0) : (entries = entries[stride..]) {
        const n: usize = std.mem.readInt(u16, entries[0..2], .little);
        if (n == 0 or n > maximum or n > total - index or (n < minimum and entries.len > stride))
            return error.CorruptAgenticObject;
        const key = std.fmt.bytesToHex(entries[2..stride].*, .lower);
        const chunk = try tmp.object("chunk", &key);
        defer tmp.a.free(chunk);
        if (chunk.len != n) return error.CorruptAgenticObject;
        hash.update(chunk);
        if (live) |set| {
            if (!set.contains(&key)) try set.put(db.a, try db.a.dupe(u8, &key), {});
        } else @memcpy(output[index..][0..n], chunk);
        index += n;
    }
    if (index != total or !fs.eq(id, &std.fmt.bytesToHex(hash.finalResult(), .lower)))
        return error.CorruptAgenticObject;
    return output;
}
