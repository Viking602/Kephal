//! Binary codec for `shared_detector.bin` (`sdk/go/codec.go`, MIT License, Ikaleio/dubias).
//! Layout: u32 LE header_len, JSON header, zero padding to 4-byte alignment,
//! followed by byte-plane-transposed little-endian float32 values.
const std = @import("std");
const feats = @import("features.zig");
const rerank = @import("rerank.zig");
const Allocator = std.mem.Allocator;

pub const FeatureBank = struct {
    feature_mean: []const f64,
    feature_scale: []const f64,
    nuisance_basis: []const []const f64,
    centroids: []const []const f64,
    environment_centroids: []const []const []const f64,
};

pub const CalibrationBinding = struct {
    base_sha256: []const u8 = "",
    reference_sha256: []const u8 = "",
    model_ids: []const []const u8 = &.{},
};

pub const CalibrationHead = struct {
    schema: []const u8 = "",
    method: []const u8 = "",
    tau: f64 = 0.0,
    rerank_tau: f64 = 0.0,
    transition_tau: f64 = 0.0,
    binding: ?CalibrationBinding = null,
    calibration_run: []const u8 = "",
};

pub const DetectorData = struct {
    arena: std.heap.ArenaAllocator,
    rerank: ?*rerank.Shortlist = null,
    schema: []const u8 = "",
    base_sha256: []const u8 = "",
    source_reference_sha256: []const u8 = "",
    bank_built_at: []const u8 = "",
    model_ids: []const []const u8 = &.{},
    response_counts: []const f64 = &.{},
    calibration_sha256: ?[]const u8 = null,
    calibration: ?CalibrationHead = null,

    head_params: []const feats.MeanScale = &.{},
    full_params: []const feats.MeanScale = &.{},
    lda_weights: []const []const f64 = &.{},
    lda_bias: []const f64 = &.{},
    references: []const []const []const f64 = &.{},
    reference_norms: []const []const f64 = &.{},
    hellinger: FeatureBank = undefined,
    ordered_blocks: FeatureBank = undefined,
    blend_frequency: f64 = 0.0,
    blend_positional: f64 = 0.0,
    positional: feats.PositionalHead = undefined,

    pub fn deinit(self: *DetectorData, parent_a: Allocator) void {
        if (self.rerank) |r| r.deinit();
        self.arena.deinit();
        parent_a.destroy(self);
    }
};

pub const DecodeError = error{
    TruncatedDetector,
    InvalidDetectorHeader,
    FloatReferenceOutOfRange,
    InvalidShortlistReferences,
} || Allocator.Error;

const FloatTable = struct {
    ar: Allocator,
    floats: []const f64,

    fn vec(self: *const FloatTable, val: std.json.Value) DecodeError![]const f64 {
        switch (val) {
            .array => |arr| {
                if (arr.items.len != 0) return error.InvalidDetectorHeader;
                return &.{};
            },
            .object => |obj| {
                const off_v = obj.get("$f32") orelse return error.InvalidDetectorHeader;
                const n_v = obj.get("n") orelse return error.InvalidDetectorHeader;
                const off = jsonUsize(off_v) orelse return error.InvalidDetectorHeader;
                const n = jsonUsize(n_v) orelse return error.InvalidDetectorHeader;
                if (off > self.floats.len or n > self.floats.len - off) return error.FloatReferenceOutOfRange;
                return self.floats[off .. off + n];
            },
            else => return error.InvalidDetectorHeader,
        }
    }

    fn mat(self: *const FloatTable, val: std.json.Value) DecodeError![]const []const f64 {
        if (val != .array) return error.InvalidDetectorHeader;
        const out = try self.ar.alloc([]const f64, val.array.items.len);
        for (val.array.items, 0..) |item, i| out[i] = try self.vec(item);
        return out;
    }

    fn mats(self: *const FloatTable, val: std.json.Value) DecodeError![]const []const []const f64 {
        if (val != .array) return error.InvalidDetectorHeader;
        const out = try self.ar.alloc([]const []const f64, val.array.items.len);
        for (val.array.items, 0..) |item, i| out[i] = try self.mat(item);
        return out;
    }

    fn params(self: *const FloatTable, val: std.json.Value) DecodeError![]const feats.MeanScale {
        if (val != .array) return error.InvalidDetectorHeader;
        const out = try self.ar.alloc(feats.MeanScale, val.array.items.len);
        for (val.array.items, 0..) |item, i| {
            if (item != .object) return error.InvalidDetectorHeader;
            const mv = item.object.get("mean") orelse return error.InvalidDetectorHeader;
            const sv = item.object.get("scale") orelse return error.InvalidDetectorHeader;
            out[i] = .{ .mean = try self.vec(mv), .scale = try self.vec(sv) };
        }
        return out;
    }

    fn bank(self: *const FloatTable, val: std.json.Value) DecodeError!FeatureBank {
        if (val != .object) return error.InvalidDetectorHeader;
        const o = val.object;
        return .{
            .feature_mean = try self.vec(o.get("feature_mean") orelse return error.InvalidDetectorHeader),
            .feature_scale = try self.vec(o.get("feature_scale") orelse return error.InvalidDetectorHeader),
            .nuisance_basis = if (o.get("nuisance_basis")) |nb| (if (nb == .null) &.{} else try self.mat(nb)) else &.{},
            .centroids = try self.mat(o.get("centroids") orelse return error.InvalidDetectorHeader),
            .environment_centroids = if (o.get("environment_centroids")) |ec| (if (ec == .null) &.{} else try self.mats(ec)) else &.{},
        };
    }
};

