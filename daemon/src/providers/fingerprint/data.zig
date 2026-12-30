//! Reference bank downloader, verifier, and stale-while-revalidate cache (`sdk/go/data.go`).
//! MIT License, Ikaleio/dubias.
const std = @import("std");
const shared = @import("shared");
const http = @import("../../net/http.zig");
const types = @import("types.zig");
const codec = @import("codec.zig");
const Allocator = std.mem.Allocator;

pub const default_data_urls = [_][]const u8{
    "https://lm.ikale.io/data/",
    "https://cdn.jsdmirror.com/npm/lmfpd-data@latest/",
};

pub const data_schema = "lmfpd-data-v1";
pub const detector_schema = "shared-detector-v2";
pub const detector_file = "shared_detector.bin";
pub const user_agent = "kephal-lmfpd/1.0";
pub const default_ttl_ms: i64 = 24 * 60 * 60 * 1000;
const max_bundle_bytes: usize = 4 * 1024 * 1024;
const max_detector_bytes: usize = 64 * 1024 * 1024;
const max_compressed_bytes: usize = 32 * 1024 * 1024;

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

pub const Detector = struct {
    parent_a: Allocator,
    refs: std.atomic.Value(usize) = .init(1),
    arena: std.heap.ArenaAllocator,
    bank: types.Bank,
    data: *codec.DetectorData,
    version_sha256: []const u8 = "",

    pub fn retain(self: *Detector) *Detector {
        _ = self.refs.fetchAdd(1, .monotonic);
        return self;
    }

    pub fn deinit(self: *Detector) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        self.data.deinit(self.parent_a);
        self.arena.deinit();
        self.parent_a.destroy(self);
    }

    pub fn builtAt(self: *const Detector) []const u8 {
        return self.bank.built_at;
    }

    pub fn modelCount(self: *const Detector) usize {
        return self.bank.models.len;
    }
};

pub const ProgressCallback = struct {
    ctx: *anyopaque,
    on_progress: *const fn (ctx: *anyopaque, progress: types.DownloadProgress) void,
};

pub const LoadOptions = struct {
    sources: []const []const u8 = &.{},
    cache_path: []const u8 = "",
    data_dir: []const u8 = "",
    ttl_ms: i64 = default_ttl_ms,
    cancel: ?*const std.atomic.Value(bool) = null,
    progress: ?ProgressCallback = null,
    /// When false, skips spawning background SWR refresh (useful for deterministic tests).
    allow_background_refresh: bool = true,
};

const ParsedBundle = struct {
    bank: types.Bank,
    schema: []const u8,
    detector_schema: []const u8,
    parts: []const []const u8,
    sha256: []const u8,
    compressed_bytes: u64,
};

fn parseBankFromObject(ar: Allocator, obj: std.json.ObjectMap) !types.Bank {
    const built_at = if (obj.get("built_at")) |v| (if (v == .string) v.string else "") else "";
    const models_v = obj.get("models") orelse return error.InvalidBank;
    if (models_v != .array) return error.InvalidBank;
    const models = try ar.alloc(types.BankModel, models_v.array.items.len);
    for (models_v.array.items, 0..) |item, i| {
        if (item != .object) return error.InvalidBank;
        const mo = item.object;
        const rc: f64 = if (mo.get("response_count")) |rv| switch (rv) {
            .float => |f| f,
            .integer => |n| @floatFromInt(n),
            else => 0.0,
        } else 0.0;
        models[i] = .{
            .id = if (mo.get("id")) |v| (if (v == .string) v.string else "") else "",
            .display_name = if (mo.get("display_name")) |v| (if (v == .string) v.string else "") else "",
            .family = if (mo.get("family")) |v| (if (v == .string) v.string else "") else "",
            .family_name = if (mo.get("family_name")) |v| (if (v == .string) v.string else "") else "",
            .response_count = rc,
        };
    }
    return .{ .built_at = built_at, .models = models };
}

