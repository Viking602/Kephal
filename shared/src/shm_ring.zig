//! Cross-platform multi-slot shared-memory ring reused by:
//! 1. IPC v2 large payloads (>256 KiB Snapshot / Diff / History pages via SHM_REF)
//! 2. Browser Engine OSR RGBA frame ring
//!
//! Unix uses file-backed mmap (0600 permissions) so names are never restricted by macOS's
//! 31-byte POSIX shm_open limit and stale files clean up deterministically.
//! Windows uses CreateFileMappingW / OpenFileMappingW + MapViewOfFile.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;

const is_windows = builtin.os.tag == .windows;

pub const default_slots: u32 = 4;

pub const ShmRing = struct {
    allocator: Allocator,
    pool_id: u64,
    slot_count: u32,
    slot_bytes: u32,
    path: []u8,
    owner: bool,
    mem: []align(std.heap.page_size_min) u8,
    in_use: u64 = 0, // bitmask for up to 64 slots
    next_cursor: u32 = 0,
    win_handle: if (is_windows) ?*anyopaque else void = if (is_windows) null else {},

    pub fn totalBytes(slot_count: u32, slot_bytes: u32) usize {
        return @as(usize, slot_count) * @as(usize, slot_bytes);
    }

    pub fn create(a: Allocator, pool_id: u64, path: []const u8, slot_count: u32, slot_bytes: u32) !ShmRing {
        if (slot_count == 0 or slot_count > 64 or slot_bytes == 0) return error.InvalidArgument;
        const size = totalBytes(slot_count, slot_bytes);
        const path_copy = try a.dupe(u8, path);
        errdefer a.free(path_copy);

        if (is_windows) {
            const mapped = try winCreateOrOpen(a, path_copy, size, true);
            return .{
                .allocator = a,
                .pool_id = pool_id,
                .slot_count = slot_count,
                .slot_bytes = slot_bytes,
                .path = path_copy,
                .owner = true,
                .mem = mapped.mem,
                .win_handle = mapped.handle,
            };
        } else {
            const mem = try unixCreate(a, path_copy, size);
            return .{
                .allocator = a,
                .pool_id = pool_id,
                .slot_count = slot_count,
                .slot_bytes = slot_bytes,
                .path = path_copy,
                .owner = true,
                .mem = mem,
            };
        }
    }

    pub fn open(a: Allocator, pool_id: u64, path: []const u8, slot_count: u32, slot_bytes: u32) !ShmRing {
        if (slot_count == 0 or slot_count > 64 or slot_bytes == 0) return error.InvalidArgument;
        const size = totalBytes(slot_count, slot_bytes);
        const path_copy = try a.dupe(u8, path);
        errdefer a.free(path_copy);

        if (is_windows) {
            const mapped = try winCreateOrOpen(a, path_copy, size, false);
            return .{
                .allocator = a,
                .pool_id = pool_id,
                .slot_count = slot_count,
                .slot_bytes = slot_bytes,
                .path = path_copy,
                .owner = false,
                .mem = mapped.mem,
                .win_handle = mapped.handle,
            };
        } else {
            const mem = try unixOpen(a, path_copy, size);
            return .{
                .allocator = a,
                .pool_id = pool_id,
                .slot_count = slot_count,
                .slot_bytes = slot_bytes,
                .path = path_copy,
                .owner = false,
                .mem = mem,
            };
        }
    }

    pub fn deinit(self: *ShmRing) void {
        if (is_windows) {
            winUnmap(self.mem.ptr, self.win_handle);
        } else {
            _ = std.c.munmap(self.mem.ptr, self.mem.len);
            if (self.owner) {
                if (self.allocator.dupeSentinel(u8, self.path, 0)) |z| {
                    defer self.allocator.free(z);
                    _ = std.c.unlink(z.ptr);
                } else |_| {}
            }
        }
        self.allocator.free(self.path);
    }

    /// Acquire a free slot for producer writes. Returns null if all slots await SHM_ACK.
    pub fn acquireSlot(self: *ShmRing) ?struct { slot_id: u32, buf: []u8 } {
        var i: u32 = 0;
        while (i < self.slot_count) : (i += 1) {
            const idx = (self.next_cursor + i) % self.slot_count;
            const mask = @as(u64, 1) << @intCast(idx);
            if ((self.in_use & mask) == 0) {
                self.in_use |= mask;
                self.next_cursor = (idx + 1) % self.slot_count;
                const start = @as(usize, idx) * @as(usize, self.slot_bytes);
                return .{
                    .slot_id = idx,
                    .buf = self.mem[start..][0..self.slot_bytes],
                };
            }
        }
        return null;
    }

    pub fn ackSlot(self: *ShmRing, slot_id: u32) void {
        if (slot_id >= self.slot_count) return;
        const mask = @as(u64, 1) << @intCast(slot_id);
        self.in_use &= ~mask;
    }

    /// Consumer read-only view of an acknowledged-pending slot slice.
    pub fn readSlot(self: *const ShmRing, slot_id: u32, offset: u32, len: u32) ![]const u8 {
        if (slot_id >= self.slot_count) return error.InvalidSlot;
        const end = @as(usize, offset) + @as(usize, len);
        if (end > self.slot_bytes) return error.OutOfBounds;
        const base = @as(usize, slot_id) * @as(usize, self.slot_bytes);
        return self.mem[base + offset .. base + end];
    }
};

