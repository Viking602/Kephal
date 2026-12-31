//! Unified Kephal IPC framing:
//! - v1 (legacy compatibility): 4-byte big-endian payload length + UTF-8 JSON Request/Response.
//! - v2 (persistent multiplexed): 16-byte fixed binary header starting with magic 'KP',
//!   eliminating outer JSON Request/Response envelopes, redundant scanning, and per-request sockets.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const v1_version: u8 = 1;
pub const v2_version: u8 = 2;
pub const v2_magic: [2]u8 = .{ 'K', 'P' };
pub const header_size: usize = 16;
pub const max_frame: usize = 256 << 20;
pub const shm_threshold: usize = 256 << 10; // >256 KiB eligible for SHM_REF zero-copy path

pub const ProtocolVersion = enum(u8) {
    v1 = 1,
    v2 = 2,
};

pub const Kind = enum(u8) {
    req = 1,
    res_ok = 2,
    res_err = 3,
    push_delta = 4,
    stream_data = 5,
    cancel = 6,
    shm_ack = 7,
    ping = 8,
    pong = 9,
};

pub const Codec = enum(u8) {
    json = 0,
    raw_segments = 1,
    bin_struct = 2,
    shm_ref = 3,
    raw_bytes = 4,
};

pub const Flags = bitpack struct(u8) {
    end_stream: bool = false,
    compressed_zstd: bool = false,
    resync_required: bool = false,
    _reserved: u5 = 0,
};

/// Domain bitmask for 6-domain Snapshot SegmentCache + Timeline delta notifications.
pub const DomainMask = bitpack struct(u16) {
    projects: bool = false,
    threads: bool = false,
    runs: bool = false,
    approvals: bool = false,
    tasks: bool = false,
    browser: bool = false,
    timeline: bool = false,
    extra_timelines: bool = false,
    _reserved: u8 = 0,

    pub const all_static: DomainMask = .{
        .projects = true,
        .threads = true,
        .runs = true,
        .approvals = true,
        .tasks = true,
        .browser = true,
    };

    pub fn toInt(self: DomainMask) u16 {
        return @bitCast(self);
    }
    pub fn fromInt(bits: u16) DomainMask {
        return @bitCast(bits);
    }
};

pub const DomainId = enum(u8) {
    projects = 0,
    threads = 1,
    runs = 2,
    approvals = 3,
    tasks = 4,
    browser = 5,
    timeline = 6,
    extra_timelines = 7,
};

/// Fixed 16-byte wire header for IPC v2.
/// Layout (little-endian integers):
///   [0..2]   magic 'K','P'
///   [2]      version (2)
///   [3]      kind
///   [4]      codec
///   [5]      flags
///   [6..8]   reserved (u16 = 0)
///   [8..12]  stream_id (u32)
///   [12..16] body_len (u32)
pub const Header = struct {
    version: u8 = v2_version,
    kind: Kind,
    codec: Codec = .json,
    flags: Flags = .{},
    stream_id: u32,
    body_len: u32,

    pub fn encode(self: Header) [header_size]u8 {
        var buf: [header_size]u8 = undefined;
        buf[0] = v2_magic[0];
        buf[1] = v2_magic[1];
        buf[2] = self.version;
        buf[3] = @backingInt(self.kind);
        buf[4] = @backingInt(self.codec);
        buf[5] = @bitCast(self.flags);
        std.mem.writeInt(u16, buf[6..8], 0, .little);
        std.mem.writeInt(u32, buf[8..12], self.stream_id, .little);
        std.mem.writeInt(u32, buf[12..16], self.body_len, .little);
        return buf;
    }

    pub fn decode(bytes: *const [header_size]u8) !Header {
        if (bytes[0] != v2_magic[0] or bytes[1] != v2_magic[1]) return error.InvalidMagic;
        if (bytes[2] != v2_version) return error.UnsupportedVersion;
        const kind = std.enums.fromInt(Kind, bytes[3]) orelse return error.InvalidFrameKind;
        const codec = std.enums.fromInt(Codec, bytes[4]) orelse return error.InvalidCodec;
        const body_len = std.mem.readInt(u32, bytes[12..16], .little);
        if (body_len > max_frame) return error.InvalidFrameSize;
        return .{
            .version = bytes[2],
            .kind = kind,
            .codec = codec,
            .flags = @bitCast(bytes[5]),
            .stream_id = std.mem.readInt(u32, bytes[8..12], .little),
            .body_len = body_len,
        };
    }
};