fn parseBundleLeaky(ar: Allocator, raw: []const u8) !ParsedBundle {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, ar, raw, .{ .allocate = .alloc_always }) catch return error.InvalidBundle;
    if (parsed != .object) return error.InvalidBundle;
    const root = parsed.object;
    const bank = try parseBankFromObject(ar, root);
    const schema = if (root.get("schema")) |v| (if (v == .string) v.string else "") else "";
    const det_schema = if (root.get("detector_schema")) |v| (if (v == .string) v.string else "") else "";
    const files_v = root.get("files") orelse return error.MissingDetectorEntry;
    if (files_v != .object) return error.MissingDetectorEntry;
    const det_v = files_v.object.get(detector_file) orelse return error.MissingDetectorEntry;
    if (det_v != .object) return error.MissingDetectorEntry;
    const parts_v = det_v.object.get("parts") orelse return error.MissingDetectorEntry;
    if (parts_v != .array) return error.MissingDetectorEntry;
    const parts = try ar.alloc([]const u8, parts_v.array.items.len);
    for (parts_v.array.items, 0..) |pv, i| {
        if (pv != .string) return error.InvalidBundle;
        parts[i] = pv.string;
    }
    const sha256 = if (det_v.object.get("sha256")) |v| (if (v == .string) v.string else "") else "";
    const bytes: u64 = if (det_v.object.get("bytes")) |v| switch (v) {
        .integer => |n| if (n > 0) @intCast(n) else 0,
        else => 0,
    } else 0;
    return .{
        .bank = bank,
        .schema = schema,
        .detector_schema = det_schema,
        .parts = parts,
        .sha256 = sha256,
        .compressed_bytes = bytes,
    };
}

fn validateDetectorMatchesBank(bank: types.Bank, det: *const codec.DetectorData) bool {
    if (!std.mem.eql(u8, det.schema, detector_schema)) return false;
    if (!std.mem.eql(u8, bank.built_at, det.bank_built_at)) return false;
    if (bank.models.len != det.model_ids.len or det.response_counts.len != det.model_ids.len) return false;
    for (bank.models, 0..) |m, i| {
        if (!std.mem.eql(u8, m.id, det.model_ids[i])) return false;
        if (m.response_count != det.response_counts[i]) return false;
    }
    return true;
}

fn buildDetector(parent_a: Allocator, bank_json: []const u8, det_bytes: []const u8, version_sha256: []const u8) !*Detector {
    const det = try codec.decodeDetector(parent_a, det_bytes);
    errdefer det.deinit(parent_a);

    const out = try parent_a.create(Detector);
    errdefer parent_a.destroy(out);
    out.* = .{
        .parent_a = parent_a,
        .arena = std.heap.ArenaAllocator.init(parent_a),
        .bank = .{},
        .data = det,
    };
    errdefer out.arena.deinit();
    const ar = out.arena.allocator();
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, ar, bank_json, .{ .allocate = .alloc_always }) catch return error.InvalidBank;
    if (parsed != .object) return error.InvalidBank;
    out.bank = try parseBankFromObject(ar, parsed.object);
    if (!validateDetectorMatchesBank(out.bank, det)) return error.BankDetectorMismatch;
    if (version_sha256.len > 0) out.version_sha256 = try ar.dupe(u8, version_sha256);
    return out;
}

/// Reads `unified_bank.json` (or fallback `bundle.json`) and `shared_detector.bin` from a local directory.
pub fn loadFromDir(parent_a: Allocator, dir: []const u8) !*Detector {
    const bank_path = try std.fs.path.join(parent_a, &.{ dir, "unified_bank.json" });
    defer parent_a.free(bank_path);
    const det_path = try std.fs.path.join(parent_a, &.{ dir, detector_file });
    defer parent_a.free(det_path);

    const bank_raw = std.Io.Dir.cwd().readFileAlloc(io(), bank_path, parent_a, .limited(max_detector_bytes)) catch blk: {
        const bundle_path = try std.fs.path.join(parent_a, &.{ dir, "bundle.json" });
        defer parent_a.free(bundle_path);
        break :blk try std.Io.Dir.cwd().readFileAlloc(io(), bundle_path, parent_a, .limited(max_bundle_bytes));
    };
    defer parent_a.free(bank_raw);

    const det_raw = try std.Io.Dir.cwd().readFileAlloc(io(), det_path, parent_a, .limited(max_detector_bytes));
    defer parent_a.free(det_raw);
    return buildDetector(parent_a, bank_raw, det_raw, "");
}

pub fn cachePathAlloc(a: Allocator, data_dir: []const u8) ![]u8 {
    if (data_dir.len > 0 and !std.mem.eql(u8, data_dir, ":memory:")) {
        return std.fs.path.join(a, &.{ data_dir, "cache", "lmfpd", "data.bin" });
    }
    return a.dupe(u8, "");
}

const CacheEntry = struct {
    detector: *Detector,
    checked_at_ms: i64,
};

