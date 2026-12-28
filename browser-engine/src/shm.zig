//! Per-tab 3-slot zero-copy shared-memory pixel ring 100% compatible with
//! `gui/src/rich/browser_shm.zig`:
//! - Unix: regular file-backed `mmap(MAP_SHARED)` under `<profile>/shm/kephal-cef-<pid>-<pool>.shm`
//! - Windows: `CreateFileMappingW(INVALID_HANDLE_VALUE, PAGE_READWRITE, Local\kephal-cef-<pid>-<pool>)`
//! - Slot 0 starts at byte offset 0 (`slot * slot_bytes`), `pixel_fmt: "bgra"` for pure memcpy on CEF UI thread.
const std = @import("std");
const builtin = @import("builtin");
const shared = @import("shared");
const wire = @import("wire.zig");
const hub_mod = @import("hub.zig");
const platform = @import("platform.zig");

const Allocator = std.mem.Allocator;
const is_windows = builtin.os.tag == .windows;

pub const ring_slots: u32 = 3;

var next_pool_id: std.atomic.Value(u64) = .init(0);

const WinShm = if (is_windows) struct {
    extern "kernel32" fn CreateFileMappingW(*anyopaque, ?*anyopaque, u32, u32, u32, [*:0]const u16) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn MapViewOfFile(*anyopaque, u32, u32, u32, usize) callconv(.winapi) ?[*]u8;
    extern "kernel32" fn UnmapViewOfFile([*]u8) callconv(.winapi) i32;
    extern "kernel32" fn CloseHandle(*anyopaque) callconv(.winapi) i32;
} else struct {};

const Region = struct {
    name: [:0]const u8,
    data: []u8,
    handle: ?*anyopaque = null,

    fn create(a: Allocator, io: std.Io, shm_dir: []const u8, pool_id: u64, total_bytes: usize) !Region {
        if (total_bytes == 0) return error.InvalidSize;
        const pid = platform.currentPid();

        if (is_windows) {
            const name = try std.fmt.allocPrintSentinel(a, "Local\\kephal-cef-{d}-{d}", .{ pid, pool_id }, 0);
            errdefer a.free(name);
            const wide = try std.unicode.utf8ToUtf16LeAllocZ(a, name);
            defer a.free(wide);
            const sz: u64 = total_bytes;
            const handle = WinShm.CreateFileMappingW(
                @ptrFromInt(std.math.maxInt(usize)),
                null,
                4, // PAGE_READWRITE
                @truncate(sz >> 32),
                @truncate(sz),
                wide.ptr,
            ) orelse return error.CreateFileMappingFailed;
            errdefer _ = WinShm.CloseHandle(handle);
            const ptr = WinShm.MapViewOfFile(handle, 6, 0, 0, total_bytes) orelse return error.MapViewFailed;
            return .{ .name = name, .data = ptr[0..total_bytes], .handle = handle };
        }

        std.Io.Dir.cwd().createDirPath(io, shm_dir) catch {};
        platform.ensurePrivateDir(shm_dir);

        const path = try std.fmt.allocPrintSentinel(a, "{s}/kephal-cef-{d}-{d}.shm", .{ shm_dir, pid, pool_id }, 0);
        errdefer a.free(path);

        const flags: std.c.O = .{ .ACCMODE = .RDWR, .CREAT = true, .TRUNC = true };
        const fd = std.c.open(path.ptr, flags, @as(c_uint, 0o600));
        if (fd < 0) return error.ShmOpenFailed;
        errdefer _ = std.c.unlink(path.ptr);

        if (std.c.ftruncate(fd, @intCast(total_bytes)) != 0) {
            _ = std.c.close(fd);
            return error.ShmTruncateFailed;
        }
        const ptr = std.c.mmap(null, total_bytes, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, fd, 0);
        _ = std.c.close(fd);
        if (@intFromPtr(ptr) == std.math.maxInt(usize)) return error.ShmMmapFailed;

        return .{
            .name = path,
            .data = @as([*]u8, @ptrCast(ptr))[0..total_bytes],
        };
    }

    fn close(self: *Region, a: Allocator) void {
        if (self.data.len > 0) {
            if (is_windows) {
                _ = WinShm.UnmapViewOfFile(self.data.ptr);
                if (self.handle) |h| _ = WinShm.CloseHandle(h);
            } else {
                _ = std.c.munmap(@ptrCast(@alignCast(self.data.ptr)), self.data.len);
                _ = std.c.unlink(self.name.ptr);
            }
        }
        if (self.name.len > 0) a.free(self.name);
        self.* = .{ .name = &.{}, .data = &.{}, .handle = null };
    }
};