fn jsonUsize(v: std.json.Value) ?usize {
    return switch (v) {
        .integer => |i| if (i >= 0) @intCast(i) else null,
        .float => |f| if (std.math.isFinite(f) and f >= 0 and @trunc(f) == f) @intFromFloat(f) else null,
        else => null,
    };
}

fn jsonF64(v: ?std.json.Value) f64 {
    const x = v orelse return 0.0;
    return switch (x) {
        .float => |f| f,
        .integer => |i| @floatFromInt(i),
        .number_string => |s| std.fmt.parseFloat(f64, s) catch 0.0,
        else => 0.0,
    };
}

fn jsonStr(obj: std.json.ObjectMap, key: []const u8) []const u8 {
    const v = obj.get(key) orelse return "";
    return if (v == .string) v.string else "";
}

fn jsonOptStr(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

fn jsonStrList(ar: Allocator, val: ?std.json.Value) DecodeError![]const []const u8 {
    const v = val orelse return &.{};
    if (v != .array) return error.InvalidDetectorHeader;
    const out = try ar.alloc([]const u8, v.array.items.len);
    for (v.array.items, 0..) |item, i| {
        if (item != .string) return error.InvalidDetectorHeader;
        out[i] = item.string;
    }
    return out;
}

fn parseCalibration(ar: Allocator, val: ?std.json.Value) DecodeError!?CalibrationHead {
    const v = val orelse return null;
    if (v == .null) return null;
    if (v != .object) return error.InvalidDetectorHeader;
    const o = v.object;
    var binding: ?CalibrationBinding = null;
    if (o.get("binding")) |bv| {
        if (bv == .object) {
            binding = .{
                .base_sha256 = jsonStr(bv.object, "base_sha256"),
                .reference_sha256 = jsonStr(bv.object, "reference_sha256"),
                .model_ids = try jsonStrList(ar, bv.object.get("model_ids")),
            };
        }
    }
    return .{
        .schema = jsonStr(o, "schema"),
        .method = jsonStr(o, "method"),
        .tau = jsonF64(o.get("tau")),
        .rerank_tau = jsonF64(o.get("rerank_tau")),
        .transition_tau = jsonF64(o.get("transition_tau")),
        .binding = binding,
        .calibration_run = jsonStr(o, "calibration_run"),
    };
}

pub fn decodeDetector(parent_a: Allocator, data: []const u8) DecodeError!*DetectorData {
    if (data.len < 4) return error.TruncatedDetector;
    const header_len: usize = std.mem.readInt(u32, data[0..4], .little);
    const end_hdr = std.math.add(usize, 4, header_len) catch return error.TruncatedDetector;
    const start = (end_hdr + 3) / 4 * 4;
    if (start > data.len or (data.len - start) % 4 != 0) return error.TruncatedDetector;

    const d = try parent_a.create(DetectorData);
    errdefer parent_a.destroy(d);
    d.* = .{ .arena = std.heap.ArenaAllocator.init(parent_a) };
    errdefer d.arena.deinit();
    const ar = d.arena.allocator();

    const count = (data.len - start) / 4;
    const planes = data[start..];
    const floats = try ar.alloc(f64, count);
    for (0..count) |i| {
        const bits: u32 = @as(u32, planes[i]) |
            (@as(u32, planes[count + i]) << 8) |
            (@as(u32, planes[2 * count + i]) << 16) |
            (@as(u32, planes[3 * count + i]) << 24);
        floats[i] = @floatCast(@as(f32, @bitCast(bits)));
    }

    const parsed = std.json.parseFromSliceLeaky(std.json.Value, ar, data[4..end_hdr], .{ .allocate = .alloc_always }) catch
        return error.InvalidDetectorHeader;
    if (parsed != .object) return error.InvalidDetectorHeader;
    const root = parsed.object;
    const ft = FloatTable{ .ar = ar, .floats = floats };

    const ranker_v = root.get("ranker") orelse return error.InvalidDetectorHeader;
    if (ranker_v != .object) return error.InvalidDetectorHeader;
    const rk = ranker_v.object;
    const bank_v = rk.get("bank") orelse return error.InvalidDetectorHeader;
    if (bank_v != .object) return error.InvalidDetectorHeader;
    const blend_v = rk.get("blend") orelse return error.InvalidDetectorHeader;
    if (blend_v != .object) return error.InvalidDetectorHeader;
    const pos_v = rk.get("positional") orelse return error.InvalidDetectorHeader;
    if (pos_v != .object) return error.InvalidDetectorHeader;

    d.schema = jsonStr(root, "schema");
    d.base_sha256 = jsonStr(root, "base_sha256");
    d.source_reference_sha256 = jsonStr(root, "source_reference_sha256");
    d.bank_built_at = jsonStr(root, "bank_built_at");
    d.model_ids = try jsonStrList(ar, root.get("model_ids"));
    d.response_counts = try ft.vec(root.get("response_counts") orelse return error.InvalidDetectorHeader);
    d.calibration_sha256 = jsonOptStr(root, "calibration_sha256");
    d.calibration = try parseCalibration(ar, root.get("calibration"));

    d.head_params = try ft.params(rk.get("head_params") orelse return error.InvalidDetectorHeader);
    d.full_params = try ft.params(rk.get("full_params") orelse return error.InvalidDetectorHeader);
    d.lda_weights = try ft.mat(rk.get("lda_weights") orelse return error.InvalidDetectorHeader);
    d.lda_bias = try ft.vec(rk.get("lda_bias") orelse return error.InvalidDetectorHeader);
    d.references = try ft.mats(rk.get("references") orelse return error.InvalidDetectorHeader);
    d.hellinger = try ft.bank(bank_v.object.get("hellinger") orelse return error.InvalidDetectorHeader);
    d.ordered_blocks = try ft.bank(bank_v.object.get("ordered_blocks") orelse return error.InvalidDetectorHeader);
    d.blend_frequency = jsonF64(blend_v.object.get("frequency"));
    d.blend_positional = jsonF64(blend_v.object.get("positional"));
    d.positional = .{
        .params = try ft.params(pos_v.object.get("params") orelse return error.InvalidDetectorHeader),
        .weights = try ft.mat(pos_v.object.get("weights") orelse return error.InvalidDetectorHeader),
        .bias = try ft.vec(pos_v.object.get("bias") orelse return error.InvalidDetectorHeader),
    };

    if (root.get("rerank")) |rr_v| {
        if (rr_v != .null) {
            const rr_mat = try ft.mat(rr_v);
            if (rr_mat.len != d.model_ids.len) return error.InvalidShortlistReferences;
            const rr_ver = if (root.get("rerank_version")) |vv| (jsonUsize(vv) orelse 0) else 0;
            const transitions = rr_ver == 2;
            d.rerank = try rerank.Shortlist.init(parent_a, rr_mat, transitions);
            if (d.calibration) |*cal| {
                cal.tau = if (transitions) cal.transition_tau else cal.rerank_tau;
            }
        }
    }

    const norms = try ar.alloc([]const f64, d.references.len);
    for (d.references, 0..) |rows, m| {
        const row_norms = try ar.alloc(f64, rows.len);
        for (rows, 0..) |row, i| row_norms[i] = feats.dot(row, row);
        norms[m] = row_norms;
    }
    d.reference_norms = norms;
    return d;
}