fn readCache(parent_a: Allocator, path: []const u8) ?CacheEntry {
    if (path.len == 0) return null;
    const st = std.Io.Dir.cwd().statFile(io(), path, .{}) catch return null;
    const raw = std.Io.Dir.cwd().readFileAlloc(io(), path, parent_a, .limited(max_bundle_bytes + max_detector_bytes + 4)) catch return null;
    defer parent_a.free(raw);
    if (raw.len < 4) return null;
    const bundle_len: usize = std.mem.readInt(u32, raw[0..4], .little);
    if (4 + bundle_len > raw.len) return null;
    const bundle_bytes = raw[4 .. 4 + bundle_len];
    const det_bytes = raw[4 + bundle_len ..];

    var scratch = std.heap.ArenaAllocator.init(parent_a);
    defer scratch.deinit();
    const b = parseBundleLeaky(scratch.allocator(), bundle_bytes) catch return null;
    if (!std.mem.eql(u8, b.schema, data_schema) or !std.mem.eql(u8, b.detector_schema, detector_schema)) return null;
    const det = buildDetector(parent_a, bundle_bytes, det_bytes, b.sha256) catch return null;
    return .{
        .detector = det,
        .checked_at_ms = @intCast(@divTrunc(st.mtime.nanoseconds, std.time.ns_per_ms)),
    };
}

fn writeCache(parent_a: Allocator, path: []const u8, bundle_bytes: []const u8, detector_bytes: []const u8) void {
    if (path.len == 0) return;
    if (std.fs.path.dirname(path)) |dir| {
        std.Io.Dir.cwd().createDirPath(io(), dir) catch return;
    }
    var rnd: [8]u8 = undefined;
    io().randomSecure(&rnd) catch @memset(&rnd, 0x42);
    const hex = std.fmt.bytesToHex(rnd, .lower);
    const tmp = std.fmt.allocPrint(parent_a, "{s}.tmp-{s}", .{ path, hex }) catch return;
    defer parent_a.free(tmp);

    const total = 4 + bundle_bytes.len + detector_bytes.len;
    const buf = parent_a.alloc(u8, total) catch return;
    defer parent_a.free(buf);
    std.mem.writeInt(u32, buf[0..4], @intCast(bundle_bytes.len), .little);
    @memcpy(buf[4 .. 4 + bundle_bytes.len], bundle_bytes);
    @memcpy(buf[4 + bundle_bytes.len ..], detector_bytes);

    std.Io.Dir.cwd().writeFile(io(), .{ .sub_path = tmp, .data = buf }) catch return;
    std.Io.Dir.rename(std.Io.Dir.cwd(), tmp, std.Io.Dir.cwd(), path, io()) catch {
        std.Io.Dir.cwd().deleteFile(io(), tmp) catch {};
    };
}

fn touchCacheMtime(path: []const u8) void {
    if (path.len == 0) return;
    var f = std.Io.Dir.cwd().openFile(io(), path, .{ .mode = .read_write }) catch return;
    defer f.close(io());
    const now = std.Io.Clock.real.now(io());
    f.setTimestamps(io(), .{ .access_timestamp = .{ .new = now }, .modify_timestamp = .{ .new = now } }) catch {};
}

fn verifySha256(bytes: []const u8, expected_hex: []const u8) bool {
    if (expected_hex.len == 0) return true;
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    const actual = std.fmt.bytesToHex(digest, .lower);
    return std.ascii.eqlIgnoreCase(&actual, expected_hex);
}

fn downloadBytes(
    a: Allocator,
    url: []const u8,
    timeout_ms: u32,
    max_bytes: usize,
    cancel: ?*const std.atomic.Value(bool),
    progress_ctx: ?*DownloadAccumulator,
) ![]u8 {
    if (progress_ctx == null) {
        const res = try http.fetch(a, .{
            .method = "GET",
            .url = url,
            .headers = &.{
                .{ .name = "User-Agent", .value = user_agent },
                .{ .name = "Accept", .value = "*/*" },
            },
            .timeout_ms = timeout_ms,
            .follow_redirects = true,
            .max_body_bytes = max_bytes,
            .cancel = cancel,
        });
        defer res.deinit(a);
        if (res.status < 200 or res.status > 299) return error.HttpStatusError;
        return a.dupe(u8, res.body);
    }

    var sink_state = ChunkCollector{
        .a = a,
        .max_bytes = max_bytes,
        .acc = progress_ctx.?,
    };
    errdefer sink_state.buf.deinit(a);

    const status = try http.fetchStream(a, .{
        .method = "GET",
        .url = url,
        .headers = &.{
            .{ .name = "User-Agent", .value = user_agent },
            .{ .name = "Accept", .value = "*/*" },
        },
        .timeout_ms = timeout_ms,
        .follow_redirects = true,
        .cancel = cancel,
    }, .{
        .ctx = &sink_state,
        .on_chunk = ChunkCollector.onChunk,
    });
    if (sink_state.overflow) return error.BodyTooLarge;
    if (status < 200 or status > 299) return error.HttpStatusError;
    return sink_state.buf.toOwnedSlice(a);
}