const ActivePool = struct {
    pool_id: u64,
    width: u32,
    height: u32,
    stride: u32,
    slot_bytes: usize,
    reg: Region,
    in_flight: [ring_slots]u64 = .{ 0, 0, 0 },
    next_slot: u32 = 0,

    fn destroy(self: *ActivePool, a: Allocator) void {
        self.reg.close(a);
        a.destroy(self);
    }
};

pub const TabRing = struct {
    a: Allocator,
    io: std.Io,
    tab_id: u64,
    shm_dir: []u8,
    mu: std.Io.Mutex = .init,
    pool: ?*ActivePool = null,
    prev_pool: ?*ActivePool = null,

    pub fn init(a: Allocator, io: std.Io, tab_id: u64, shm_dir: []const u8) !TabRing {
        return .{
            .a = a,
            .io = io,
            .tab_id = tab_id,
            .shm_dir = try a.dupe(u8, shm_dir),
        };
    }

    pub fn deinit(self: *TabRing) void {
        self.release(null);
        self.a.free(self.shm_dir);
    }

    pub fn announceTo(self: *TabRing, client_id: u64, hub: *hub_mod.Hub) void {
        self.mu.lockUncancelable(self.io);
        const p = self.pool orelse {
            self.mu.unlock(self.io);
            return;
        };
        const line = wire.encodeShmPoolLine(
            self.a,
            self.tab_id,
            p.pool_id,
            p.reg.name,
            ring_slots,
            p.width,
            p.height,
            p.stride,
            p.slot_bytes,
            "bgra",
        ) catch {
            self.mu.unlock(self.io);
            return;
        };
        self.mu.unlock(self.io);
        defer self.a.free(line);
        hub.sendTo(client_id, line);
    }

    pub fn forgetReads(self: *TabRing) void {
        self.mu.lockUncancelable(self.io);
        if (self.pool) |p| p.in_flight = .{ 0, 0, 0 };
        self.mu.unlock(self.io);
    }

    pub fn markRead(self: *TabRing, pool_id: u64, frame_id: u64) void {
        self.finishLease(pool_id, frame_id, true);
    }

    fn finishLease(self: *TabRing, pool_id: u64, frame_id: u64, acknowledged: bool) void {
        if (frame_id == 0) return;
        var retired: ?*ActivePool = null;
        self.mu.lockUncancelable(self.io);
        if (self.pool) |p| {
            if (p.pool_id == pool_id) {
                for (&p.in_flight) |*slot_fid| {
                    if (slot_fid.* != frame_id) continue;
                    slot_fid.* = 0;
                    if (acknowledged) {
                        retired = self.prev_pool;
                        self.prev_pool = null;
                    }
                    break;
                }
            }
        }
        self.mu.unlock(self.io);
        if (retired) |r| r.destroy(self.a);
    }

    pub fn release(self: *TabRing, hub: ?*hub_mod.Hub) void {
        self.mu.lockUncancelable(self.io);
        const p = self.pool;
        const prev = self.prev_pool;
        self.pool = null;
        self.prev_pool = null;
        self.mu.unlock(self.io);
        // Unlinking the producer's file does not unmap GUI readers. The
        // consumer may still be using the previous pool during a resize.
        for ([_]?*ActivePool{ p, prev }) |maybe_pool| {
            const retired = maybe_pool orelse continue;
            if (hub) |h| {
                var buf: [96]u8 = undefined;
                h.sendFrame(wire.encodeShmReleaseLine(&buf, self.tab_id, retired.pool_id));
            }
            retired.destroy(self.a);
        }
    }

    fn ensurePoolLocked(self: *TabRing, width: u32, height: u32, hub: anytype) ?*ActivePool {
        const stride = std.math.mul(u32, width, 4) catch return null;
        const slot_bytes = std.math.mul(usize, stride, height) catch return null;
        if (slot_bytes == 0) return null;

        if (self.pool) |p| {
            if (p.width == width and p.height == height) return p;
        }
        const total_bytes = std.math.mul(usize, slot_bytes, ring_slots) catch return null;
        const pool_id = next_pool_id.fetchAdd(1, .monotonic) + 1;
        var reg = Region.create(self.a, self.io, self.shm_dir, pool_id, total_bytes) catch return null;
        const p = self.a.create(ActivePool) catch {
            reg.close(self.a);
            return null;
        };
        p.* = .{
            .pool_id = pool_id,
            .width = width,
            .height = height,
            .stride = stride,
            .slot_bytes = slot_bytes,
            .reg = reg,
        };
        // A failed resize must leave the current mapping usable. Never send
        // frames in a pool the consumer could not have learned about.
        const line = wire.encodeShmPoolLine(
            self.a,
            self.tab_id,
            pool_id,
            p.reg.name,
            ring_slots,
            width,
            height,
            stride,
            slot_bytes,
            "bgra",
        ) catch {
            p.destroy(self.a);
            return null;
        };
        defer self.a.free(line);
        if (!hub.trySendFrame(line)) {
            p.destroy(self.a);
            return null;
        }
        if (self.prev_pool) |prev| prev.destroy(self.a);
        self.prev_pool = self.pool;
        self.pool = p;
        return p;
    }

    /// Paint CEF BGRA buffer straight into the next free SHM slot (pure memcpy on CEF UI thread).
    pub fn paintBgra(self: *TabRing, frame_id: u64, width: u32, height: u32, scale: f32, bgra: []const u8, hub: anytype) void {
        const stride = std.math.mul(u32, width, 4) catch return;
        const slot_bytes = std.math.mul(usize, stride, height) catch return;
        if (slot_bytes == 0 or bgra.len < slot_bytes or frame_id == 0 or !hub.hasClients()) return;

        self.mu.lockUncancelable(self.io);
        const p = self.ensurePoolLocked(width, height, hub);
        if (p) |pool| {
            var chosen: ?u32 = null;
            var offset: u32 = 0;
            while (offset < ring_slots) : (offset += 1) {
                const idx = (pool.next_slot + offset) % ring_slots;
                if (pool.in_flight[idx] == 0) {
                    pool.next_slot = (idx + 1) % ring_slots;
                    pool.in_flight[idx] = frame_id;
                    chosen = idx;
                    break;
                }
            }
            if (chosen) |slot_idx| {
                const start = @as(usize, slot_idx) * pool.slot_bytes;
                @memcpy(pool.reg.data[start..][0..slot_bytes], bgra[0..slot_bytes]);
                const pool_id = pool.pool_id;
                self.mu.unlock(self.io);

                var buf: [320]u8 = undefined;
                const line = wire.encodeShmFrameLine(&buf, self.tab_id, pool_id, slot_idx, frame_id, width, height, scale);
                if (!hub.trySendFrame(line)) self.finishLease(pool_id, frame_id, false);
                return;
            }
            // All 3 slots still leased by consumer — drop instead of tearing.
            self.mu.unlock(self.io);
            return;
        }
        self.mu.unlock(self.io);

        // Fallback to inline base64 cpu_frame if SHM creation failed.
        const b64_len = std.base64.standard.Encoder.calcSize(slot_bytes);
        const b64 = self.a.alloc(u8, b64_len) catch return;
        defer self.a.free(b64);
        _ = std.base64.standard.Encoder.encode(b64, bgra[0..slot_bytes]);

        var rb: shared.json_raw.RawBuilder = .{};
        defer rb.deinit(self.a);
        var f = true;
        rb.beginObject(self.a) catch return;
        rb.fieldString(self.a, &f, "type", "cpu_frame") catch return;
        rb.fieldInt(self.a, &f, "tab_id", self.tab_id) catch return;
        rb.fieldInt(self.a, &f, "frame_id", frame_id) catch return;
        rb.fieldInt(self.a, &f, "width", width) catch return;
        rb.fieldInt(self.a, &f, "height", height) catch return;
        wire.appendFloatField(&rb, self.a, &f, "scale", scale) catch return;
        rb.fieldString(self.a, &f, "bgra_b64", b64) catch return;
        rb.endObject(self.a) catch return;
        rb.appendByte(self.a, '\n') catch return;
        hub.sendFrame(rb.bytes());
    }
};