fn unixCreate(a: Allocator, path: []const u8, size: usize) ![]align(std.heap.page_size_min) u8 {
    const z = try a.dupeSentinel(u8, path, 0);
    defer a.free(z);
    const flags: std.c.O = .{ .ACCMODE = .RDWR, .CREAT = true, .TRUNC = true };
    const fd = std.c.open(z.ptr, flags, @as(c_uint, 0o600));
    if (fd < 0) return error.ShmCreateFailed;
    defer _ = std.c.close(fd);
    if (std.c.ftruncate(fd, @intCast(size)) != 0) return error.ShmResizeFailed;
    return unixMmap(fd, size, true);
}

fn unixOpen(a: Allocator, path: []const u8, size: usize) ![]align(std.heap.page_size_min) u8 {
    const z = try a.dupeSentinel(u8, path, 0);
    defer a.free(z);
    const flags: std.c.O = .{};
    const fd = std.c.open(z.ptr, flags, @as(c_uint, 0));
    if (fd < 0) return error.ShmOpenFailed;
    defer _ = std.c.close(fd);
    return unixMmap(fd, size, false);
}

fn unixMmap(fd: std.c.fd_t, size: usize, writable: bool) ![]align(std.heap.page_size_min) u8 {
    const ptr = std.c.mmap(null, size, .{ .READ = true, .WRITE = writable }, .{ .TYPE = .SHARED }, fd, 0);
    if (@intFromPtr(ptr) == std.math.maxInt(usize)) return error.ShmMapFailed;
    const aligned: [*]align(std.heap.page_size_min) u8 = @ptrCast(@alignCast(ptr));
    return aligned[0..size];
}

const WinMapped = struct {
    handle: *anyopaque,
    mem: []align(std.heap.page_size_min) u8,
};

extern "kernel32" fn CreateFileMappingW(?*anyopaque, ?*anyopaque, u32, u32, u32, [*:0]const u16) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn OpenFileMappingW(u32, i32, [*:0]const u16) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn MapViewOfFile(*anyopaque, u32, u32, u32, usize) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn UnmapViewOfFile(*const anyopaque) callconv(.winapi) i32;
extern "kernel32" fn CloseHandle(*anyopaque) callconv(.winapi) i32;

fn winCreateOrOpen(a: Allocator, name: []const u8, size: usize, create_new: bool) !WinMapped {
    const wide = try std.unicode.utf8ToUtf16LeAllocZ(a, name);
    defer a.free(wide);
    const invalid: *anyopaque = @ptrFromInt(std.math.maxInt(usize));
    const handle = if (create_new)
        CreateFileMappingW(invalid, null, 0x04, @intCast(size >> 32), @intCast(size & 0xFFFF_FFFF), wide.ptr)
    else
        OpenFileMappingW(0x0004, 0, wide.ptr);
    const h = handle orelse return if (create_new) error.ShmCreateFailed else error.ShmOpenFailed;
    errdefer _ = CloseHandle(h);
    const access: u32 = if (create_new) 0x0002 | 0x0004 else 0x0004;
    const view = MapViewOfFile(h, access, 0, 0, size) orelse return error.ShmMapFailed;
    const aligned: [*]align(std.heap.page_size_min) u8 = @ptrCast(@alignCast(view));
    return .{ .handle = h, .mem = aligned[0..size] };
}

fn winUnmap(ptr: [*]u8, handle: ?*anyopaque) void {
    _ = UnmapViewOfFile(ptr);
    if (handle) |h| _ = CloseHandle(h);
}

test "ShmRing producer/consumer zero-copy roundtrip and slot backpressure" {
    if (is_windows) return; // Windows mapping uses named kernel object
    const a = std.testing.allocator;
    const path = "/tmp/kephal-test-shm-ring.bin";
    var prod = try ShmRing.create(a, 7, path, 2, 4096);
    defer prod.deinit();
    var cons = try ShmRing.open(a, 7, path, 2, 4096);
    defer cons.deinit();

    const s0 = prod.acquireSlot().?;
    try std.testing.expectEqual(@as(u32, 0), s0.slot_id);
    const msg = "hello zero-copy snapshot shm ring";
    @memcpy(s0.buf[0..msg.len], msg);

    const view = try cons.readSlot(0, 0, @intCast(msg.len));
    try std.testing.expectEqualStrings(msg, view);

    const s1 = prod.acquireSlot().?;
    try std.testing.expectEqual(@as(u32, 1), s1.slot_id);
    try std.testing.expect(prod.acquireSlot() == null); // full backpressure!
    prod.ackSlot(0);
    try std.testing.expectEqual(@as(u32, 0), prod.acquireSlot().?.slot_id);
}