const DownloadAccumulator = struct {
    cb: ProgressCallback,
    downloaded_bytes: u64 = 0,
    total_bytes: u64 = 0,
    part_index: usize = 0,
    part_count: usize = 0,
    last_reported: u64 = 0,

    fn advance(self: *DownloadAccumulator, n: usize) void {
        self.downloaded_bytes += n;
        if (self.downloaded_bytes - self.last_reported >= 64 * 1024 or
            (self.total_bytes > 0 and self.downloaded_bytes >= self.total_bytes))
        {
            self.last_reported = self.downloaded_bytes;
            self.cb.on_progress(self.cb.ctx, .{
                .downloaded_bytes = self.downloaded_bytes,
                .total_bytes = self.total_bytes,
                .part_index = self.part_index,
                .part_count = self.part_count,
            });
        }
    }
};

const ChunkCollector = struct {
    a: Allocator,
    max_bytes: usize,
    acc: *DownloadAccumulator,
    buf: std.ArrayList(u8) = .empty,
    overflow: bool = false,

    fn onChunk(ctx_ptr: *anyopaque, chunk: []const u8) bool {
        const self: *ChunkCollector = @ptrCast(@alignCast(ctx_ptr));
        if (self.buf.items.len + chunk.len > self.max_bytes) {
            self.overflow = true;
            return false;
        }
        self.buf.appendSlice(self.a, chunk) catch return false;
        self.acc.advance(chunk.len);
        return true;
    }
};

fn isHttpUrl(source: []const u8) bool {
    return std.ascii.startsWithIgnoreCase(source, "http://") or std.ascii.startsWithIgnoreCase(source, "https://");
}

fn refreshFrom(
    parent_a: Allocator,
    source: []const u8,
    cache_path: []const u8,
    cached_version: []const u8,
    cancel: ?*const std.atomic.Value(bool),
    progress: ?ProgressCallback,
) !?*Detector {
    const bundle_url = try std.fmt.allocPrint(parent_a, "{s}bundle.json", .{source});
    defer parent_a.free(bundle_url);
    const bundle_bytes = try downloadBytes(parent_a, bundle_url, 15_000, max_bundle_bytes, cancel, null);
    defer parent_a.free(bundle_bytes);

    var scratch = std.heap.ArenaAllocator.init(parent_a);
    defer scratch.deinit();
    const b = try parseBundleLeaky(scratch.allocator(), bundle_bytes);
    if (!std.mem.eql(u8, b.schema, data_schema) or !std.mem.eql(u8, b.detector_schema, detector_schema)) {
        return error.UnsupportedDataSchema;
    }
    if (cached_version.len > 0 and std.ascii.eqlIgnoreCase(b.sha256, cached_version)) {
        touchCacheMtime(cache_path);
        return null;
    }

    var acc_storage: DownloadAccumulator = undefined;
    var acc_ptr: ?*DownloadAccumulator = null;
    if (progress) |cb| {
        acc_storage = .{
            .cb = cb,
            .total_bytes = b.compressed_bytes,
            .part_count = b.parts.len,
        };
        acc_ptr = &acc_storage;
        cb.on_progress(cb.ctx, .{
            .downloaded_bytes = 0,
            .total_bytes = b.compressed_bytes,
            .part_index = 0,
            .part_count = b.parts.len,
        });
    }

    var compressed: std.ArrayList(u8) = .empty;
    defer compressed.deinit(parent_a);
    if (b.compressed_bytes > 0 and b.compressed_bytes <= max_compressed_bytes) {
        try compressed.ensureTotalCapacity(parent_a, @intCast(b.compressed_bytes));
    }

    for (b.parts, 0..) |part, idx| {
        if (acc_ptr) |ap| ap.part_index = idx;
        const part_url = try std.fmt.allocPrint(parent_a, "{s}chunks/{s}", .{ source, part });
        defer parent_a.free(part_url);
        const chunk = try downloadBytes(parent_a, part_url, 120_000, max_compressed_bytes, cancel, acc_ptr);
        defer parent_a.free(chunk);
        if (compressed.items.len + chunk.len > max_compressed_bytes) return error.BodyTooLarge;
        try compressed.appendSlice(parent_a, chunk);
    }

    const detector_bytes = try shared.zstd.decompressStreamAlloc(parent_a, compressed.items, max_detector_bytes);
    defer parent_a.free(detector_bytes);
    if (!verifySha256(detector_bytes, b.sha256)) return error.DetectorChecksumMismatch;

    const det = try buildDetector(parent_a, bundle_bytes, detector_bytes, b.sha256);
    writeCache(parent_a, cache_path, bundle_bytes, detector_bytes);
    return det;
}