/// Inspect the first 4 bytes of a connection to automatically distinguish v1 vs v2.
/// In v1, maxFrame is 256 MiB (0x1000_0000), so bytes[0] <= 0x10; 'K' is 0x4B,
/// making v1 vs v2 100% unambiguous with zero extra handshake RTT!
pub fn sniffProtocol(first4: *const [4]u8) !ProtocolVersion {
    if (first4[0] == v2_magic[0] and first4[1] == v2_magic[1] and first4[2] == v2_version) {
        return .v2;
    }
    _ = try decodeV1Length(first4);
    return .v1;
}

pub fn decodeV1Length(first4: *const [4]u8) !usize {
    const n = std.mem.readInt(u32, first4, .big);
    if (n == 0 or n > max_frame) return error.InvalidFrameSize;
    return n;
}

pub fn encodeV1Length(len: usize) ![4]u8 {
    if (len == 0 or len > max_frame) return error.InvalidFrameSize;
    var out: [4]u8 = undefined;
    std.mem.writeInt(u32, &out, @intCast(len), .big);
    return out;
}

/// Binary v2 request body (no outer JSON wrapper):
///   [method_len:u16][cmd_id_len:u16][timeout_ms:u32][method][cmd_id][params_bytes]
pub const V2Request = struct {
    method: []const u8,
    command_id: []const u8 = "",
    timeout_ms: u32 = 45_000,
    params: []const u8 = "",

    pub fn encodeAlloc(self: V2Request, a: Allocator) ![]u8 {
        if (self.method.len > std.math.maxInt(u16) or self.command_id.len > std.math.maxInt(u16)) {
            return error.InvalidFrameSize;
        }
        const total = 8 + self.method.len + self.command_id.len + self.params.len;
        const buf = try a.alloc(u8, total);
        std.mem.writeInt(u16, buf[0..2], @intCast(self.method.len), .little);
        std.mem.writeInt(u16, buf[2..4], @intCast(self.command_id.len), .little);
        std.mem.writeInt(u32, buf[4..8], self.timeout_ms, .little);
        var pos: usize = 8;
        @memcpy(buf[pos..][0..self.method.len], self.method);
        pos += self.method.len;
        @memcpy(buf[pos..][0..self.command_id.len], self.command_id);
        pos += self.command_id.len;
        @memcpy(buf[pos..][0..self.params.len], self.params);
        return buf;
    }

    pub fn decode(body: []const u8) !V2Request {
        if (body.len < 8) return error.TruncatedFrame;
        const m_len = std.mem.readInt(u16, body[0..2], .little);
        const c_len = std.mem.readInt(u16, body[2..4], .little);
        const timeout_ms = std.mem.readInt(u32, body[4..8], .little);
        const meta_end: usize = 8 + @as(usize, m_len) + @as(usize, c_len);
        if (meta_end > body.len) return error.TruncatedFrame;
        return .{
            .method = body[8..][0..m_len],
            .command_id = body[meta_end - c_len .. meta_end],
            .timeout_ms = timeout_ms,
            .params = body[meta_end..],
        };
    }
};