const FrameSink = struct {
    reject_pool: bool = false,
    reject_frame: bool = false,
    inline_frames: usize = 0,

    fn hasClients(_: *FrameSink) bool {
        return true;
    }
    fn trySendFrame(s: *FrameSink, line: []const u8) bool {
        return if (std.mem.indexOf(u8, line, "\"shm_pool\"") != null) !s.reject_pool else !s.reject_frame;
    }
    fn sendFrame(s: *FrameSink, _: []const u8) void {
        s.inline_frames += 1;
    }
};

test "undelivered frames return leases and failed resizes preserve the last published pool" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(path);
    var ring = try TabRing.init(t.allocator, t.io, 9, path);
    defer ring.deinit();
    const pixels: [16]u8 = @splat(0x76);
    var hub: FrameSink = .{};
    ring.paintBgra(1, 1, 1, 1, &pixels, &hub);
    const original = ring.pool.?.pool_id;
    hub.reject_pool = true;
    ring.paintBgra(2, 2, 2, 1, &pixels, &hub);
    try t.expectEqual(original, ring.pool.?.pool_id);
    try t.expectEqual(1, hub.inline_frames);
    hub.reject_pool = false;
    hub.reject_frame = true;
    for (3..10) |id| ring.paintBgra(id, 2, 2, 1, &pixels, &hub);
    const current = ring.pool.?;
    try t.expectEqual([_]u64{ 0, 0, 0 }, current.in_flight);
    ring.markRead(current.pool_id, 3);
    try t.expectEqual(original, ring.prev_pool.?.pool_id);
    hub.reject_frame = false;
    ring.paintBgra(10, 2, 2, 1, &pixels, &hub);
    try t.expect(std.mem.indexOfScalar(u64, &current.in_flight, 10) != null);
    ring.markRead(current.pool_id, 10);
    try t.expect(ring.prev_pool == null);
}