fn refreshAll(
    parent_a: Allocator,
    sources: []const []const u8,
    cache_path: []const u8,
    cached_version: []const u8,
    cancel: ?*const std.atomic.Value(bool),
    progress: ?ProgressCallback,
) !?*Detector {
    var last_err: anyerror = error.DownloadFailed;
    for (sources) |src| {
        if (cancel) |flag| if (flag.load(.acquire)) return error.Canceled;
        const res = refreshFrom(parent_a, src, cache_path, cached_version, cancel, progress) catch |err| {
            last_err = err;
            continue;
        };
        return res;
    }
    return last_err;
}

const BackgroundRefresh = struct {
    a: Allocator,
    sources: [][]u8,
    cache_path: []u8,
    cached_version: []u8,

    fn run(self: *BackgroundRefresh) void {
        defer {
            for (self.sources) |s| self.a.free(s);
            self.a.free(self.sources);
            self.a.free(self.cache_path);
            self.a.free(self.cached_version);
            self.a.destroy(self);
        }
        if (refreshAll(self.a, self.sources, self.cache_path, self.cached_version, null, null)) |maybe_det| {
            if (maybe_det) |det| det.deinit();
        } else |_| {}
    }
};

fn spawnBackgroundRefresh(sources: []const []const u8, cache_path: []const u8, cached_version: []const u8) void {
    const a = std.heap.smp_allocator;
    const job = a.create(BackgroundRefresh) catch return;
    const src_copy = a.alloc([]u8, sources.len) catch {
        a.destroy(job);
        return;
    };
    var copied: usize = 0;
    for (sources, 0..) |s, i| {
        src_copy[i] = a.dupe(u8, s) catch {
            for (0..copied) |j| a.free(src_copy[j]);
            a.free(src_copy);
            a.destroy(job);
            return;
        };
        copied += 1;
    }
    const path_copy = a.dupe(u8, cache_path) catch {
        for (src_copy) |s| a.free(s);
        a.free(src_copy);
        a.destroy(job);
        return;
    };
    const ver_copy = a.dupe(u8, cached_version) catch {
        a.free(path_copy);
        for (src_copy) |s| a.free(s);
        a.free(src_copy);
        a.destroy(job);
        return;
    };
    job.* = .{ .a = a, .sources = src_copy, .cache_path = path_copy, .cached_version = ver_copy };
    if (std.Thread.spawn(.{}, BackgroundRefresh.run, .{job})) |th| {
        th.detach();
    } else |_| {
        a.free(ver_copy);
        a.free(path_copy);
        for (src_copy) |s| a.free(s);
        a.free(src_copy);
        a.destroy(job);
    }
}

/// Loads the reference bank & detector from a local directory or cached remote sources.
pub fn load(parent_a: Allocator, opts: LoadOptions) !*Detector {
    const sources: []const []const u8 = if (opts.sources.len > 0) opts.sources else &default_data_urls;
    if (sources.len == 1 and !isHttpUrl(sources[0])) {
        return loadFromDir(parent_a, sources[0]);
    }
    var owned_cache: ?[]u8 = null;
    defer if (owned_cache) |p| parent_a.free(p);
    const cache_path = if (opts.cache_path.len > 0) opts.cache_path else blk: {
        owned_cache = try cachePathAlloc(parent_a, opts.data_dir);
        break :blk owned_cache.?;
    };

    if (readCache(parent_a, cache_path)) |entry| {
        const now_ms = std.Io.Clock.real.now(io()).toMilliseconds();
        const ttl = if (opts.ttl_ms == 0) default_ttl_ms else opts.ttl_ms;
        if (opts.allow_background_refresh and (ttl < 0 or now_ms - entry.checked_at_ms >= ttl)) {
            spawnBackgroundRefresh(sources, cache_path, entry.detector.version_sha256);
        }
        return entry.detector;
    }
    return (try refreshAll(parent_a, sources, cache_path, "", opts.cancel, opts.progress)) orelse error.DownloadFailed;
}