/// Binary v2 error body:
///   [code_len:u16][msg_len:u32][code][msg]
/// followed, only when `detail` is not empty, by
///   [detail_len:u32][detail]
/// A decoder that only knows the first part ignores the tail, so the tail is backward
/// compatible. `detail` is a short human-readable text (for example the gh stderr line).
pub const V2Error = struct {
    code: []const u8,
    message: []const u8,
    detail: []const u8 = "",

    pub fn encodeAlloc(self: V2Error, a: Allocator) ![]u8 {
        if (self.code.len > std.math.maxInt(u16) or self.message.len > std.math.maxInt(u32)) {
            return error.InvalidFrameSize;
        }
        if (self.detail.len > std.math.maxInt(u32)) return error.InvalidFrameSize;
        const head = 6 + self.code.len + self.message.len;
        const tail: usize = if (self.detail.len > 0) 4 + self.detail.len else 0;
        const buf = try a.alloc(u8, head + tail);
        std.mem.writeInt(u16, buf[0..2], @intCast(self.code.len), .little);
        std.mem.writeInt(u32, buf[2..6], @intCast(self.message.len), .little);
        @memcpy(buf[6..][0..self.code.len], self.code);
        @memcpy(buf[6 + self.code.len ..][0..self.message.len], self.message);
        if (tail > 0) {
            std.mem.writeInt(u32, buf[head..][0..4], @intCast(self.detail.len), .little);
            @memcpy(buf[head + 4 ..][0..self.detail.len], self.detail);
        }
        return buf;
    }

    pub fn decode(body: []const u8) !V2Error {
        if (body.len < 6) return error.TruncatedFrame;
        const c_len = std.mem.readInt(u16, body[0..2], .little);
        const m_len = std.mem.readInt(u32, body[2..6], .little);
        const head = 6 + @as(usize, c_len) + @as(usize, m_len);
        if (head > body.len) return error.TruncatedFrame;
        var detail: []const u8 = "";
        if (body.len > head) {
            if (body.len - head < 4) return error.TruncatedFrame;
            const d_len = std.mem.readInt(u32, body[head..][0..4], .little);
            if (head + 4 + @as(usize, d_len) > body.len) return error.TruncatedFrame;
            detail = body[head + 4 ..][0..d_len];
        }
        return .{
            .code = body[6..][0..c_len],
            .message = body[head - m_len .. head],
            .detail = detail,
        };
    }
};

/// Fixed 32-byte zero-copy shared-memory payload reference (`Codec.shm_ref`).
pub const ShmRef = struct {
    pool_id: u64,
    slot_id: u32,
    inner_codec: Codec,
    flags: Flags = .{},
    offset: u32 = 0,
    len: u32,
    rev: u64 = 0,

    pub const wire_size: usize = 32;

    pub fn encode(self: ShmRef) [wire_size]u8 {
        var b: [wire_size]u8 = undefined;
        std.mem.writeInt(u64, b[0..8], self.pool_id, .little);
        std.mem.writeInt(u32, b[8..12], self.slot_id, .little);
        b[12] = @backingInt(self.inner_codec);
        b[13] = @bitCast(self.flags);
        std.mem.writeInt(u16, b[14..16], 0, .little);
        std.mem.writeInt(u32, b[16..20], self.offset, .little);
        std.mem.writeInt(u32, b[20..24], self.len, .little);
        std.mem.writeInt(u64, b[24..32], self.rev, .little);
        return b;
    }

    pub fn decode(body: []const u8) !ShmRef {
        if (body.len < wire_size) return error.TruncatedFrame;
        return .{
            .pool_id = std.mem.readInt(u64, body[0..8], .little),
            .slot_id = std.mem.readInt(u32, body[8..12], .little),
            .inner_codec = std.enums.fromInt(Codec, body[12]) orelse return error.InvalidCodec,
            .flags = @bitCast(body[13]),
            .offset = std.mem.readInt(u32, body[16..20], .little),
            .len = std.mem.readInt(u32, body[20..24], .little),
            .rev = std.mem.readInt(u64, body[24..32], .little),
        };
    }
};

/// Fixed 16-byte SHM acknowledgement (`Kind.shm_ack`).
pub const ShmAck = struct {
    pool_id: u64,
    slot_id: u32,

    pub const wire_size: usize = 16;

    pub fn encode(self: ShmAck) [wire_size]u8 {
        var b: [wire_size]u8 = undefined;
        std.mem.writeInt(u64, b[0..8], self.pool_id, .little);
        std.mem.writeInt(u32, b[8..12], self.slot_id, .little);
        std.mem.writeInt(u32, b[12..16], 0, .little);
        return b;
    }

    pub fn decode(body: []const u8) !ShmAck {
        if (body.len < wire_size) return error.TruncatedFrame;
        return .{
            .pool_id = std.mem.readInt(u64, body[0..8], .little),
            .slot_id = std.mem.readInt(u32, body[8..12], .little),
        };
    }
};

