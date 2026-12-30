//! Sidecar revision 1 starts each mapping with the first pixel of slot zero.
//! shm_pool supplies layout and pool identity. shm_frame supplies slot and frame_id.
//! Unix consumers link system libc (-lc) for file-backed mmap and named POSIX SHM.
//! Process each event on the connection's single owner before sending frame_read.
//! Acknowledgement releases the producer's slot. The copied pixels outlive the mapping.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Str = []const u8;
const windows = builtin.os.tag == .windows;

pub const engine_revision = 1;
pub const BrowserContext = struct { kind: Str = "", workspace: Str = "", grant: Str = "" };
pub const BrowserTab = struct {
    tab_id: u64 = 0,
    url: Str = "",
    title: Str = "",
    loading: bool = false,
    can_go_back: bool = false,
    can_go_forward: bool = false,
    zoom: f64 = 0,
    cursor: Str = "",
    load_error: Str = "",
    favicon: Str = "",
    context: BrowserContext = .{},
    agent_driven: bool = false,
    document: u64 = 0,
    audible: bool = false,
    fullscreen: bool = false,
    muted: bool = false,
};
pub const BrowserDialog = struct { id: u64 = 0, kind: Str = "", origin: Str = "", message: Str = "", default_text: Str = "" };
pub const BrowserContextMenu = struct { id: u64 = 0, x: i32 = 0, y: i32 = 0, link: Str = "", image: Str = "", text: Str = "", edit: bool = false, edit_flags: ?u32 = null };
pub const BrowserFindState = struct { tab_id: u64 = 0, count: u32 = 0, active_match: u32 = 0, final_update: bool = false };
pub const BrowserPermission = struct { id: u64 = 0, origin: Str = "", top_origin: Str = "", kinds: ?[]const Str = null, is_media: bool = false };
/// browser.site_data reply: cookie count and saved permission choices of a site.
pub const BrowserSiteData = struct { cookie_count: u64 = 0, permissions: ?std.json.ArrayHashMap(bool) = null };
pub const BrowserFilePicker = struct { id: u64 = 0, mode: Str = "", name: Str = "", accept: ?[]const Str = null };
pub const BrowserDownload = struct {
    id: Str = "",
    name: Str = "",
    mime: Str = "",
    bytes: u64 = 0,
    total: u64 = 0,
    tab_id: u64 = 0,
    state: Str = "",
    path: Str = "",
    @"error": Str = "",
    source_url: Str = "",
};
pub const BrowserBookmark = struct { url: Str = "", title: Str = "" };
pub const BrowserHistoryEntry = struct { url: Str = "", title: Str = "", visited_at: Str = "", visits: i64 = 0 };

pub const BrowserTabRecord = struct {
    snapshot: BrowserTab = .{},
    thread_id: Str = "",
    handoff: ?@import("shared").protocol.BrowserHandoff = null,
    agent_control: ?@import("shared").protocol.BrowserAgentControl = null,
    residency: struct { phase: Str = "", since: Str = "" } = .{},
    refusal: Str = "",
    find_query: Str = "",
    find_count: u32 = 0,
    find_active: u32 = 0,
    pending_dialog: ?BrowserDialog = null,
    pending_permission: ?BrowserPermission = null,
    context_menu: ?BrowserContextMenu = null,
    file_picker: ?BrowserFilePicker = null,
    blocked_popup: Str = "",
    popup_opener: u64 = 0,
    background: bool = false,
    pinned: bool = false,
    downloads: ?[]const BrowserDownload = null,
    unseen: bool = false,
    revealed_at: Str = "",
};
pub const BrowserState = struct {
    reveal: ?@import("shared").protocol.BrowserReveal = null,
    engine: struct {
        status: Str = "",
        socket_path: Str = "",
        chromium_major: u32 = 0,
        engine_pid: u32 = 0,
        shm_frames: bool = false,
        cef: bool = false,
        hung: bool = false,
        install: struct {
            status: Str = "",
            version: Str = "",
            binary_path: Str = "",
            bundled: bool = false,
            source_url: Str = "",
            downloaded_bytes: i64 = 0,
            total_bytes: i64 = 0,
            @"error": Str = "",
        } = .{},
    } = .{},
    tabs: ?[]const BrowserTabRecord = null,
};