test "TabRing creates 3-slot SHM mapping, writes BGRA pixels, and tracks frame_read leases" {
    const a = std.testing.allocator;
    var threaded = std.Io.Threaded.init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var hub: FrameSink = .{};
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(path);
    var ring = try TabRing.init(a, io, 42, path);
    defer ring.deinit();

    const bgra = [_]u8{
        0x10, 0x20, 0x30, 0xFF,
        0x40, 0x50, 0x60, 0xFF,
        0x70, 0x80, 0x90, 0xFF,
        0xAA, 0xBB, 0xCC, 0xFF,
    };
    ring.paintBgra(1, 2, 2, 2.0, &bgra, &hub);
    ring.paintBgra(2, 2, 2, 2.0, &bgra, &hub);
    ring.paintBgra(3, 2, 2, 2.0, &bgra, &hub);
    // 4th frame should drop because all 3 slots are in flight.
    ring.paintBgra(4, 2, 2, 2.0, &bgra, &hub);

    const p = ring.pool.?;
    try std.testing.expectEqual(@as(u64, 1), p.in_flight[0]);
    try std.testing.expectEqual(@as(u64, 2), p.in_flight[1]);
    try std.testing.expectEqual(@as(u64, 3), p.in_flight[2]);
    try std.testing.expectEqualSlices(u8, &bgra, p.reg.data[0..16]);

    ring.markRead(p.pool_id, 2);
    try std.testing.expectEqual(@as(u64, 0), p.in_flight[1]);
    ring.paintBgra(5, 2, 2, 2.0, &bgra, &hub);
    try std.testing.expectEqual(@as(u64, 5), p.in_flight[1]);

    const old_id = p.pool_id;
    ring.paintBgra(6, 1, 2, 2.0, &bgra, &hub);
    try std.testing.expectEqual(old_id, ring.prev_pool.?.pool_id);
    const resized_id = ring.pool.?.pool_id;
    var clients = hub_mod.Hub.init(a, io);
    defer clients.deinit();
    ring.release(&clients);
    try std.testing.expect(ring.pool == null and ring.prev_pool == null);
    ring.release(&clients);
    ring.paintBgra(7, 1, 2, 2.0, &bgra, &hub);
    try std.testing.expect(ring.pool.?.pool_id != resized_id);
    ring.markRead(resized_id, 7);
    try std.testing.expectEqual(7, ring.pool.?.in_flight[0]);
}