/// 6-Domain Snapshot Segment package (`Codec.raw_segments`):
///   Header (20B): [cutoff_seq:i64][browser_rev:u64][domain_mask:u16][segment_count:u16]
///   Each Segment: [domain_id:u8][seg_flags:u8][rsv:u16][rev:u64][len:u32][raw_bytes...]
pub const SegmentFlags = bitpack struct(u8) {
    delta: bool = false,
    has_older: bool = false,
    _reserved: u6 = 0,
};

pub const Segment = struct {
    domain: DomainId,
    flags: SegmentFlags = .{},
    rev: u64,
    bytes: []const u8,
};

pub const RawSegmentsEncoder = struct {
    buf: std.ArrayList(u8) = .empty,
    mask: DomainMask = .{},
    count: u16 = 0,

    const segment_header = 16;

    pub fn deinit(self: *RawSegmentsEncoder, a: Allocator) void {
        self.buf.deinit(a);
    }

    pub fn begin(self: *RawSegmentsEncoder, a: Allocator, cutoff_seq: i64, browser_rev: u64) !void {
        self.buf.clearRetainingCapacity();
        self.mask = .{};
        self.count = 0;
        try self.buf.resize(a, 20);
        std.mem.writeInt(i64, self.buf.items[0..8], cutoff_seq, .little);
        std.mem.writeInt(u64, self.buf.items[8..16], browser_rev, .little);
        std.mem.writeInt(u16, self.buf.items[16..18], 0, .little);
        std.mem.writeInt(u16, self.buf.items[18..20], 0, .little);
    }

    pub fn addSegment(self: *RawSegmentsEncoder, a: Allocator, seg: Segment) !void {
        return self.appendSegment(a, seg, false);
    }

    fn appendSegment(self: *RawSegmentsEncoder, a: Allocator, seg: Segment, comptime last: bool) !void {
        if (self.count == std.math.maxInt(u16) or seg.bytes.len > std.math.maxInt(u32)) return error.InvalidFrameSize;
        const mark = self.buf.items.len;
        const n = std.math.add(usize, segment_header, seg.bytes.len) catch return error.InvalidFrameSize;
        const total = std.math.add(usize, mark, n) catch return error.InvalidFrameSize;
        if (last) {
            try self.buf.ensureTotalCapacityPrecise(a, total);
        } else try self.buf.ensureTotalCapacity(a, total);
        self.buf.items.len += segment_header;
        self.buf.appendSliceAssumeCapacity(seg.bytes);
        self.commit(mark, seg.domain, seg.rev, seg.flags);
    }

    /// Write a variable-length payload straight into the final frame. The
    /// writer may only append and must return the flags for the finished
    /// segment. A failed write leaves the preceding segments intact.
    pub fn addGenerated(self: *RawSegmentsEncoder, a: Allocator, domain: DomainId, rev: u64, writer: anytype) !void {
        if (self.count == std.math.maxInt(u16)) return error.InvalidFrameSize;
        const mark = self.buf.items.len;
        try self.buf.appendNTimes(a, 0, segment_header);
        errdefer self.buf.items.len = mark;
        const flags = try writer.appendTo(a, &self.buf);
        if (self.buf.items.len - mark - segment_header > std.math.maxInt(u32)) return error.InvalidFrameSize;
        self.commit(mark, domain, rev, flags);
    }

    fn commit(self: *RawSegmentsEncoder, mark: usize, domain: DomainId, rev: u64, flags: SegmentFlags) void {
        const hdr = self.buf.items[mark..][0..segment_header];
        hdr[0] = @backingInt(domain);
        hdr[1] = @bitCast(flags);
        std.mem.writeInt(u16, hdr[2..4], 0, .little);
        std.mem.writeInt(u64, hdr[4..12], rev, .little);
        std.mem.writeInt(u32, hdr[12..16], @intCast(self.buf.items.len - mark - segment_header), .little);
        const bit: u16 = @as(u16, 1) << @intCast(@backingInt(domain));
        self.mask = DomainMask.fromInt(self.mask.toInt() | bit);
        self.count += 1;
    }

    pub fn finish(self: *RawSegmentsEncoder) []const u8 {
        std.mem.writeInt(u16, self.buf.items[16..18], self.mask.toInt(), .little);
        std.mem.writeInt(u16, self.buf.items[18..20], self.count, .little);
        return self.buf.items;
    }

    /// A large last segment can go directly into the caller's final frame.
    /// Like finish(), this requires begin() before the next frame.
    pub fn finishOwned(self: *RawSegmentsEncoder, a: Allocator, last: ?Segment) ![]u8 {
        if (last) |seg| try self.appendSegment(a, seg, true);
        _ = self.finish();
        return self.buf.toOwnedSlice(a);
    }
};