pub const EngineMsg = struct {
    type: Str,
    chromium_major: u32 = 0,
    pid: u32 = 0,
    revision: u32 = 0,
    shm_frames: bool = false,
    tab_lifecycle: bool = false,
    tab_hibernation: bool = false,
    cef: bool = false,
    tab_id: u64 = 0,
    cursor: Str = "",
    tab: ?BrowserTab = null,
    tabs: ?[]const BrowserTab = null,
    pool: u64 = 0,
    shm_name: Str = "",
    slots: u32 = 0,
    slot: u32 = 0,
    frame_id: u64 = 0,
    width: u32 = 0,
    height: u32 = 0,
    scale: f32 = 0,
    stride: u32 = 0,
    slot_bytes: u64 = 0,
    pixel_fmt: Str = "",
    bgra_b64: Str = "",
    texture: Str = "",
    handle: u64 = 0,
    reason: Str = "",
    url: Str = "",
    background: bool = false,
    count: u32 = 0,
    active_match: u32 = 0,
    final_update: bool = false,
    dialog: ?BrowserDialog = null,
    request: ?BrowserPermission = null,
    context_menu: ?BrowserContextMenu = null,
    file_picker: ?BrowserFilePicker = null,
    id: u64 = 0,
    file: ?BrowserDownload = null,
    request_id: u64 = 0,
    ok: bool = false,
    result: ?std.json.Value = null,
    method: Str = "",
    params: ?std.json.Value = null,
    session_id: Str = "",

    /// Also acknowledge deliberately dropped frames so the producer can reclaim the slot.
    pub fn frameRead(self: EngineMsg) FrameRead {
        return .{ .tab_id = self.tab_id, .pool = self.pool, .frame_id = self.frame_id };
    }
};

pub const FrameRead = struct {
    type: Str = "frame_read",
    tab_id: u64,
    pool: u64,
    frame_id: u64,
};

/// Optional command fields preserve omission (and explicit false or zero).
/// Serialize with std.json.Stringify option emit_null_optional_fields = false.
pub const HostMsg = struct {
    type: Str,
    pid: ?u32 = null,
    role: ?Str = null,
    prompts: ?bool = null,
    tab_lifecycle: ?bool = null,
    shm_frames: ?bool = null,
    texture: ?Str = null,
    texture_port: ?Str = null,
    tab_id: ?u64 = null,
    tab_ids: ?[]const u64 = null,
    url: ?Str = null,
    width_pt: ?f32 = null,
    height_pt: ?f32 = null,
    scale: ?f32 = null,
    focused: ?bool = null,
    context: ?BrowserContext = null,
    agent_driven: ?bool = null,
    isolated: ?bool = null,
    keep_alive: ?bool = null,
    active: ?bool = null,
    frozen: ?bool = null,
    ignore_cache: ?bool = null,
    factor: ?f64 = null,
    dark: ?bool = null,
    fps: ?u32 = null,
    language: ?Str = null,
    x: ?f32 = null,
    y: ?f32 = null,
    dx: ?f32 = null,
    dy: ?f32 = null,
    precise: ?bool = null,
    mods: ?u8 = null,
    leave: ?bool = null,
    button: ?Str = null,
    up: ?bool = null,
    clicks: ?u32 = null,
    down: ?bool = null,
    repeat: ?bool = null,
    raw: ?bool = null,
    physical: ?Str = null,
    text: ?Str = null,
    named: ?Str = null,
    commit: ?Str = null,
    preedit: ?Str = null,
    caret: ?i64 = null,
    cmd: ?Str = null,
    query: ?Str = null,
    forward: ?bool = null,
    match_case: ?bool = null,
    find_next: ?bool = null,
    clear_selection: ?bool = null,
    request_id: ?u64 = null,
    method: ?Str = null,
    params: ?std.json.Value = null,
    session_id: ?Str = null,
    pool: ?u64 = null,
    frame_id: ?u64 = null,
    id: ?u64 = null,
    accept: ?bool = null,
    allow: ?bool = null,
    dismiss: ?bool = null,
    persist: ?bool = null,
    path: ?Str = null,
    paths: ?[]const Str = null,
};