test "owned raw segments match the borrowed wire image and survive encoder reuse" {
    const t = std.testing;
    const a = t.allocator;
    var enc: RawSegmentsEncoder = .{};
    defer enc.deinit(a);
    const first = Segment{ .domain = .projects, .rev = 8, .bytes = "[]" };
    const body: [16384]u8 = @splat('x');
    const last = Segment{ .domain = .timeline, .rev = 42, .flags = .{ .delta = true }, .bytes = &body };
    try enc.begin(a, 42, 9);
    try enc.addSegment(a, first);
    const result = try enc.finishOwned(a, last);
    defer a.free(result);
    try enc.begin(a, 42, 9);
    try enc.addSegment(a, first);
    try enc.addSegment(a, last);
    try t.expectEqualSlices(u8, enc.finish(), result);
    const Writer = struct {
        segment: Segment,
        fail: bool,
        pub fn appendTo(self: @This(), alloc: Allocator, buffer: *std.ArrayList(u8)) !SegmentFlags {
            try buffer.appendSlice(alloc, self.segment.bytes[0..5000]);
            if (self.fail) return error.Aborted;
            try buffer.appendSlice(alloc, self.segment.bytes[5000..]);
            return self.segment.flags;
        }
    };
    try enc.begin(a, 42, 9);
    try enc.addSegment(a, first);
    try t.expectError(error.Aborted, enc.addGenerated(a, .threads, 2, Writer{ .segment = last, .fail = true }));
    try t.expectEqual(1, (try RawSegmentsView.parse(enc.finish())).count);
    try enc.addGenerated(a, last.domain, last.rev, Writer{ .segment = last, .fail = false });
    try t.expectEqualSlices(u8, result, enc.finish());
    try enc.begin(a, 43, 10);
    const empty = try enc.finishOwned(a, null);
    defer a.free(empty);
    try t.expectEqual(0, (try RawSegmentsView.parse(empty)).count);
    try t.expectEqual(2, (try RawSegmentsView.parse(result)).count);
}

pub const RawSegmentsView = struct {
    cutoff_seq: i64,
    browser_rev: u64,
    mask: DomainMask,
    count: u16,
    rest: []const u8,

    pub fn parse(data: []const u8) !RawSegmentsView {
        if (data.len < 20) return error.TruncatedFrame;
        return .{
            .cutoff_seq = std.mem.readInt(i64, data[0..8], .little),
            .browser_rev = std.mem.readInt(u64, data[8..16], .little),
            .mask = DomainMask.fromInt(std.mem.readInt(u16, data[16..18], .little)),
            .count = std.mem.readInt(u16, data[18..20], .little),
            .rest = data[20..],
        };
    }

    pub const Iterator = struct {
        data: []const u8,
        pos: usize = 0,
        remaining: u16,

        pub fn next(self: *Iterator) !?Segment {
            if (self.remaining == 0) return null;
            if (self.pos + 16 > self.data.len) return error.TruncatedFrame;
            const domain = std.enums.fromInt(DomainId, self.data[self.pos]) orelse return error.InvalidCodec;
            const flags: SegmentFlags = @bitCast(self.data[self.pos + 1]);
            const rev = std.mem.readInt(u64, self.data[self.pos + 4 ..][0..8], .little);
            const len = std.mem.readInt(u32, self.data[self.pos + 12 ..][0..4], .little);
            const start = self.pos + 16;
            if (start + len > self.data.len) return error.TruncatedFrame;
            self.pos = start + len;
            self.remaining -= 1;
            return .{
                .domain = domain,
                .flags = flags,
                .rev = rev,
                .bytes = self.data[start..][0..len],
            };
        }
    };

    pub fn iterator(self: RawSegmentsView) Iterator {
        return .{ .data = self.rest, .remaining = self.count };
    }
};

/// Streaming delta push (`Kind.push_delta`, 16-33ms coalesced batches, ~1-4 KiB):
///   [cutoff_seq:i64][dirty_mask:u16][flags:u16][thread_id_len:u16][patch_count:u16]
///   [thread_id]
///   [patch_kind:u8][rsv:u8][rsv:u16][len:u32][raw_bytes...]*
pub const PatchKind = enum(u8) {
    entry_upsert = 1,
    run_upsert = 2,
    approval_upsert = 3,
    thread_upsert = 4,
    event_meta = 5,
};

pub const Patch = struct {
    kind: PatchKind,
    bytes: []const u8,
};

pub const PushDeltaEncoder = struct {
    buf: std.ArrayList(u8) = .empty,
    patch_count: u16 = 0,

    pub fn deinit(self: *PushDeltaEncoder, a: Allocator) void {
        self.buf.deinit(a);
    }

    pub fn begin(self: *PushDeltaEncoder, a: Allocator, cutoff_seq: i64, dirty_mask: DomainMask, thread_id: []const u8) !void {
        if (thread_id.len > std.math.maxInt(u16)) return error.InvalidFrameSize;
        self.buf.clearRetainingCapacity();
        self.patch_count = 0;
        try self.buf.ensureUnusedCapacity(a, 16 + thread_id.len);
        self.buf.resize(a, 16) catch unreachable;
        std.mem.writeInt(i64, self.buf.items[0..8], cutoff_seq, .little);
        std.mem.writeInt(u16, self.buf.items[8..10], dirty_mask.toInt(), .little);
        std.mem.writeInt(u16, self.buf.items[10..12], 0, .little);
        std.mem.writeInt(u16, self.buf.items[12..14], @intCast(thread_id.len), .little);
        std.mem.writeInt(u16, self.buf.items[14..16], 0, .little);
        self.buf.appendSliceAssumeCapacity(thread_id);
    }

    pub fn addPatch(self: *PushDeltaEncoder, a: Allocator, kind: PatchKind, bytes: []const u8) !void {
        if (self.patch_count == std.math.maxInt(u16) or bytes.len > std.math.maxInt(u32)) return error.InvalidFrameSize;
        var hdr: [8]u8 = .{ @backingInt(kind), 0, 0, 0, 0, 0, 0, 0 };
        std.mem.writeInt(u32, hdr[4..8], @intCast(bytes.len), .little);
        try self.buf.ensureUnusedCapacity(a, 8 + bytes.len);
        self.buf.appendSliceAssumeCapacity(&hdr);
        self.buf.appendSliceAssumeCapacity(bytes);
        self.patch_count += 1;
    }

    pub fn finish(self: *PushDeltaEncoder) []const u8 {
        std.mem.writeInt(u16, self.buf.items[14..16], self.patch_count, .little);
        return self.buf.items;
    }
};

pub const PushDeltaView = struct {
    cutoff_seq: i64,
    dirty_mask: DomainMask,
    thread_id: []const u8,
    patch_count: u16,
    patches_raw: []const u8,

    pub fn parse(data: []const u8) !PushDeltaView {
        if (data.len < 16) return error.TruncatedFrame;
        const tid_len = std.mem.readInt(u16, data[12..14], .little);
        if (16 + @as(usize, tid_len) > data.len) return error.TruncatedFrame;
        return .{
            .cutoff_seq = std.mem.readInt(i64, data[0..8], .little),
            .dirty_mask = DomainMask.fromInt(std.mem.readInt(u16, data[8..10], .little)),
            .thread_id = data[16..][0..tid_len],
            .patch_count = std.mem.readInt(u16, data[14..16], .little),
            .patches_raw = data[16..][tid_len..],
        };
    }

    pub const Iterator = struct {
        data: []const u8,
        pos: usize = 0,
        remaining: u16,

        pub fn next(self: *Iterator) !?Patch {
            if (self.remaining == 0) return null;
            if (self.pos + 8 > self.data.len) return error.TruncatedFrame;
            const kind = std.enums.fromInt(PatchKind, self.data[self.pos]) orelse return error.InvalidCodec;
            const len = std.mem.readInt(u32, self.data[self.pos + 4 ..][0..4], .little);
            const start = self.pos + 8;
            if (start + len > self.data.len) return error.TruncatedFrame;
            self.pos = start + len;
            self.remaining -= 1;
            return .{ .kind = kind, .bytes = self.data[start..][0..len] };
        }
    };

    pub fn iterator(self: PushDeltaView) Iterator {
        return .{ .data = self.patches_raw, .remaining = self.patch_count };
    }
};