/// Parsed strings belong to the returned arena; call deinit() after use.
pub fn parseJson(comptime T: type, allocator: Allocator, line: Str) !std.json.Parsed(T) {
    return std.json.parseFromSlice(T, allocator, line, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
}

pub const PixelFormat = enum { rgba, bgra };
/// Format and stride describe the copied RGBA output, including for BGRA pools.
pub const Frame = struct { width: u32, height: u32, stride: usize, seq: u64, format: PixelFormat, pixels: []const u8 };

const Layout = struct {
    width: u32,
    height: u32,
    stride: usize,
    row: usize,
    slots: u32,
    slot_bytes: usize,
    total: usize,
    format: PixelFormat,

    fn from(msg: EngineMsg) !Layout {
        if (!std.mem.eql(u8, msg.type, "shm_pool")) return error.WrongEvent;
        if (msg.width == 0 or msg.height == 0 or msg.slots == 0 or msg.slot_bytes == 0) return error.InvalidGeometry;
        const row = std.math.mul(usize, msg.width, 4) catch return error.InvalidGeometry;
        const stride = if (msg.stride == 0) row else msg.stride;
        const slot_bytes = std.math.cast(usize, msg.slot_bytes) orelse return error.InvalidGeometry;
        const extent = std.math.mul(usize, stride, msg.height) catch return error.InvalidGeometry;
        const total = std.math.mul(usize, slot_bytes, msg.slots) catch return error.InvalidGeometry;
        if (stride < row or extent > slot_bytes or total > std.math.maxInt(isize)) return error.InvalidGeometry;
        const format = if (msg.pixel_fmt.len == 0) PixelFormat.rgba else std.meta.stringToEnum(PixelFormat, msg.pixel_fmt) orelse return error.InvalidFormat;
        return .{ .width = msg.width, .height = msg.height, .stride = stride, .row = row, .slots = msg.slots, .slot_bytes = slot_bytes, .total = total, .format = format };
    }
};

const Win = struct {
    extern "kernel32" fn OpenFileMappingW(u32, i32, [*:0]const u16) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn CreateFileMappingW(*anyopaque, ?*anyopaque, u32, u32, u32, [*:0]const u16) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn MapViewOfFile(*anyopaque, u32, u32, u32, usize) callconv(.winapi) ?[*]u8;
    extern "kernel32" fn UnmapViewOfFile([*]u8) callconv(.winapi) i32;
    extern "kernel32" fn CloseHandle(*anyopaque) callconv(.winapi) i32;
    extern "kernel32" fn GetLastError() callconv(.winapi) u32;
};

const Mapping = struct {
    bytes: []u8,
    handle: ?*anyopaque = null,
    // Only a Unix creator owns the backing path/name.
    owned_name: ?[:0]u8 = null,
    named: bool = false,
    allocator: Allocator,

    fn open(allocator: Allocator, name: Str, len: usize, create: bool, named: bool) !Mapping {
        if (name.len == 0 or std.mem.indexOfScalar(u8, name, 0) != null) return error.InvalidName;
        if (windows) {
            const wide = try std.unicode.utf8ToUtf16LeAllocZ(allocator, name);
            defer allocator.free(wide);
            const handle = if (create)
                Win.CreateFileMappingW(@ptrFromInt(std.math.maxInt(usize)), null, 4, @truncate(@as(u64, len) >> 32), @truncate(len), wide)
            else
                Win.OpenFileMappingW(4, 0, wide);
            const h = handle orelse return error.OpenMappingFailed;
            errdefer _ = Win.CloseHandle(h);
            if (create and Win.GetLastError() == 183) return error.NameInUse;
            const ptr = Win.MapViewOfFile(h, if (create) 6 else 4, 0, 0, len) orelse return error.MapViewFailed;
            return .{ .bytes = ptr[0..len], .handle = h, .allocator = allocator };
        }
        const c = std.c;
        const path = try allocator.dupeSentinel(u8, name, 0);
        errdefer allocator.free(path);
        const flags: c.O = if (create) .{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true } else .{};
        const fd = if (named)
            c.shm_open(path, @bitCast(flags), @as(c_uint, if (create) 0o600 else 0))
        else
            c.open(path, flags, @as(c_uint, 0o600));
        if (fd < 0) return error.OpenMappingFailed;
        defer _ = c.close(fd);
        errdefer if (create) unlink(path, named);
        if (create and c.ftruncate(fd, @intCast(len)) != 0) return error.ResizeFailed;
        const size = if (builtin.os.tag == .linux) c.lseek(fd, 0, c.SEEK.END) else size: {
            var stat: c.Stat = undefined;
            if (c.fstat(fd, &stat) != 0) return error.MappingTooSmall;
            break :size stat.size;
        };
        if (size < 0 or @as(u64, @intCast(size)) < len) return error.MappingTooSmall;
        const ptr = c.mmap(null, len, .{ .READ = true, .WRITE = create }, .{ .TYPE = .SHARED }, fd, 0);
        if (@intFromPtr(ptr) == std.math.maxInt(usize)) return error.MapViewFailed;
        if (!create) allocator.free(path);
        return .{ .bytes = @as([*]u8, @ptrCast(ptr))[0..len], .owned_name = if (create) path else null, .named = named, .allocator = allocator };
    }

    fn unlink(name: [:0]const u8, named: bool) void {
        _ = if (named) std.c.shm_unlink(name) else std.c.unlink(name);
    }

    fn close(self: *Mapping) void {
        if (self.bytes.len == 0) return;
        if (windows) {
            _ = Win.UnmapViewOfFile(self.bytes.ptr);
            _ = Win.CloseHandle(self.handle.?);
        } else {
            _ = std.c.munmap(@ptrCast(@alignCast(self.bytes.ptr)), self.bytes.len);
            if (self.owned_name) |path| {
                unlink(path, self.named);
                self.allocator.free(path);
            }
        }
        self.bytes = &.{};
        self.handle = null;
        self.owned_name = null;
    }
};

/// A surface holds one reader per awake tab. Pool numbers identify each
/// mapping even across resize, sleep, or a quick wake of the same tab.
pub const Readers = struct {
    by_tab: std.AutoHashMapUnmanaged(u64, Reader) = .empty,

    pub fn deinit(self: *Readers, a: Allocator) void {
        var it = self.by_tab.valueIterator();
        while (it.next()) |r| r.close();
        self.by_tab.deinit(a);
    }

    pub fn announce(self: *Readers, a: Allocator, msg: EngineMsg) !void {
        var next = try Reader.open(a, msg);
        errdefer next.close();
        const slot = try self.by_tab.getOrPut(a, msg.tab_id);
        if (slot.found_existing) slot.value_ptr.close();
        slot.value_ptr.* = next;
    }

    pub fn find(self: *Readers, msg: EngineMsg) ?*Reader {
        const r = self.by_tab.getPtr(msg.tab_id) orelse return null;
        return if (r.pool == msg.pool) r else null;
    }

    pub fn release(self: *Readers, msg: EngineMsg) void {
        const r = self.find(msg) orelse return;
        r.close();
        _ = self.by_tab.remove(msg.tab_id);
    }
};

pub const Reader = struct {
    mapping: Mapping,
    layout: Layout,
    tab_id: u64,
    pool: u64,
    selected: ?struct { slot: u32, seq: u64 } = null,
    last_seq: ?u64 = null,

    /// Open the named Windows section or the Unix file path from shm_pool.
    pub fn open(allocator: Allocator, msg: EngineMsg) !Reader {
        return init(allocator, msg, false);
    }

    /// For producers using POSIX shm_open names on Unix.
    pub fn openNamed(allocator: Allocator, msg: EngineMsg) !Reader {
        return init(allocator, msg, true);
    }

    fn init(allocator: Allocator, msg: EngineMsg, named: bool) !Reader {
        const layout = try Layout.from(msg);
        return .{ .mapping = try Mapping.open(allocator, msg.shm_name, layout.total, false, named), .layout = layout, .tab_id = msg.tab_id, .pool = msg.pool };
    }

    pub fn close(self: *Reader) void {
        self.mapping.close();
        self.selected = null;
    }

    /// Select exactly one completed publication. Copy or discard and acknowledge
    /// each event before selecting another. A rejected event invalidates selection.
    pub fn selectFrame(self: *Reader, msg: EngineMsg) !void {
        self.selected = null;
        if (self.mapping.bytes.len == 0) return error.Closed;
        if (!std.mem.eql(u8, msg.type, "shm_frame")) return error.WrongEvent;
        if (msg.pool != self.pool or msg.tab_id != self.tab_id) return error.WrongPool;
        if (msg.slot >= self.layout.slots) return error.InvalidSlot;
        if ((msg.width != 0 and msg.width != self.layout.width) or (msg.height != 0 and msg.height != self.layout.height)) return error.InvalidGeometry;
        self.selected = .{ .slot = msg.slot, .seq = msg.frame_id };
    }

    /// On success pixels borrow out_rgba until it is reused/deinitialized.
    /// On error, discard its contents. Null means no new published frame.
    pub fn tryReadFrame(self: *Reader, allocator: Allocator, out_rgba: *std.ArrayList(u8)) !?Frame {
        return self.tryReadFrameComparing(allocator, out_rgba, null);
    }

    /// Optionally compare against the initialized pixels already in out_rgba.
    /// Compare before overwriting each row so a second full frame isn't needed.
    /// A failed allocation keeps both the old pixels and the publication intact.
    pub fn tryReadFrameComparing(self: *Reader, allocator: Allocator, out_rgba: *std.ArrayList(u8), unchanged: ?*bool) !?Frame {
        if (self.mapping.bytes.len == 0) return error.Closed;
        const notice = self.selected orelse return null;
        if (self.last_seq) |seq| if (notice.seq <= seq) return null;
        const g = self.layout;
        const len = g.row * g.height;
        var equal = unchanged != null and out_rgba.items.len == len;
        if (out_rgba.capacity < len or out_rgba.capacity / 2 > len) {
            const pixels = try allocator.alloc(u8, len);
            out_rgba.deinit(allocator);
            out_rgba.* = .fromOwnedSlice(pixels);
            equal = false;
        } else {
            out_rgba.items.len = len;
        }
        const source = self.mapping.bytes[notice.slot * g.slot_bytes ..];
        for (0..g.height) |y| {
            const src = source[y * g.stride ..][0..g.row];
            const dst = out_rgba.items[y * g.row ..][0..g.row];
            if (g.format == .rgba) {
                if (equal and std.mem.eql(u8, dst, src)) continue;
                equal = false;
                @memcpy(dst, src);
            } else {
                var x: usize = 0;
                if (equal) {
                    while (x < g.width) : (x += 1) {
                        const pixel = rgba(src[x * 4 ..][0..4].*, .bgra);
                        if (!std.mem.eql(u8, dst[x * 4 ..][0..4], &pixel)) {
                            equal = false;
                            break;
                        }
                    }
                }
                for (x..g.width) |i| dst[i * 4 ..][0..4].* = rgba(src[i * 4 ..][0..4].*, .bgra);
            }
        }
        if (unchanged) |same| same.* = equal;
        const frame: Frame = .{ .width = g.width, .height = g.height, .stride = g.row, .seq = notice.seq, .format = .rgba, .pixels = out_rgba.items };
        self.last_seq = notice.seq;
        return frame;
    }

    /// Before acknowledgement, detect visible changes between the copy and a
    /// fresh read. The publication/ack lease guarantees stability for a conforming producer.
    pub fn verifyFrame(self: *const Reader, frame: Frame) !void {
        if (self.mapping.bytes.len == 0) return error.Closed;
        const notice = self.selected orelse return error.NoPublication;
        const g = self.layout;
        if (frame.seq != notice.seq or frame.width != g.width or frame.height != g.height or frame.stride != g.row or frame.format != .rgba or frame.pixels.len != g.row * g.height) return error.FrameChanged;
        const source = self.mapping.bytes[notice.slot * g.slot_bytes ..];
        for (0..g.height) |y| {
            const src = source[y * g.stride ..];
            const dst = frame.pixels[y * g.row ..];
            for (0..g.width) |x| {
                const mapped: *align(1) const volatile [4]u8 = @ptrCast(src[x * 4 ..].ptr);
                if (@as(u32, @bitCast(rgba(mapped.*, g.format))) != @as(u32, @bitCast(dst[x * 4 ..][0..4].*))) return error.FrameChanged;
            }
        }
    }

    fn rgba(p: [4]u8, format: PixelFormat) [4]u8 {
        return if (format == .bgra) .{ p[2], p[1], p[0], p[3] } else p;
    }
};

/// Raw producer used for fixtures. Finish writing a slot before issuing shm_frame.
pub const Writer = struct {
    mapping: Mapping,
    layout: Layout,

    pub fn create(allocator: Allocator, msg: EngineMsg) !Writer {
        return init(allocator, msg, false);
    }
    pub fn createNamed(allocator: Allocator, msg: EngineMsg) !Writer {
        return init(allocator, msg, true);
    }
    fn init(allocator: Allocator, msg: EngineMsg, named: bool) !Writer {
        const g = try Layout.from(msg);
        return .{ .mapping = try Mapping.open(allocator, msg.shm_name, g.total, true, named), .layout = g };
    }
    pub fn slot(self: *Writer, index: u32) ![]u8 {
        if (self.mapping.bytes.len == 0) return error.Closed;
        if (index >= self.layout.slots) return error.InvalidSlot;
        return self.mapping.bytes[index * self.layout.slot_bytes ..][0..self.layout.slot_bytes];
    }
    pub fn close(self: *Writer) void {
        self.mapping.close();
    }
};