test "v1 vs v2 automatic sniffing and header roundtrip" {
    const h: Header = .{
        .kind = .req,
        .codec = .raw_segments,
        .flags = .{ .end_stream = true },
        .stream_id = 42,
        .body_len = 1234,
    };
    const encoded = h.encode();
    try std.testing.expectEqual(ProtocolVersion.v2, try sniffProtocol(encoded[0..4]));
    const decoded = try Header.decode(&encoded);
    try std.testing.expectEqual(h, decoded);

    const v1_len = try encodeV1Length(512);
    try std.testing.expectEqual(ProtocolVersion.v1, try sniffProtocol(&v1_len));
    try std.testing.expectEqual(@as(usize, 512), try decodeV1Length(&v1_len));
}

test "v2 request, error, shm_ref, raw_segments, and push_delta roundtrips" {
    const a = std.testing.allocator;

    const req_bytes = try (V2Request{
        .method = "snapshot",
        .command_id = "cmd-1",
        .timeout_ms = 10_000,
        .params = "{\"ThreadID\":\"t1\"}",
    }).encodeAlloc(a);
    defer a.free(req_bytes);
    const req = try V2Request.decode(req_bytes);
    try std.testing.expectEqualStrings("snapshot", req.method);
    try std.testing.expectEqualStrings("cmd-1", req.command_id);
    try std.testing.expectEqual(@as(u32, 10_000), req.timeout_ms);
    try std.testing.expectEqualStrings("{\"ThreadID\":\"t1\"}", req.params);

    const err_bytes = try (V2Error{ .code = "not_found", .message = "missing thread" }).encodeAlloc(a);
    defer a.free(err_bytes);
    const verr = try V2Error.decode(err_bytes);
    try std.testing.expectEqualStrings("not_found", verr.code);
    try std.testing.expectEqualStrings("missing thread", verr.message);

    const ref: ShmRef = .{ .pool_id = 99, .slot_id = 2, .inner_codec = .raw_segments, .offset = 64, .len = 500_000, .rev = 7 };
    const ref_enc = ref.encode();
    try std.testing.expectEqual(ref, try ShmRef.decode(&ref_enc));

    var seg_enc: RawSegmentsEncoder = .{};
    defer seg_enc.deinit(a);
    try seg_enc.begin(a, 105, 3);
    try seg_enc.addSegment(a, .{ .domain = .projects, .rev = 11, .bytes = "[{\"ID\":\"p1\"}]" });
    try seg_enc.addSegment(a, .{ .domain = .timeline, .flags = .{ .delta = true }, .rev = 105, .bytes = "[{\"ID\":\"e1\"}]" });
    const seg_view = try RawSegmentsView.parse(seg_enc.finish());
    try std.testing.expectEqual(@as(i64, 105), seg_view.cutoff_seq);
    try std.testing.expectEqual(@as(u64, 3), seg_view.browser_rev);
    try std.testing.expect(seg_view.mask.projects);
    try std.testing.expect(seg_view.mask.timeline);
    try std.testing.expect(!seg_view.mask.runs);
    var it = seg_view.iterator();
    const s1 = (try it.next()).?;
    try std.testing.expectEqual(DomainId.projects, s1.domain);
    try std.testing.expectEqualStrings("[{\"ID\":\"p1\"}]", s1.bytes);
    const s2 = (try it.next()).?;
    try std.testing.expectEqual(DomainId.timeline, s2.domain);
    try std.testing.expect(s2.flags.delta);
    try std.testing.expectEqual(@as(?Segment, null), try it.next());

    var delta_enc: PushDeltaEncoder = .{};
    defer delta_enc.deinit(a);
    try delta_enc.begin(a, 106, .{ .timeline = true, .runs = true }, "thread-abc");
    try delta_enc.addPatch(a, .entry_upsert, "{\"ID\":\"e2\",\"Seq\":106}");
    const dv = try PushDeltaView.parse(delta_enc.finish());
    try std.testing.expectEqualStrings("thread-abc", dv.thread_id);
    try std.testing.expect(dv.dirty_mask.timeline);
    var pit = dv.iterator();
    const p1 = (try pit.next()).?;
    try std.testing.expectEqual(PatchKind.entry_upsert, p1.kind);
    try std.testing.expectEqualStrings("{\"ID\":\"e2\",\"Seq\":106}", p1.bytes);
    try std.testing.expectEqual(@as(?Patch, null), try pit.next());
}

test "v2 error detail is an optional tail that old decoders ignore" {
    const a = std.testing.allocator;
    // Without a detail the body is the old layout, byte for byte.
    const plain = try (V2Error{ .code = "operation_failed", .message = "GhCommandFailed" }).encodeAlloc(a);
    defer a.free(plain);
    try std.testing.expectEqual(@as(usize, 6 + 16 + 15), plain.len);
    try std.testing.expectEqualStrings("", (try V2Error.decode(plain)).detail);

    const with = try (V2Error{ .code = "operation_failed", .message = "GhCommandFailed", .detail = "HTTP 404: Not Found" }).encodeAlloc(a);
    defer a.free(with);
    const got = try V2Error.decode(with);
    try std.testing.expectEqualStrings("operation_failed", got.code);
    try std.testing.expectEqualStrings("GhCommandFailed", got.message);
    try std.testing.expectEqualStrings("HTTP 404: Not Found", got.detail);
    // An old decoder reads only [code_len][msg_len][code][msg]: the head is unchanged.
    try std.testing.expectEqualSlices(u8, plain, with[0..plain.len]);
    // A cut tail is a truncated frame.
    try std.testing.expectError(error.TruncatedFrame, V2Error.decode(with[0 .. with.len - 1]));
}

test "v2 error rejects a partial detail length prefix" {
    const t = std.testing;
    const encoded = try (V2Error{ .code = "e", .message = "failed", .detail = "more" }).encodeAlloc(t.allocator);
    defer t.allocator.free(encoded);
    const head = encoded.len - 8;
    for (1..4) |n| try t.expectError(error.TruncatedFrame, V2Error.decode(encoded[0 .. head + n]));
}

test "v2 maximum length names leave the following field intact" {
    const t = std.testing;
    const bytes = try t.allocator.alloc(u8, std.math.maxInt(u16));
    defer t.allocator.free(bytes);
    @memset(bytes, 'a');
    const request = try (V2Request{ .method = bytes, .command_id = "cmd" }).encodeAlloc(t.allocator);
    defer t.allocator.free(request);
    try t.expectEqualStrings("cmd", (try V2Request.decode(request)).command_id);
    const failure = try (V2Error{ .code = bytes, .message = "failed" }).encodeAlloc(t.allocator);
    defer t.allocator.free(failure);
    try t.expectEqualStrings("failed", (try V2Error.decode(failure)).message);
    var delta: PushDeltaEncoder = .{};
    defer delta.deinit(t.allocator);
    try delta.begin(t.allocator, 1, .{}, bytes);
    try delta.addPatch(t.allocator, .entry_upsert, "ok");
    var it = (try PushDeltaView.parse(delta.finish())).iterator();
    try t.expectEqualStrings("ok", (try it.next()).?.bytes);
}

test "v2 segment and patch counters cannot overflow or append uncounted data" {
    const t = std.testing;
    var segments: RawSegmentsEncoder = .{};
    defer segments.deinit(t.allocator);
    try segments.begin(t.allocator, 0, 0);
    segments.count = std.math.maxInt(u16);
    try t.expectError(error.InvalidFrameSize, segments.addSegment(t.allocator, .{ .domain = .runs, .rev = 1, .bytes = "" }));
    try t.expectEqual(20, segments.buf.items.len);
    var delta: PushDeltaEncoder = .{};
    defer delta.deinit(t.allocator);
    try delta.begin(t.allocator, 0, .{}, "t");
    delta.patch_count = std.math.maxInt(u16);
    try t.expectError(error.InvalidFrameSize, delta.addPatch(t.allocator, .run_upsert, ""));
    try t.expectEqual(17, delta.buf.items.len);
}
