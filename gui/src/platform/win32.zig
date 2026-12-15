const std = @import("std");
const w = @import("win32");
const ui = @import("mod.zig");
const wide = std.unicode.utf8ToUtf16LeStringLiteral;
const a = std.heap.c_allocator;
const class = wide("KephalNativeZigWindow");

fn lo(v: anytype) u16 {
    return @truncate(@as(u64, @bitCast(v)));
}
fn hi(v: anytype) u16 {
    return @truncate(@as(u64, @bitCast(v)) >> 16);
}
fn signed(x: u16) i32 {
    return @as(i16, @bitCast(x));
}
fn point(lp: w.LPARAM) ui.Point {
    return .{ .x = signed(lo(lp)), .y = signed(hi(lp)) };
}
fn pressed(k: c_int) bool {
    return w.GetKeyState(k) < 0;
}

const appearance = @import("kit_appearance");
pub fn systemAppearance() appearance.Appearance {
    return appearance.detect();
}
pub fn systemPrefersDark() bool {
    return systemAppearance().dark;
}
pub fn now() i64 {
    var t: w.LARGE_INTEGER = undefined;
    _ = w.QueryPerformanceCounter(&t);
    return t.QuadPart;
}
pub fn tickMs() u64 {
    return w.GetTickCount64();
}
pub fn threadCpuNs() !u64 {
    var times: [4]w.FILETIME = undefined;
    if (w.GetThreadTimes(w.GetCurrentThread(), &times[0], &times[1], &times[2], &times[3]) == 0) return error.ThreadTimesUnavailable;
    const ticks100ns = (@as(u64, times[2].dwHighDateTime) << 32) + times[2].dwLowDateTime + (@as(u64, times[3].dwHighDateTime) << 32) + times[3].dwLowDateTime;
    return ticks100ns * 100;
}
pub fn sleepMs(ms: u32) void {
    w.Sleep(ms);
}
pub fn currentPid() u32 {
    return w.GetCurrentProcessId();
}
pub const ProcessWaiter = struct {
    handle: w.HANDLE = null,
    pub fn open(pid: u32) ProcessWaiter {
        return .{ .handle = w.OpenProcess(w.SYNCHRONIZE, 0, pid) };
    }
    pub fn wait(self: *ProcessWaiter, timeout_ms: u32) void {
        if (self.handle != null) _ = w.WaitForSingleObject(self.handle, timeout_ms);
    }
    pub fn close(self: *ProcessWaiter) void {
        if (self.handle != null) {
            _ = w.CloseHandle(self.handle);
            self.handle = null;
        }
    }
};
pub const ThreadInit = struct {
    initialized: bool = false,
    pub fn init() ThreadInit {
        return .{ .initialized = w.CoInitializeEx(null, w.COINIT_APARTMENTTHREADED) >= 0 };
    }
    pub fn deinit(self: *ThreadInit) void {
        if (self.initialized) {
            w.CoUninitialize();
            self.initialized = false;
        }
    }
};
pub fn windowsDirectory(alloc: std.mem.Allocator) ?[]u8 {
    var buf: [32768]u16 = undefined;
    const len = w.GetWindowsDirectoryW(&buf, buf.len);
    if (len == 0 or len >= buf.len) return null;
    return std.unicode.utf16LeToUtf8Alloc(alloc, buf[0..len]) catch null;
}
pub fn selectPath(alloc: std.mem.Allocator, window: ?*Window, kind: ui.PathKind) !?[]u8 {
    var buffer: [32768]u16 = @splat(0);
    const hwnd = if (window) |wnd| wnd.hwnd else null;
    if (kind == .directory) {
        var info = w.BROWSEINFOW{ .hwndOwner = hwnd, .ulFlags = w.BIF_RETURNONLYFSDIRS | w.BIF_NEWDIALOGSTYLE };
        const pidl = w.SHBrowseForFolderW(&info) orelse return null;
        defer w.CoTaskMemFree(pidl);
        if (w.SHGetPathFromIDListW(pidl, &buffer) == 0) return error.InvalidFolder;
    } else {
        var dialog = w.OPENFILENAMEW{
            .lStructSize = @sizeOf(w.OPENFILENAMEW),
            .hwndOwner = hwnd,
            .lpstrFile = &buffer,
            .nMaxFile = buffer.len,
            .Flags = w.OFN_NOCHANGEDIR | w.OFN_PATHMUSTEXIST,
        };
        if (kind == .new_directory) {
            dialog.lpstrTitle = wide("New project folder");
            if (w.GetSaveFileNameW(&dialog) == 0) return null;
        } else {
            dialog.Flags |= w.OFN_FILEMUSTEXIST;
            if (w.GetOpenFileNameW(&dialog) == 0) return null;
        }
    }
    return try std.unicode.utf16LeToUtf8Alloc(alloc, std.mem.sliceTo(&buffer, 0));
}
pub fn selectFiles(alloc: std.mem.Allocator, window: ?*Window) ![][]u8 {
    var buffer: [65536]u16 = @splat(0);
    const hwnd = if (window) |wnd| wnd.hwnd else null;
    var dialog = w.OPENFILENAMEW{
        .lStructSize = @sizeOf(w.OPENFILENAMEW),
        .hwndOwner = hwnd,
        .lpstrFile = &buffer,
        .nMaxFile = buffer.len,
        .Flags = w.OFN_NOCHANGEDIR | w.OFN_PATHMUSTEXIST | w.OFN_FILEMUSTEXIST | w.OFN_ALLOWMULTISELECT | w.OFN_EXPLORER,
    };
    if (w.GetOpenFileNameW(&dialog) == 0) return &.{};
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |p| alloc.free(p);
        out.deinit(alloc);
    }
    var pos: usize = 0;
    const first_end = std.mem.indexOfScalar(u16, buffer[pos..], 0) orelse return &.{};
    if (first_end == 0) return &.{};
    const dir_or_file = try std.unicode.utf16LeToUtf8Alloc(alloc, buffer[0..first_end]);
    pos = first_end + 1;
    if (pos >= buffer.len or buffer[pos] == 0) {
        try out.append(alloc, dir_or_file);
        return try out.toOwnedSlice(alloc);
    }
    defer alloc.free(dir_or_file);
    while (pos < buffer.len and buffer[pos] != 0) {
        const rel = std.mem.indexOfScalar(u16, buffer[pos..], 0) orelse break;
        if (rel == 0) break;
        const name = try std.unicode.utf16LeToUtf8Alloc(alloc, buffer[pos .. pos + rel]);
        defer alloc.free(name);
        try out.append(alloc, try std.fs.path.join(alloc, &.{ dir_or_file, name }));
        pos += rel + 1;
    }
    return try out.toOwnedSlice(alloc);
}
pub fn openUrl(alloc: std.mem.Allocator, url: []const u8) !void {
    const path = try std.unicode.utf8ToUtf16LeAllocZ(alloc, url);
    defer alloc.free(path);
    if (@intFromPtr(w.ShellExecuteW(null, wide("open"), path, null, null, w.SW_SHOWNORMAL)) <= 32) return error.OpenLinkFailed;
}
pub fn openPath(alloc: std.mem.Allocator, path: []const u8) !void {
    return openUrl(alloc, path);
}
pub fn revealPath(alloc: std.mem.Allocator, path: []const u8) !void {
    const arg = try std.fmt.allocPrint(alloc, "/select,\"{s}\"", .{path});
    defer alloc.free(arg);
    const warg = try std.unicode.utf8ToUtf16LeAllocZ(alloc, arg);
    defer alloc.free(warg);
    if (@intFromPtr(w.ShellExecuteW(null, wide("open"), wide("explorer.exe"), warg, null, w.SW_SHOWNORMAL)) <= 32) return error.OpenLinkFailed;
}
const max_clipboard_png_bytes: usize = 64 * 1024 * 1024;
const max_clipboard_dib_bytes: usize = 256 * 1024 * 1024;
const max_clipboard_image_edge: u32 = 16384;
const max_clipboard_image_pixels: u64 = 64_000_000;
const bi_alphabitfields: u32 = 6;
const png_signature = "\x89PNG\r\n\x1a\n";

var png_clipboard_fmt: std.atomic.Value(u32) = .init(0);

fn pngClipboardFormat() u32 {
    const cached = png_clipboard_fmt.load(.acquire);
    if (cached != 0) return cached;
    const fmt = w.RegisterClipboardFormatW(wide("PNG"));
    if (fmt != 0) png_clipboard_fmt.store(fmt, .release);
    return fmt;
}

fn openClipboardWithRetry(hwnd: w.HWND) bool {
    var attempt: usize = 0;
    while (attempt < 5) : (attempt += 1) {
        if (w.OpenClipboard(hwnd) != 0) return true;
        w.Sleep(2);
    }
    return false;
}

fn systemWheelLines() u32 {
    var lines: w.UINT = 3;
    if (w.SystemParametersInfoW(w.SPI_GETWHEELSCROLLLINES, 0, &lines, 0) == 0) return 3;
    if (lines == 0xFFFFFFFF) return 12;
    return std.math.clamp(lines, 1, 12);
}

fn isClipboardImageExt(path: []const u8) bool {
    const ext = std.fs.path.extension(path);
    inline for (.{ ".png", ".jpg", ".jpeg", ".webp", ".gif", ".bmp", ".tif", ".tiff", ".ico" }) |known| {
        if (std.ascii.eqlIgnoreCase(ext, known)) return true;
    }
    return false;
}

fn readClipboardDropPaths(alloc: std.mem.Allocator) ![][]u8 {
    const block = w.GetClipboardData(w.CF_HDROP) orelse return &.{};
    const hdrop: w.HDROP = @ptrCast(@alignCast(block));
    const count = w.DragQueryFileW(hdrop, 0xffffffff, null, 0);
    if (count == 0) return &.{};
    const limit = @min(count, 64);
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |p| alloc.free(p);
        out.deinit(alloc);
    }
    var idx: u32 = 0;
    while (idx < limit) : (idx += 1) {
        const n = w.DragQueryFileW(hdrop, idx, null, 0);
        if (n == 0 or n > 32767) continue;
        const buf = try alloc.alloc(u16, n + 1);
        defer alloc.free(buf);
        const got = w.DragQueryFileW(hdrop, idx, buf.ptr, n + 1);
        if (got == 0) continue;
        const utf8 = std.unicode.utf16LeToUtf8Alloc(alloc, buf[0..got]) catch continue;
        if (utf8.len == 0) {
            alloc.free(utf8);
            continue;
        }
        var dup = false;
        for (out.items) |existing| {
            if (std.mem.eql(u8, existing, utf8)) {
                dup = true;
                break;
            }
        }
        if (dup) {
            alloc.free(utf8);
            continue;
        }
        try out.append(alloc, utf8);
    }
    return try out.toOwnedSlice(alloc);
}

fn firstClipboardImageDropPath(alloc: std.mem.Allocator) ?[]u8 {
    const block = w.GetClipboardData(w.CF_HDROP) orelse return null;
    const hdrop: w.HDROP = @ptrCast(@alignCast(block));
    const count = w.DragQueryFileW(hdrop, 0xffffffff, null, 0);
    const limit = @min(count, 64);
    var idx: u32 = 0;
    while (idx < limit) : (idx += 1) {
        const n = w.DragQueryFileW(hdrop, idx, null, 0);
        if (n == 0 or n > 32767) continue;
        const buf = alloc.alloc(u16, n + 1) catch return null;
        defer alloc.free(buf);
        const got = w.DragQueryFileW(hdrop, idx, buf.ptr, n + 1);
        if (got == 0) continue;
        const utf8 = std.unicode.utf16LeToUtf8Alloc(alloc, buf[0..got]) catch continue;
        if (isClipboardImageExt(utf8)) return utf8;
        alloc.free(utf8);
    }
    return null;
}

fn readClipboardBytes(alloc: std.mem.Allocator, fmt: u32, max_bytes: usize) ?[]u8 {
    const block = w.GetClipboardData(fmt) orelse return null;
    const size = w.GlobalSize(block);
    if (size == 0 or size > max_bytes) return null;
    const ptr = w.GlobalLock(block) orelse return null;
    defer _ = w.GlobalUnlock(block);
    const src: [*]const u8 = @ptrCast(ptr);
    return alloc.dupe(u8, src[0..size]) catch null;
}

fn trimPngToIend(bytes: []const u8) ?[]const u8 {
    if (bytes.len < png_signature.len + 12 or !std.mem.startsWith(u8, bytes, png_signature)) return null;
    var pos: usize = png_signature.len;
    while (pos + 12 <= bytes.len) {
        const chunk_len: usize = std.mem.readInt(u32, bytes[pos..][0..4], .big);
        const chunk_type = bytes[pos + 4 ..][0..4];
        const next = std.math.add(usize, pos + 12, chunk_len) catch return null;
        if (next > bytes.len) return null;
        pos = next;
        if (std.mem.eql(u8, chunk_type, "IEND")) return bytes[0..pos];
    }
    return null;
}

fn writePngChunk(writer: *std.Io.Writer, chunk_type: *const [4]u8, payload: []const u8) !void {
    var len_be: [4]u8 = undefined;
    std.mem.writeInt(u32, &len_be, @intCast(payload.len), .big);
    try writer.writeAll(&len_be);
    try writer.writeAll(chunk_type);
    try writer.writeAll(payload);
    var crc = std.hash.Crc32.init();
    crc.update(chunk_type);
    crc.update(payload);
    var crc_be: [4]u8 = undefined;
    std.mem.writeInt(u32, &crc_be, crc.final(), .big);
    try writer.writeAll(&crc_be);
}

fn encodeRgbaToPng(alloc: std.mem.Allocator, width: u32, height: u32, rgba: []const u8) ![]u8 {
    const row_bytes: usize = @as(usize, width) * 4;
    if (width == 0 or height == 0 or rgba.len < row_bytes * @as(usize, height)) return error.InvalidImage;

    const window = try alloc.alloc(u8, std.compress.flate.max_window_len);
    defer alloc.free(window);
    const filtered_row = try alloc.alloc(u8, row_bytes + 1);
    defer alloc.free(filtered_row);

    var idat = try std.Io.Writer.Allocating.initCapacity(alloc, 4096);
    defer idat.deinit();
    var deflate = try std.compress.flate.Compress.init(&idat.writer, window, .zlib, .fastest);
    for (0..height) |y| {
        const row = rgba[y * row_bytes ..][0..row_bytes];
        filtered_row[0] = 1; // PNG Sub filter for fast, compact UI screenshot compression
        @memcpy(filtered_row[1..5], row[0..4]);
        var i: usize = 4;
        while (i < row_bytes) : (i += 1) {
            filtered_row[1 + i] = row[i] -% row[i - 4];
        }
        try deflate.writer.writeAll(filtered_row);
    }
    try deflate.finish();

    const compressed = idat.written();
    var png = try std.Io.Writer.Allocating.initCapacity(alloc, compressed.len + 64);
    errdefer png.deinit();
    try png.writer.writeAll(png_signature);
    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], width, .big);
    std.mem.writeInt(u32, ihdr[4..8], height, .big);
    ihdr[8] = 8; // 8-bit depth
    ihdr[9] = 6; // RGBA
    ihdr[10] = 0; // deflate
    ihdr[11] = 0; // standard filter
    ihdr[12] = 0; // non-interlaced
    try writePngChunk(&png.writer, "IHDR", &ihdr);
    try writePngChunk(&png.writer, "IDAT", compressed);
    try writePngChunk(&png.writer, "IEND", &.{});
    return try png.toOwnedSlice();
}

fn extractMaskChannel(px: u32, mask: u32) u8 {
    if (mask == 0) return 0;
    const shift: u5 = @intCast(@ctz(mask));
    const max_val: u32 = mask >> shift;
    if (max_val == 0) return 0;
    const val: u32 = (px & mask) >> shift;
    if (max_val == 255) return @intCast(val);
    return @intCast((@as(u64, val) * 255 + max_val / 2) / max_val);
}

fn dibToPngAlloc(alloc: std.mem.Allocator, dib: []const u8) !?[]u8 {
    if (dib.len < 40) return null;
    const header_size: usize = std.mem.readInt(u32, dib[0..4], .little);
    if (header_size < 40 or header_size > dib.len) return null;

    const raw_w = std.mem.readInt(i32, dib[4..8], .little);
    const raw_h = std.mem.readInt(i32, dib[8..12], .little);
    if (raw_w <= 0 or raw_h == 0) return null;
    const top_down = raw_h < 0;
    const abs_h: u64 = @abs(@as(i64, raw_h));
    if (raw_w > max_clipboard_image_edge or abs_h > max_clipboard_image_edge) return null;
    const width: u32 = @intCast(raw_w);
    const height: u32 = @intCast(abs_h);
    const pixel_count: u64 = @as(u64, width) * @as(u64, height);
    if (pixel_count == 0 or pixel_count > max_clipboard_image_pixels) return null;

    const bpp = std.mem.readInt(u16, dib[14..16], .little);
    const compression = std.mem.readInt(u32, dib[16..20], .little);
    const clr_used: usize = std.mem.readInt(u32, dib[32..36], .little);
    if (bpp != 32 and bpp != 24 and bpp != 16 and bpp != 8) return null;
    if (compression != w.BI_RGB and compression != w.BI_BITFIELDS and compression != bi_alphabitfields) return null;
    if ((compression == w.BI_BITFIELDS or compression == bi_alphabitfields) and bpp != 32 and bpp != 16) return null;

    var r_mask: u32 = if (bpp == 16) 0x7C00 else 0x00FF0000;
    var g_mask: u32 = if (bpp == 16) 0x03E0 else 0x0000FF00;
    var b_mask: u32 = if (bpp == 16) 0x001F else 0x000000FF;
    var a_mask: u32 = if (bpp == 32) 0xFF000000 else 0;

    var extra_mask_bytes: usize = 0;
    if (compression == w.BI_BITFIELDS or compression == bi_alphabitfields) {
        const mask_count: usize = if (compression == bi_alphabitfields) 4 else 3;
        if (header_size == 40) {
            extra_mask_bytes = mask_count * 4;
            if (header_size + extra_mask_bytes > dib.len) return null;
            r_mask = std.mem.readInt(u32, dib[40..44], .little);
            g_mask = std.mem.readInt(u32, dib[44..48], .little);
            b_mask = std.mem.readInt(u32, dib[48..52], .little);
            a_mask = if (mask_count == 4) std.mem.readInt(u32, dib[52..56], .little) else 0;
        } else if (header_size >= 52) {
            r_mask = std.mem.readInt(u32, dib[40..44], .little);
            g_mask = std.mem.readInt(u32, dib[44..48], .little);
            b_mask = std.mem.readInt(u32, dib[48..52], .little);
            a_mask = if (header_size >= 56) std.mem.readInt(u32, dib[52..56], .little) else 0;
        } else return null;
    }

    const stride: usize = ((@as(usize, width) * bpp + 31) / 32) * 4;
    const pixel_bytes: usize = std.math.mul(usize, stride, height) catch return null;
    var pixel_offset: usize = header_size + extra_mask_bytes;
    const palette_offset = pixel_offset;
    var palette_entries: usize = 0;
    if (bpp == 8) {
        palette_entries = if (clr_used != 0) @min(clr_used, 256) else 256;
        pixel_offset = std.math.add(usize, pixel_offset, palette_entries * 4) catch return null;
    } else if (clr_used != 0) {
        const pal_bytes = std.math.mul(usize, clr_used, 4) catch 0;
        if (pal_bytes > 0 and pixel_offset + pal_bytes + pixel_bytes <= dib.len) {
            pixel_offset += pal_bytes;
        }
    }
    // Windows CF_DIB -> CF_DIBV5 clipboard synthesis can leave 12 duplicate mask bytes after the header.
    if (header_size >= 52 and (compression == w.BI_BITFIELDS or compression == bi_alphabitfields) and
        pixel_offset + 12 + pixel_bytes == dib.len and
        std.mem.eql(u8, dib[40..52], dib[pixel_offset..][0..12]))
    {
        pixel_offset += 12;
    }
    const end_offset = std.math.add(usize, pixel_offset, pixel_bytes) catch return null;
    if (end_offset > dib.len) return null;

    const rgba = try alloc.alloc(u8, @intCast(pixel_count * 4));
    defer alloc.free(rgba);
    const pixels = dib[pixel_offset..end_offset];
    const palette = if (palette_entries > 0) dib[palette_offset .. palette_offset + palette_entries * 4] else &.{};
    var any_alpha = false;
    const use_bitfields = compression == w.BI_BITFIELDS or compression == bi_alphabitfields;

    for (0..height) |y| {
        const src_y = if (top_down) y else (height - 1 - y);
        const src_row = pixels[src_y * stride ..][0..stride];
        const dst_row = rgba[y * @as(usize, width) * 4 ..][0 .. @as(usize, width) * 4];
        switch (bpp) {
            32 => {
                if (!use_bitfields) {
                    for (0..width) |x| {
                        const s = x * 4;
                        const alpha = src_row[s + 3];
                        if (alpha != 0) any_alpha = true;
                        dst_row[s + 0] = src_row[s + 2];
                        dst_row[s + 1] = src_row[s + 1];
                        dst_row[s + 2] = src_row[s + 0];
                        dst_row[s + 3] = alpha;
                    }
                } else {
                    for (0..width) |x| {
                        const s = x * 4;
                        const px = std.mem.readInt(u32, src_row[s..][0..4], .little);
                        const alpha: u8 = if (a_mask != 0) extractMaskChannel(px, a_mask) else 255;
                        if (a_mask != 0 and alpha != 0) any_alpha = true;
                        dst_row[s + 0] = extractMaskChannel(px, r_mask);
                        dst_row[s + 1] = extractMaskChannel(px, g_mask);
                        dst_row[s + 2] = extractMaskChannel(px, b_mask);
                        dst_row[s + 3] = alpha;
                    }
                }
            },
            24 => {
                for (0..width) |x| {
                    const s = x * 3;
                    const d = x * 4;
                    dst_row[d + 0] = src_row[s + 2];
                    dst_row[d + 1] = src_row[s + 1];
                    dst_row[d + 2] = src_row[s + 0];
                    dst_row[d + 3] = 255;
                }
            },
            16 => {
                for (0..width) |x| {
                    const s = x * 2;
                    const d = x * 4;
                    const px: u32 = std.mem.readInt(u16, src_row[s..][0..2], .little);
                    const alpha: u8 = if (a_mask != 0) extractMaskChannel(px, a_mask) else 255;
                    if (a_mask != 0 and alpha != 0) any_alpha = true;
                    dst_row[d + 0] = extractMaskChannel(px, r_mask);
                    dst_row[d + 1] = extractMaskChannel(px, g_mask);
                    dst_row[d + 2] = extractMaskChannel(px, b_mask);
                    dst_row[d + 3] = alpha;
                }
            },
            8 => {
                for (0..width) |x| {
                    const d = x * 4;
                    const idx: usize = src_row[x];
                    if (idx < palette_entries) {
                        const p = idx * 4;
                        dst_row[d + 0] = palette[p + 2];
                        dst_row[d + 1] = palette[p + 1];
                        dst_row[d + 2] = palette[p + 0];
                        dst_row[d + 3] = 255;
                    } else {
                        dst_row[d..][0..4].* = .{ 0, 0, 0, 255 };
                    }
                }
            },
            else => return null,
        }
    }

    // PrintScreen, GDI BitBlt, and Paint frequently write 0x00 in the unused alpha byte
    // of 32bpp CF_DIB screenshots. Treat an all-zero alpha channel as fully opaque.
    if (((bpp == 32 and (!use_bitfields or a_mask != 0)) or (bpp == 16 and a_mask != 0)) and !any_alpha) {
        var i: usize = 3;
        while (i < rgba.len) : (i += 4) rgba[i] = 255;
    }

    return try encodeRgbaToPng(alloc, width, height, rgba);
}

const ClipboardWic = struct {
    extern "kernel32" fn LoadLibraryExW([*:0]const u16, ?*anyopaque, u32) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn FreeLibrary(*anyopaque) callconv(.winapi) i32;
    extern "kernel32" fn GetProcAddress(*anyopaque, [*:0]const u8) callconv(.winapi) ?*anyopaque;
    extern "ole32" fn CoInitializeEx(?*anyopaque, u32) callconv(.winapi) i32;
    extern "ole32" fn CoUninitialize() callconv(.winapi) void;

    const Guid = std.os.windows.GUID;
    const rgba32 = Guid.parse("{f5c7ad2d-6a8d-43dd-a7a8-a29935261ae9}");
    const Com = extern struct {
        vtable: [*]const *const anyopaque,
        fn method(self: *Com, comptime index: usize, comptime T: type) T {
            return @ptrCast(self.vtable[index]);
        }
        fn release(self: *Com) void {
            _ = self.method(2, *const fn (*Com) callconv(.winapi) u32)(self);
        }
    };
    const Factory = *const fn (u32, **Com) callconv(.winapi) i32;
    const Convert = *const fn (*const Guid, *Com, **Com) callconv(.winapi) i32;
    const CreateStream = *const fn (*Com, **Com) callconv(.winapi) i32;
    const InitMemory = *const fn (*Com, [*]const u8, u32) callconv(.winapi) i32;
    const DecodeStream = *const fn (*Com, *Com, ?*const Guid, u32, **Com) callconv(.winapi) i32;
    const GetFrame = *const fn (*Com, u32, **Com) callconv(.winapi) i32;
    const GetSize = *const fn (*Com, *u32, *u32) callconv(.winapi) i32;
    const CopyPixels = *const fn (*Com, ?*const anyopaque, u32, u32, [*]u8) callconv(.winapi) i32;
};

fn decodeWicImageToPng(alloc: std.mem.Allocator, bytes: []const u8) !?[]u8 {
    if (bytes.len == 0 or bytes.len > std.math.maxInt(u32)) return null;
    const apartment = ClipboardWic.CoInitializeEx(null, 0);
    if (apartment < 0 and @as(u32, @bitCast(apartment)) != 0x80010106) return null;
    defer if (apartment >= 0) ClipboardWic.CoUninitialize();
    const lib = ClipboardWic.LoadLibraryExW(wide("windowscodecs.dll"), null, 0x800) orelse return null;
    defer _ = ClipboardWic.FreeLibrary(lib);
    const factory_fn: ClipboardWic.Factory = @ptrCast(ClipboardWic.GetProcAddress(lib, "WICCreateImagingFactory_Proxy") orelse return null);
    const convert_fn: ClipboardWic.Convert = @ptrCast(ClipboardWic.GetProcAddress(lib, "WICConvertBitmapSource") orelse return null);
    var factory: *ClipboardWic.Com = undefined;
    if (factory_fn(0x0236, &factory) < 0) return null;
    defer factory.release();
    var stream: *ClipboardWic.Com = undefined;
    if (factory.method(14, ClipboardWic.CreateStream)(factory, &stream) < 0) return null;
    defer stream.release();
    if (stream.method(16, ClipboardWic.InitMemory)(stream, bytes.ptr, @intCast(bytes.len)) < 0) return null;
    var decoder: *ClipboardWic.Com = undefined;
    if (factory.method(4, ClipboardWic.DecodeStream)(factory, stream, null, 0, &decoder) < 0) return null;
    defer decoder.release();
    var frame: *ClipboardWic.Com = undefined;
    if (decoder.method(13, ClipboardWic.GetFrame)(decoder, 0, &frame) < 0) return null;
    defer frame.release();
    var width: u32 = 0;
    var height: u32 = 0;
    if (frame.method(3, ClipboardWic.GetSize)(frame, &width, &height) < 0) return null;
    if (width == 0 or height == 0 or width > max_clipboard_image_edge or height > max_clipboard_image_edge) return null;
    const pixel_count: u64 = @as(u64, width) * @as(u64, height);
    if (pixel_count > max_clipboard_image_pixels) return null;
    var source: *ClipboardWic.Com = undefined;
    if (convert_fn(&ClipboardWic.rgba32, frame, &source) < 0) return null;
    defer source.release();
    const rgba = try alloc.alloc(u8, @intCast(pixel_count * 4));
    defer alloc.free(rgba);
    if (source.method(7, ClipboardWic.CopyPixels)(source, null, width * 4, @intCast(rgba.len), rgba.ptr) < 0) return null;
    return try encodeRgbaToPng(alloc, width, height, rgba);
}

pub fn clipboardHasFiles(window: ?*Window) bool {
    if (w.IsClipboardFormatAvailable(w.CF_HDROP) == 0) return false;
    const hwnd = if (window) |wnd| wnd.hwnd else null;
    if (!openClipboardWithRetry(hwnd)) return false;
    defer _ = w.CloseClipboard();
    const block = w.GetClipboardData(w.CF_HDROP) orelse return false;
    const hdrop: w.HDROP = @ptrCast(@alignCast(block));
    return w.DragQueryFileW(hdrop, 0xffffffff, null, 0) > 0;
}

pub fn clipboardReadFiles(alloc: std.mem.Allocator, window: ?*Window) ![][]u8 {
    if (w.IsClipboardFormatAvailable(w.CF_HDROP) == 0) return &.{};
    const hwnd = if (window) |wnd| wnd.hwnd else null;
    if (!openClipboardWithRetry(hwnd)) return &.{};
    defer _ = w.CloseClipboard();
    return readClipboardDropPaths(alloc);
}

pub fn clipboardHasImage(window: ?*Window) bool {
    const png_fmt = pngClipboardFormat();
    if (png_fmt != 0 and w.IsClipboardFormatAvailable(png_fmt) != 0) return true;
    if (w.IsClipboardFormatAvailable(w.CF_DIBV5) != 0) return true;
    if (w.IsClipboardFormatAvailable(w.CF_DIB) != 0) return true;
    if (w.IsClipboardFormatAvailable(w.CF_HDROP) != 0) {
        const hwnd = if (window) |wnd| wnd.hwnd else null;
        if (!openClipboardWithRetry(hwnd)) return false;
        defer _ = w.CloseClipboard();
        if (firstClipboardImageDropPath(a)) |path| {
            a.free(path);
            return true;
        }
    }
    return false;
}

pub fn clipboardReadImagePng(alloc: std.mem.Allocator, window: ?*Window) !?[]u8 {
    const hwnd = if (window) |wnd| wnd.hwnd else null;
    const png_fmt = pngClipboardFormat();
    var raw_png: ?[]u8 = null;
    var raw_dib: ?[]u8 = null;
    var drop_path: ?[]u8 = null;
    defer {
        if (raw_png) |buf| alloc.free(buf);
        if (raw_dib) |buf| alloc.free(buf);
        if (drop_path) |p| alloc.free(p);
    }

    // Copy raw clipboard bytes and close the clipboard immediately before any decode/encode.
    {
        if (!openClipboardWithRetry(hwnd)) return null;
        defer _ = w.CloseClipboard();
        if (png_fmt != 0) {
            if (readClipboardBytes(alloc, png_fmt, max_clipboard_png_bytes)) |buf| {
                raw_png = buf;
            }
        }
        if (raw_png == null) {
            if (readClipboardBytes(alloc, w.CF_DIBV5, max_clipboard_dib_bytes)) |buf| {
                raw_dib = buf;
            } else if (readClipboardBytes(alloc, w.CF_DIB, max_clipboard_dib_bytes)) |buf| {
                raw_dib = buf;
            }
        }
        if (raw_png == null and raw_dib == null) {
            drop_path = firstClipboardImageDropPath(alloc);
        }
    }

    if (raw_png) |buf| {
        if (trimPngToIend(buf)) |trimmed| {
            if (trimmed.len == buf.len) {
                raw_png = null;
                return buf;
            }
            return try alloc.dupe(u8, trimmed);
        }
    }
    if (raw_dib) |dib| {
        if (try dibToPngAlloc(alloc, dib)) |png| return png;
    }
    if (drop_path) |path| {
        var threaded = std.Io.Threaded.init(alloc, .{});
        defer threaded.deinit();
        const file_bytes = std.Io.Dir.cwd().readFileAlloc(threaded.io(), path, alloc, .limited(max_clipboard_png_bytes)) catch return null;
        defer alloc.free(file_bytes);
        if (trimPngToIend(file_bytes)) |trimmed| {
            return try alloc.dupe(u8, trimmed);
        }
        return try decodeWicImageToPng(alloc, file_bytes);
    }
    return null;
}
const WinSpinLock = struct {
    locked: std.atomic.Value(bool) = .init(false),
    fn lock(self: *WinSpinLock) void {
        while (self.locked.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
            std.atomic.spinLoopHint();
        }
    }
    fn unlock(self: *WinSpinLock) void {
        self.locked.store(false, .release);
    }
};

var win_notify_mu: WinSpinLock = .{};
var win_notify_window: ?*Window = null;
var win_notify_ctx: ?*anyopaque = null;
var win_notify_outcome: ?ui.NotifyOutcomeFn = null;

pub fn setNotificationHandlers(window: ?*Window, ctx: ?*anyopaque, on_outcome: ?ui.NotifyOutcomeFn, _: ?ui.NotifyClickFn) void {
    win_notify_mu.lock();
    defer win_notify_mu.unlock();
    win_notify_window = window;
    win_notify_ctx = ctx;
    win_notify_outcome = on_outcome;
}

fn reportWinNotify(tag: u64, outcome: ui.NotifyOutcome) void {
    win_notify_mu.lock();
    const cb = win_notify_outcome;
    const ctx = win_notify_ctx;
    const wnd = win_notify_window;
    win_notify_mu.unlock();
    if (cb) |f| f(ctx, tag, outcome);
    if (wnd) |win| win.postWake();
}

const WinNotifyJob = struct {
    title: []u8,
    body: []u8,
    silent: bool,
    tag: u64,
};

fn escapePsSingle(alloc: std.mem.Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    for (s) |ch| {
        if (ch == '\'') {
            try out.appendSlice(alloc, "''");
        } else if (ch == '\r' or ch == '\n') {
            try out.append(alloc, ' ');
        } else {
            try out.append(alloc, ch);
        }
    }
    return try out.toOwnedSlice(alloc);
}

fn runWinNotify(job: *WinNotifyJob) void {
    const alloc = std.heap.c_allocator;
    defer {
        alloc.free(job.title);
        alloc.free(job.body);
        alloc.destroy(job);
    }
    const ok = blk: {
        const t_esc = escapePsSingle(alloc, job.title) catch break :blk false;
        defer alloc.free(t_esc);
        const b_esc = escapePsSingle(alloc, job.body) catch break :blk false;
        defer alloc.free(b_esc);
        const audio_xml = if (job.silent) "<audio silent=\"true\"/>" else "";
        const script = std.fmt.allocPrint(
            alloc,
            "$ErrorActionPreference='Stop';" ++
                "[Windows.UI.Notifications.ToastNotificationManager,Windows.UI.Notifications,ContentType=WindowsRuntime]|Out-Null;" ++
                "[Windows.Data.Xml.Dom.XmlDocument,Windows.Data.Xml.Dom.XmlDocument,ContentType=WindowsRuntime]|Out-Null;" ++
                "$xml=New-Object Windows.Data.Xml.Dom.XmlDocument;" ++
                "$xml.LoadXml('<toast><visual><binding template=\"ToastText02\"><text id=\"1\"></text><text id=\"2\"></text></binding></visual>{s}</toast>');" ++
                "$nodes=$xml.GetElementsByTagName('text');" ++
                "$nodes.Item(0).AppendChild($xml.CreateTextNode('{s}'))|Out-Null;" ++
                "$nodes.Item(1).AppendChild($xml.CreateTextNode('{s}'))|Out-Null;" ++
                "$toast=[Windows.UI.Notifications.ToastNotification]::new($xml);" ++
                "[Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier('Kephal').Show($toast)",
            .{ audio_xml, t_esc, b_esc },
        ) catch break :blk false;
        defer alloc.free(script);
        const utf16 = std.unicode.utf8ToUtf16LeAlloc(alloc, script) catch break :blk false;
        defer alloc.free(utf16);
        const raw_bytes = std.mem.sliceAsBytes(utf16);
        const enc_len = std.base64.standard.Encoder.calcSize(raw_bytes.len);
        const encoded = alloc.alloc(u8, enc_len) catch break :blk false;
        defer alloc.free(encoded);
        _ = std.base64.standard.Encoder.encode(encoded, raw_bytes);
        var threaded = std.Io.Threaded.init(alloc, .{});
        defer threaded.deinit();
        const res = std.process.run(alloc, threaded.io(), .{
            .argv = &.{ "powershell.exe", "-NoProfile", "-NonInteractive", "-WindowStyle", "Hidden", "-EncodedCommand", encoded },
            .create_no_window = true,
        }) catch break :blk false;
        defer alloc.free(res.stdout);
        defer alloc.free(res.stderr);
        break :blk res.term.success();
    };
    reportWinNotify(job.tag, if (ok) .ok else .unavailable);
}

pub fn notifyAsync(_: std.mem.Allocator, spec: ui.NotifySpec, tag: u64) void {
    const alloc = std.heap.c_allocator;
    const job = alloc.create(WinNotifyJob) catch {
        reportWinNotify(tag, .unavailable);
        return;
    };
    const title_src = if (spec.title.len > 0) spec.title else "Kephal";
    const body_owned = if (spec.subtitle.len > 0 and spec.body.len > 0)
        std.fmt.allocPrint(alloc, "{s} — {s}", .{ spec.subtitle, spec.body }) catch null
    else if (spec.subtitle.len > 0)
        alloc.dupe(u8, spec.subtitle) catch null
    else
        alloc.dupe(u8, spec.body) catch null;
    const title_owned = alloc.dupe(u8, title_src) catch null;
    if (title_owned == null or body_owned == null) {
        if (title_owned) |t| alloc.free(t);
        if (body_owned) |b| alloc.free(b);
        alloc.destroy(job);
        reportWinNotify(tag, .unavailable);
        return;
    }
    job.* = .{ .title = title_owned.?, .body = body_owned.?, .silent = spec.silent, .tag = tag };
    const thread = std.Thread.spawn(.{}, runWinNotify, .{job}) catch {
        alloc.free(job.title);
        alloc.free(job.body);
        alloc.destroy(job);
        reportWinNotify(tag, .unavailable);
        return;
    };
    thread.detach();
}
pub fn enumerateFontFamilies(alloc: std.mem.Allocator) ![]const []const u8 {
    var system = try ui.directwrite.System.init();
    defer system.deinit();
    return system.families(alloc);
}

// DWM only provides a desktop-wide VBlank. On a different-rate monitor keep
// a local phase so a late timer wake does not add drift to every future frame.
const RefreshSchedule = struct {
    base: i64 = 0,
    period: i64 = 0,

    fn deadline(s: *RefreshSchedule, start: i64, period: i64) i64 {
        const elapsed = start - s.base;
        if (s.period != period or elapsed < 0 or elapsed >= 2 * period) {
            // A mode change, idle wake or long stall begins a new sequence.
            s.base = start;
            s.period = period;
        } else if (elapsed >= period) {
            s.base += period;
        }
        return s.base + period;
    }
};

test "refresh schedule absorbs late wakes without accumulating drift or replaying stale deadlines" {
    var schedule: RefreshSchedule = .{};
    const period = ui.framePeriod(10_000_000, 160, 0);
    var start: i64 = 50_000;
    for (1..161) |i| {
        const due = schedule.deadline(start, period);
        try std.testing.expectEqual(50_000 + @as(i64, @intCast(i)) * period, due);
        // A window message can interrupt waitRate before the frame is due.
        try std.testing.expectEqual(due, schedule.deadline(start, period));
        start = due + 2_500;
    }
    try std.testing.expectEqual(start + 20_000, schedule.deadline(start, 20_000));
    start += 90_000_000;
    try std.testing.expectEqual(start + 20_000, schedule.deadline(start, 20_000));
}

pub const Window = struct {
    hwnd: w.HWND = null,
    module: w.HINSTANCE = null,
    timer: w.HANDLE = null,
    frequency: i64 = 1,
    refresh_hz: u32 = 60,
    dpi: u32 = 96,
    wheel_lines: u32 = 3,
    context: *anyopaque,
    handler: ui.Handler,
    title_height: i32 = 48,
    caption_buttons_width: i32 = 138,
    caption_exclusions: []const @import("core").geometry.Rect = &.{},
    maximize_rect: ?@import("core").geometry.Rect = null,
    modal: bool = false,
    caret: ?[3]i32 = null,
    high: u16 = 0,
    tracking: bool = false,
    cursor: ui.Cursor = .arrow,
    pressed_buttons: u8 = 0,
    timer_fired: bool = false,
    wake_deadline: i64 = 0,
    frame_start: i64 = 0,
    refresh_schedule: RefreshSchedule = .{},
    monitor: w.HMONITOR = null,
    appearance_changed: bool = true,
    surface_invalidated: bool = false,
    in_live_resize: bool = false,
    app_icons: [2]w.HICON = .{ null, null },
    pending_show: enum { none, normal, maximized } = .none,

    pub fn open(self: *Window, ctx: *anyopaque, cb: ui.Handler, smoke: bool) !void {
        return self.openConfigured(ctx, cb, smoke, .{});
    }

    pub fn openConfigured(self: *Window, ctx: *anyopaque, cb: ui.Handler, smoke: bool, initial: ui.InitialWindow) !void {
        self.* = .{ .context = ctx, .handler = cb };
        _ = w.SetProcessDpiAwarenessContext(w.DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
        self.module = w.GetModuleHandleW(null);
        const cls = w.WNDCLASSW{ .hInstance = self.module, .lpszClassName = class, .lpfnWndProc = proc, .style = w.CS_DBLCLKS, .hCursor = w.LoadCursorW(null, @ptrFromInt(32512)) };
        if (w.RegisterClassW(&cls) == 0 and w.GetLastError() != w.ERROR_CLASS_ALREADY_EXISTS) return error.RegisterWindow;
        const dpi = w.GetDpiForSystem();
        var width: i32 = if (initial.width) |iw| @intCast(iw) else ui.pixels(if (smoke) 800 else 1600, dpi);
        var height: i32 = if (initial.height) |ih| @intCast(ih) else ui.pixels(if (smoke) 570 else 1020, dpi);
        var pos_x: i32 = w.CW_USEDEFAULT;
        var pos_y: i32 = w.CW_USEDEFAULT;
        var has_valid_pos = false;
        if (initial.x) |ix| if (initial.y) |iy| {
            var cand = w.RECT{ .left = ix, .top = iy, .right = ix + width, .bottom = iy + height };
            if (w.MonitorFromRect(&cand, w.MONITOR_DEFAULTTONULL)) |hmon| {
                var mon = w.MONITORINFO{ .cbSize = @sizeOf(w.MONITORINFO) };
                if (w.GetMonitorInfoW(hmon, &mon) != 0) {
                    const work_w = mon.rcWork.right - mon.rcWork.left;
                    const work_h = mon.rcWork.bottom - mon.rcWork.top;
                    if (!smoke and work_w > 0 and work_h > 0) {
                        if (width > work_w + 16) width = @max(ui.pixels(740, dpi), work_w);
                        if (height > work_h + 16) height = @max(ui.pixels(560, dpi), work_h);
                        var nx = ix;
                        var ny = iy;
                        if (ny < mon.rcWork.top) ny = mon.rcWork.top;
                        if (ny > mon.rcWork.bottom - 64) ny = mon.rcWork.bottom - 64;
                        const min_vis = @min(width, 160);
                        if (nx + width < mon.rcWork.left + min_vis) nx = mon.rcWork.left + min_vis - width;
                        if (nx > mon.rcWork.right - min_vis) nx = mon.rcWork.right - min_vis;
                        pos_x = nx;
                        pos_y = ny;
                    } else {
                        pos_x = ix;
                        pos_y = iy;
                    }
                    has_valid_pos = true;
                }
            }
        };
        if (!smoke and !has_valid_pos) {
            var mon = w.MONITORINFO{ .cbSize = @sizeOf(w.MONITORINFO) };
            if (w.GetMonitorInfoW(w.MonitorFromPoint(.{ .x = 0, .y = 0 }, w.MONITOR_DEFAULTTOPRIMARY), &mon) != 0) {
                const work_w = mon.rcWork.right - mon.rcWork.left;
                const work_h = mon.rcWork.bottom - mon.rcWork.top;
                if (work_w > 0 and work_h > 0) {
                    const max_w: i32 = if (initial.width != null) work_w else @intFromFloat(@as(f32, @floatFromInt(work_w)) * 0.92);
                    const max_h: i32 = if (initial.height != null) work_h else @intFromFloat(@as(f32, @floatFromInt(work_h)) * 0.90);
                    width = @max(ui.pixels(740, dpi), @min(width, max_w));
                    height = @max(ui.pixels(560, dpi), @min(height, max_h));
                }
            }
        }
        self.hwnd = w.CreateWindowExW(w.WS_EX_ACCEPTFILES, class, wide("Kephal"), w.WS_OVERLAPPEDWINDOW, pos_x, pos_y, width, height, null, null, self.module, null);
        if (self.hwnd == null) return error.CreateWindow;
        errdefer _ = w.DestroyWindow(self.hwnd);
        _ = w.SetWindowLongPtrW(self.hwnd, w.GWLP_USERDATA, @intCast(@intFromPtr(self)));
        self.dpi = w.GetDpiForWindow(self.hwnd);
        _ = w.DwmExtendFrameIntoClientArea(self.hwnd, &.{ .cyTopHeight = 1 });
        _ = w.SetWindowPos(self.hwnd, null, 0, 0, 0, 0, w.SWP_NOMOVE | w.SWP_NOSIZE | w.SWP_NOZORDER | w.SWP_FRAMECHANGED | w.SWP_NOACTIVATE);
        w.DragAcceptFiles(self.hwnd, 1);
        var freq: w.LARGE_INTEGER = undefined;
        _ = w.QueryPerformanceFrequency(&freq);
        self.frequency = freq.QuadPart;
        self.timer = w.CreateWaitableTimerExW(null, null, w.CREATE_WAITABLE_TIMER_HIGH_RESOLUTION, w.TIMER_ALL_ACCESS);
        if (self.timer == null) self.timer = w.CreateWaitableTimerExW(null, null, 0, w.TIMER_ALL_ACCESS);
        self.monitor = w.MonitorFromWindow(self.hwnd, w.MONITOR_DEFAULTTONEAREST);
        self.refresh_hz = self.monitorRefreshRate();
        self.wheel_lines = systemWheelLines();
        // Keep the HWND available to Vulkan without exposing an empty client area.
        if (initial.defer_show) {
            self.pending_show = if (initial.maximized) .maximized else .normal;
            return;
        }
        const show_cmd = if (smoke) w.SW_SHOWNOACTIVATE else if (initial.maximized) w.SW_SHOWMAXIMIZED else w.SW_SHOW;
        _ = w.ShowWindow(self.hwnd, show_cmd);
    }
    pub fn showAfterFirstPresent(self: *Window) void {
        const pending = self.pending_show;
        if (pending == .none) return;
        self.pending_show = .none;
        _ = w.ShowWindow(self.hwnd, if (pending == .maximized) w.SW_SHOWMAXIMIZED else w.SW_SHOW);
    }
    pub fn close(self: *Window) void {
        if (self.timer != null) _ = w.CloseHandle(self.timer);
        if (self.hwnd != null) {
            _ = w.SetWindowLongPtrW(self.hwnd, w.GWLP_USERDATA, 0);
            _ = w.DestroyWindow(self.hwnd);
        }
        self.hwnd = null;
        for (&self.app_icons) |*slot| {
            if (slot.* != null) _ = w.DestroyIcon(slot.*);
            slot.* = null;
        }
    }
    pub fn size(self: *const Window) ui.Size {
        if (self.hwnd == null or self.isMinimized()) return .{ .w = 0, .h = 0 };
        var rect: w.RECT = .{};
        _ = w.GetClientRect(self.hwnd, &rect);
        return .{ .w = @intCast(@max(0, rect.right)), .h = @intCast(@max(0, rect.bottom)) };
    }
    pub fn surface(self: *Window) @import("zui").Surface {
        return .{ .display = @ptrCast(self.module), .window = @ptrCast(self.hwnd) };
    }
    pub fn resize(self: *Window, width: u32, height: u32) void {
        _ = w.SetWindowPos(self.hwnd, null, 0, 0, @intCast(width), @intCast(height), w.SWP_NOMOVE | w.SWP_NOACTIVATE | w.SWP_NOZORDER);
    }
    pub fn caption(self: *Window, action: ui.CaptionAction) void {
        switch (action) {
            .close => self.send(.close_requested),
            .minimize => _ = w.ShowWindow(self.hwnd, w.SW_MINIMIZE),
            .maximize => _ = w.ShowWindow(self.hwnd, if (w.IsZoomed(self.hwnd) != 0) w.SW_RESTORE else w.SW_MAXIMIZE),
        }
    }
    pub fn bringToFront(self: *Window) void {
        if (w.IsIconic(self.hwnd) != 0) _ = w.ShowWindow(self.hwnd, w.SW_RESTORE);
        _ = w.ShowWindow(self.hwnd, w.SW_SHOW);
        _ = w.SetForegroundWindow(self.hwnd);
    }
    pub fn titlebarInsets(_: *const Window) ui.TitlebarInsets {
        return .{ .left = 0, .right = 0, .native_window_controls = false };
    }
    pub fn isMinimized(self: *const Window) bool {
        return w.IsIconic(self.hwnd) != 0;
    }
    pub fn needsInitialPresent(self: *const Window) bool {
        return self.pending_show != .none;
    }
    pub fn drawable(self: *const Window) bool {
        if (self.hwnd == null or self.isMinimized() or w.IsWindowVisible(self.hwnd) == 0) return false;
        var cloaked: u32 = 0;
        if (w.DwmGetWindowAttribute(self.hwnd, w.DWMWA_CLOAKED, &cloaked, @sizeOf(u32)) >= 0 and cloaked != 0) return false;
        var rect: w.RECT = .{};
        if (w.GetClientRect(self.hwnd, &rect) == 0 or rect.right <= rect.left or rect.bottom <= rect.top) return false;
        const dc = w.GetDC(self.hwnd) orelse return true;
        defer _ = w.ReleaseDC(self.hwnd, dc);
        var box: w.RECT = .{};
        return w.GetClipBox(dc, &box) != w.NULLREGION;
    }
    pub fn focused(self: *const Window) bool {
        return w.GetForegroundWindow() == self.hwnd;
    }
    pub fn isMaximized(self: *const Window) bool {
        return w.IsZoomed(self.hwnd) != 0;
    }
    pub fn bounds(self: *const Window) ?ui.Bounds {
        if (w.IsZoomed(self.hwnd) != 0) {
            var wp = std.mem.zeroes(w.WINDOWPLACEMENT);
            wp.length = @sizeOf(w.WINDOWPLACEMENT);
            if (w.GetWindowPlacement(self.hwnd, &wp) != 0) {
                var r = wp.rcNormalPosition;
                if (r.right > r.left and r.bottom > r.top) {
                    var mon = w.MONITORINFO{ .cbSize = @sizeOf(w.MONITORINFO) };
                    if (w.GetMonitorInfoW(w.MonitorFromWindow(self.hwnd, w.MONITOR_DEFAULTTONEAREST), &mon) != 0) {
                        const dx = mon.rcWork.left - mon.rcMonitor.left;
                        const dy = mon.rcWork.top - mon.rcMonitor.top;
                        r.left += dx;
                        r.right += dx;
                        r.top += dy;
                        r.bottom += dy;
                    }
                    return .{ .x = r.left, .y = r.top, .w = r.right - r.left, .h = r.bottom - r.top };
                }
            }
        }
        var r: w.RECT = .{};
        if (w.GetWindowRect(self.hwnd, &r) == 0 or r.right <= r.left or r.bottom <= r.top) return null;
        return .{ .x = r.left, .y = r.top, .w = r.right - r.left, .h = r.bottom - r.top };
    }
    pub fn setPosition(self: *Window, x: i32, y: i32) void {
        var cur: w.RECT = .{};
        const cur_w = if (w.GetWindowRect(self.hwnd, &cur) != 0 and cur.right > cur.left) cur.right - cur.left else ui.pixels(740, self.dpi);
        const cur_h = if (cur.bottom > cur.top) cur.bottom - cur.top else ui.pixels(560, self.dpi);
        var cand = w.RECT{ .left = x, .top = y, .right = x + cur_w, .bottom = y + cur_h };
        if (w.MonitorFromRect(&cand, w.MONITOR_DEFAULTTONULL) != null)
            _ = w.SetWindowPos(self.hwnd, null, x, y, 0, 0, w.SWP_NOSIZE | w.SWP_NOZORDER | w.SWP_NOACTIVATE);
    }
    pub fn inLiveResize(self: *const Window) bool {
        return self.in_live_resize;
    }
    pub fn setBackgroundDark(_: *Window, _: bool) void {}
    pub fn iconSize(self: *const Window, small: bool) u16 {
        const px = w.GetSystemMetricsForDpi(if (small) w.SM_CXSMICON else w.SM_CXICON, self.dpi);
        return @intCast(std.math.clamp(px, 16, 256));
    }

    pub fn setWindowIcon(self: *Window, rgba: []const u8, size_px: u16, small: bool) void {
        if (self.hwnd == null or size_px == 0 or size_px > 256) return;
        const width: u32 = size_px;
        const height: u32 = size_px;
        const count = @as(usize, width) * @as(usize, height);
        if (rgba.len < count * 4) return;
        var bi = std.mem.zeroes(w.BITMAPV5HEADER);
        bi.bV5Size = @sizeOf(w.BITMAPV5HEADER);
        bi.bV5Width = @intCast(width);
        bi.bV5Height = -@as(i32, @intCast(height));
        bi.bV5Planes = 1;
        bi.bV5BitCount = 32;
        bi.bV5Compression = w.BI_BITFIELDS;
        bi.bV5RedMask = 0x00FF0000;
        bi.bV5GreenMask = 0x0000FF00;
        bi.bV5BlueMask = 0x000000FF;
        bi.bV5AlphaMask = 0xFF000000;
        var bits: ?*anyopaque = null;
        const hdc = w.GetDC(null);
        defer _ = w.ReleaseDC(null, hdc);
        const color_bmp = w.CreateDIBSection(hdc, @ptrCast(&bi), w.DIB_RGB_COLORS, &bits, null, 0);
        if (color_bmp == null or bits == null) return;
        defer _ = w.DeleteObject(color_bmp);
        const dst: [*]u8 = @ptrCast(bits.?);
        // The shell can draw the monochrome AND mask when it scales an
        // HICON. Its rows are WORD aligned, most significant pixel first.
        const stride = ((width + 15) / 16) * 2;
        var mask: [256 * 32]u8 = @splat(0);
        for (0..count) |i| {
            const o = i * 4;
            dst[o + 0] = rgba[o + 2];
            dst[o + 1] = rgba[o + 1];
            dst[o + 2] = rgba[o + 0];
            dst[o + 3] = rgba[o + 3];
            if (rgba[o + 3] == 0) {
                const x = i % width;
                mask[(i / width) * stride + x / 8] |= @as(u8, 0x80) >> @intCast(x % 8);
            }
        }
        const mask_bmp = w.CreateBitmap(@intCast(width), @intCast(height), 1, 1, &mask);
        if (mask_bmp == null) return;
        defer _ = w.DeleteObject(mask_bmp);
        var info = w.ICONINFO{ .fIcon = 1, .xHotspot = 0, .yHotspot = 0, .hbmMask = mask_bmp, .hbmColor = color_bmp };
        const icon = w.CreateIconIndirect(&info);
        if (icon == null) return;
        const slot = &self.app_icons[@intFromBool(small)];
        _ = w.SendMessageW(self.hwnd, w.WM_SETICON, if (small) w.ICON_SMALL else w.ICON_BIG, @intCast(@intFromPtr(icon)));
        if (slot.* != null) _ = w.DestroyIcon(slot.*);
        slot.* = icon;
    }
    pub fn refreshRate(self: *const Window) u32 {
        return self.refresh_hz;
    }
    pub fn beginFrame(self: *Window, ts: i64) void {
        self.frame_start = ts;
    }
    pub fn takeAppearanceChanged(self: *Window) bool {
        const changed = self.appearance_changed;
        self.appearance_changed = false;
        return changed;
    }
    pub fn hasSurfaceInvalidated(self: *const Window) bool {
        return self.surface_invalidated;
    }
    pub fn takeSurfaceInvalidated(self: *Window) bool {
        const inv = self.surface_invalidated;
        self.surface_invalidated = false;
        return inv;
    }
    fn scheduleWakeAt(self: *Window, deadline: i64) void {
        if (self.hwnd == null or self.isMinimized()) return;
        if (self.wake_deadline == 0 or deadline < self.wake_deadline) self.wake_deadline = deadline;
    }
    pub fn scheduleFrameWake(self: *Window, delay_sec: f64) void {
        const base = if (self.frame_start == 0) now() else self.frame_start;
        self.scheduleWakeAt(base +| ui.wakeTicks(delay_sec, self.frequency));
    }
    pub fn scheduleWakeAfterMs(self: *Window, delay_ms: u32) void {
        self.scheduleWakeAt(now() + @divTrunc(@as(i64, @max(1, delay_ms)) * self.frequency + 999, 1000));
    }
    pub fn cancelWake(self: *Window) void {
        self.wake_deadline = 0;
        self.timer_fired = false;
    }
    pub fn takeTimerFired(self: *Window) bool {
        const fired = self.timer_fired;
        self.timer_fired = false;
        return fired;
    }
    pub fn postWake(self: *const Window) void {
        _ = w.PostMessageW(self.hwnd, w.WM_APP + 1, 0, 0);
    }
    pub fn pump(self: *Window) void {
        var msg: w.MSG = .{};
        while (w.PeekMessageW(&msg, null, 0, 0, w.PM_REMOVE) != 0) {
            if (msg.message == w.WM_QUIT) {
                self.send(.close_requested);
                return;
            }
            _ = w.TranslateMessage(&msg);
            _ = w.DispatchMessageW(&msg);
        }
        if (self.wake_deadline != 0 and now() >= self.wake_deadline) {
            self.wake_deadline = 0;
            self.timer_fired = true;
            self.send(.wake);
        }
    }
    pub fn wait(self: *Window, animate: bool) bool {
        return self.waitRate(animate, 0);
    }
    pub fn waitRate(self: *Window, animate: bool, max_hz: u32) bool {
        if (!animate) self.refresh_schedule = .{};
        const frame_due: ?i64 = if (animate) self.frameDeadline(max_hz) else null;
        // A single interruptible timer serves both VBlank and widget deadlines.
        const deadline = if (self.wake_deadline == 0) frame_due else @min(frame_due orelse self.wake_deadline, self.wake_deadline);
        var delay_ms: u32 = w.INFINITE;
        var count: u32 = 0;
        if (deadline) |at| {
            const clock = now();
            const ticks = at - clock;
            if (ticks <= 0) return frame_due != null and clock >= frame_due.?;
            delay_ms = std.math.lossyCast(u32, @divTrunc(@as(i128, ticks) * 1000 + self.frequency - 1, self.frequency));
            delay_ms = @min(delay_ms, w.INFINITE - 1);
            const remaining = std.math.lossyCast(i64, @divTrunc(@as(i128, ticks) * 10_000_000 + self.frequency - 1, self.frequency));
            var due = w.LARGE_INTEGER{ .QuadPart = -remaining };
            if (self.timer != null and w.SetWaitableTimer(self.timer, &due, 0, null, null, 0) != 0) {
                count = 1;
                delay_ms = w.INFINITE;
            }
        }
        const result = w.MsgWaitForMultipleObjectsEx(count, if (count == 0) null else &self.timer, delay_ms, w.QS_ALLINPUT, w.MWMO_INPUTAVAILABLE);
        if (count != 0 and result != w.WAIT_OBJECT_0) _ = w.CancelWaitableTimer(self.timer);
        return frame_due != null and now() >= frame_due.?;
    }
    pub fn waitRange(self: *Window, range: ui.FrameRateRange) bool {
        return self.waitRate(!range.isIdle(), range.preferred);
    }
    pub fn lowPowerMode(_: *const Window) bool {
        return false;
    }
    fn compositionTiming() ?w.DWM_TIMING_INFO {
        var timing = w.DWM_TIMING_INFO{ .cbSize = @sizeOf(w.DWM_TIMING_INFO) };
        if (w.DwmGetCompositionTimingInfo(null, &timing) < 0) return null;
        return timing;
    }

    fn frameDeadline(self: *Window, max_hz: u32) i64 {
        const period = ui.framePeriod(self.frequency, self.refresh_hz, max_hz);
        const local = self.refresh_schedule.deadline(self.frame_start, period);
        if (max_hz == 0 or max_hz >= self.refresh_hz) {
            if (compositionTiming()) |timing| {
                const physical = std.math.cast(i64, timing.qpcRefreshPeriod) orelse return local;
                if (physical == 0) return local;
                // DWM can describe a different output on mixed-refresh desktops.
                const hz = @divTrunc(self.frequency + @divTrunc(physical, 2), physical);
                if (hz == self.refresh_hz and timing.qpcVBlank != 0) {
                    const clock = now();
                    const next = clock + ui.phaseDelay(clock, @intCast(timing.qpcVBlank), physical);
                    // A VBlank may have passed while rendering or dispatching input.
                    return if (next - physical > self.frame_start) clock else next;
                }
            }
        }
        return local;
    }

    pub fn monitorRefreshRate(self: *const Window) u32 {
        var hz: u32 = 0;
        var primary = false;
        var mon = w.MONITORINFOEXW{ .unnamed_0 = .{ .cbSize = @sizeOf(w.MONITORINFOEXW) } };
        if (w.GetMonitorInfoW(w.MonitorFromWindow(self.hwnd, w.MONITOR_DEFAULTTONEAREST), @ptrCast(&mon)) != 0) {
            primary = (mon.unnamed_0.dwFlags & w.MONITORINFOF_PRIMARY) != 0;
            var mode = w.DEVMODEW{ .dmSize = @sizeOf(w.DEVMODEW) };
            if (w.EnumDisplaySettingsW(&mon.szDevice, w.ENUM_CURRENT_SETTINGS, &mode) != 0 and mode.dmDisplayFrequency > 1 and mode.dmDisplayFrequency <= 1000)
                hz = mode.dmDisplayFrequency;
        }
        if (compositionTiming()) |timing| {
            var dwm_hz: u32 = 0;
            const ratio = timing.rateRefresh;
            if (ratio.uiDenominator != 0) {
                const rate = (@as(u64, ratio.uiNumerator) + ratio.uiDenominator / 2) / ratio.uiDenominator;
                if (rate >= 1 and rate <= 1000) dwm_hz = @intCast(rate);
            }
            if (timing.qpcRefreshPeriod != 0) {
                const period = timing.qpcRefreshPeriod;
                const rate = (@as(u64, @intCast(self.frequency)) + period / 2) / period;
                if (rate >= 1 and rate <= 1000) dwm_hz = @max(dwm_hz, @as(u32, @intCast(rate)));
            }
            // DWM reports desktop timing. On a secondary output use it only
            // when its cadence agrees with that output's rounded display mode.
            if (primary or hz == 0 or @abs(@as(i64, hz) - dwm_hz) <= 1) hz = @max(hz, dwm_hz);
        }
        return if (hz != 0) hz else 60;
    }
    pub fn setCursor(self: *Window, shape: ui.Cursor) void {
        self.cursor = shape;
        const id: usize = switch (shape) {
            .arrow => 32512,
            .hand => 32649,
            .ibeam => 32513,
            .resize_ns => 32645,
            .resize_ew => 32644,
            .resize_nwse => 32642,
            .resize_nesw => 32643,
        };
        _ = w.SetCursor(w.LoadCursorA(null, @ptrFromInt(id)));
    }
    pub fn setImeCaretRect(self: *Window, x: i32, y: i32, h: i32) void {
        const next = [3]i32{ x, y, h };
        if (self.caret) |last| if (std.meta.eql(last, next)) return;
        const im = w.ImmGetContext(self.hwnd);
        if (im == null) return;
        defer _ = w.ImmReleaseContext(self.hwnd, im);
        var comp = w.COMPOSITIONFORM{ .dwStyle = w.CFS_POINT, .ptCurrentPos = .{ .x = x, .y = y } };
        var cand = w.CANDIDATEFORM{ .dwStyle = w.CFS_EXCLUDE, .ptCurrentPos = .{ .x = x, .y = y + h }, .rcArea = .{ .left = x, .right = x + 1, .top = y, .bottom = y + h } };
        const ok = w.ImmSetCompositionWindow(im, &comp);
        if (w.ImmSetCandidateWindow(im, &cand) != 0 and ok != 0) self.caret = next;
    }
    pub fn clipboardWrite(self: *Window, utf8: []const u8) !void {
        const str = try std.unicode.utf8ToUtf16LeAllocZ(a, utf8);
        defer a.free(str);
        const block = w.GlobalAlloc(w.GMEM_MOVEABLE, (str.len + 1) * 2) orelse return error.Clipboard;
        errdefer _ = w.GlobalFree(block);
        const dst: [*]u16 = @ptrCast(@alignCast(w.GlobalLock(block) orelse return error.Clipboard));
        @memcpy(dst[0 .. str.len + 1], str.ptr[0 .. str.len + 1]);
        _ = w.GlobalUnlock(block);
        if (!openClipboardWithRetry(self.hwnd)) return error.Clipboard;
        defer _ = w.CloseClipboard();
        if (w.EmptyClipboard() == 0 or w.SetClipboardData(w.CF_UNICODETEXT, block) == null) return error.Clipboard;
    }
    pub fn clipboardRead(self: *Window, allocator: std.mem.Allocator) ![]u8 {
        if (!openClipboardWithRetry(self.hwnd)) return error.Clipboard;
        defer _ = w.CloseClipboard();
        // Non-text clipboards (images, files, empty) are normal; return empty text instead of
        // erroring so text paste handlers never abort the frame.
        const block = w.GetClipboardData(w.CF_UNICODETEXT) orelse return try allocator.dupe(u8, "");
        const src: [*]const u16 = @ptrCast(@alignCast(w.GlobalLock(block) orelse return try allocator.dupe(u8, "")));
        defer _ = w.GlobalUnlock(block);
        return std.unicode.utf16LeToUtf8Alloc(allocator, std.mem.sliceTo(src[0 .. w.GlobalSize(block) / 2], 0));
    }
    fn send(self: *Window, event: ui.Event) void {
        self.handler(self.context, event);
    }
    fn string(im: w.HIMC, flags: u32, allocator: std.mem.Allocator) ![]u16 {
        const n = w.ImmGetCompositionStringW(im, flags, null, 0);
        if (n <= 0) return &.{};
        const buf = try allocator.alloc(u16, @intCast(@divTrunc(n, 2)));
        const got = w.ImmGetCompositionStringW(im, flags, buf.ptr, @intCast(n));
        if (got < 0 or got > n) return error.ImeRead;
        return buf[0..@intCast(@divTrunc(got, 2))];
    }
    fn composition(self: *Window, flags: i64) !void {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const alloc = arena.allocator();
        var pre: ?[]u8 = null;
        var result: ?[]u8 = null;
        var caret: usize = 0;
        {
            const im = w.ImmGetContext(self.hwnd);
            if (im == null) return;
            defer _ = w.ImmReleaseContext(self.hwnd, im);
            if (flags & w.GCS_RESULTSTR != 0) result = try std.unicode.utf16LeToUtf8Alloc(alloc, try string(im, w.GCS_RESULTSTR, alloc));
            if (flags & (w.GCS_COMPSTR | w.GCS_CURSORPOS) != 0) {
                const src = try string(im, w.GCS_COMPSTR, alloc);
                pre = try std.unicode.utf16LeToUtf8Alloc(alloc, src);
                const at: usize = @intCast(@max(0, w.ImmGetCompositionStringW(im, w.GCS_CURSORPOS, null, 0)));
                caret = (try std.unicode.utf16LeToUtf8Alloc(alloc, src[0..@min(at, src.len)])).len;
            }
        }
        if (result) |s| self.send(.{ .ime_commit = s });
        if (pre) |s| self.send(.{ .ime_composition = .{ .text = s, .caret = caret } });
    }
    fn character(self: *Window, unit: u16) void {
        if (unit >= 0xd800 and unit <= 0xdbff) {
            self.high = unit;
            return;
        }
        const cp: u21 = if (unit >= 0xdc00 and unit <= 0xdfff and self.high != 0) 0x10000 + (@as(u21, self.high - 0xd800) << 10) + (unit - 0xdc00) else unit;
        self.high = 0;
        var buf: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(cp, &buf) catch return;
        self.send(.{ .text_input = buf[0..len] });
    }
    fn drop(self: *Window, handle: w.HDROP) !void {
        defer w.DragFinish(handle);
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const alloc = arena.allocator();
        const count = w.DragQueryFileW(handle, 0xffffffff, null, 0);
        const paths = try alloc.alloc([]const u8, count);
        for (paths, 0..) |*p, j| {
            const n = w.DragQueryFileW(handle, @intCast(j), null, 0);
            const buf = try alloc.alloc(u16, n + 1);
            const got = w.DragQueryFileW(handle, @intCast(j), buf.ptr, n + 1);
            p.* = try std.unicode.utf16LeToUtf8Alloc(alloc, buf[0..got]);
        }
        self.send(.{ .file_drop = paths });
    }
    fn proc(hwnd: w.HWND, msg: w.UINT, wp: w.WPARAM, lp: w.LPARAM) callconv(.c) w.LRESULT {
        const data = w.GetWindowLongPtrW(hwnd, w.GWLP_USERDATA);
        if (data == 0) return w.DefWindowProcW(hwnd, msg, wp, lp);
        const self: *Window = @ptrFromInt(@as(usize, @bitCast(data)));
        switch (msg) {
            w.WM_NCCALCSIZE => {
                if (lp != 0 and w.IsZoomed(hwnd) != 0 and w.IsIconic(hwnd) == 0) {
                    const target_rect: *w.RECT = if (wp != 0)
                        &(@as(*w.NCCALCSIZE_PARAMS, @ptrFromInt(@as(usize, @bitCast(lp)))).rgrc[0])
                    else
                        @ptrFromInt(@as(usize, @bitCast(lp)));
                    const proposed = target_rect.*;
                    if (proposed.right > proposed.left and proposed.bottom > proposed.top) {
                        // Use the proposed destination rect rather than MonitorFromWindow(hwnd):
                        // during minimized -> maximized or cross-monitor maximize transitions, the
                        // HWND still sits at its old position (e.g. (-32000, -32000) when iconic),
                        // which would pick the wrong monitor and place the client area outside the
                        // visible window rect.
                        var mon = w.MONITORINFO{ .cbSize = @sizeOf(w.MONITORINFO) };
                        if (w.GetMonitorInfoW(w.MonitorFromRect(&proposed, w.MONITOR_DEFAULTTONEAREST), &mon) != 0) {
                            const clamped = w.RECT{
                                .left = @max(proposed.left, mon.rcWork.left),
                                .top = @max(proposed.top, mon.rcWork.top),
                                .right = @min(proposed.right, mon.rcWork.right),
                                .bottom = @min(proposed.bottom, mon.rcWork.bottom),
                            };
                            if (clamped.right > clamped.left and clamped.bottom > clamped.top) {
                                target_rect.* = clamped;
                            }
                        }
                    }
                }
                return 0;
            },
            w.WM_NCHITTEST => {
                const at = point(lp);
                var pt = w.POINT{ .x = at.x, .y = at.y };
                _ = w.ScreenToClient(hwnd, &pt);
                const sz = self.size();
                const hit = ui.hitTest(.{ .x = pt.x, .y = pt.y }, @intCast(sz.w), @intCast(sz.h), self.dpi, w.IsZoomed(hwnd) != 0, self.title_height, self.caption_buttons_width);
                if (hit == .caption) {
                    if (self.modal) return w.HTCLIENT;
                    const scale = @as(f32, @floatFromInt(self.dpi)) / 96;
                    const dip = @import("core").geometry.Vec2{ .x = @as(f32, @floatFromInt(pt.x)) / scale, .y = @as(f32, @floatFromInt(pt.y)) / scale };
                    if (self.maximize_rect) |mr| if (mr.contains(dip)) return w.HTMAXBUTTON;
                    for (self.caption_exclusions) |r| if (r.contains(dip)) return w.HTCLIENT;
                }
                return @backingInt(hit);
            },
            w.WM_NCMOUSEMOVE => {
                if (wp == w.HTMAXBUTTON) {
                    const at = point(lp);
                    var pt = w.POINT{ .x = at.x, .y = at.y };
                    _ = w.ScreenToClient(hwnd, &pt);
                    self.send(.{ .pointer_move = .{ .x = pt.x, .y = pt.y } });
                    return 0;
                }
                return w.DefWindowProcW(hwnd, msg, wp, lp);
            },
            w.WM_NCLBUTTONDOWN => {
                if (wp == w.HTMAXBUTTON) {
                    const at = point(lp);
                    var pt = w.POINT{ .x = at.x, .y = at.y };
                    _ = w.ScreenToClient(hwnd, &pt);
                    self.send(.{ .pointer_down = .{ .at = .{ .x = pt.x, .y = pt.y }, .button = .left } });
                    return 0;
                }
                return w.DefWindowProcW(hwnd, msg, wp, lp);
            },
            w.WM_NCLBUTTONUP => {
                if (wp == w.HTMAXBUTTON) {
                    const at = point(lp);
                    var pt = w.POINT{ .x = at.x, .y = at.y };
                    _ = w.ScreenToClient(hwnd, &pt);
                    self.send(.{ .pointer_up = .{ .at = .{ .x = pt.x, .y = pt.y }, .button = .left } });
                    return 0;
                }
                return w.DefWindowProcW(hwnd, msg, wp, lp);
            },
            w.WM_NCMOUSELEAVE => {
                self.send(.pointer_leave);
                return w.DefWindowProcW(hwnd, msg, wp, lp);
            },
            w.WM_GETMINMAXINFO => {
                const mm: *w.MINMAXINFO = @ptrFromInt(@as(usize, @bitCast(lp)));
                mm.ptMinTrackSize = .{ .x = ui.pixels(740, self.dpi), .y = ui.pixels(560, self.dpi) };
                return 0;
            },
            w.WM_DPICHANGED => {
                self.dpi = hi(wp);
                self.refresh_hz = self.monitorRefreshRate();
                const rc: *const w.RECT = @ptrFromInt(@as(usize, @bitCast(lp)));
                _ = w.SetWindowPos(hwnd, null, rc.left, rc.top, rc.right - rc.left, rc.bottom - rc.top, w.SWP_NOZORDER | w.SWP_NOACTIVATE);
                self.send(.{ .dpi_change = self.dpi });
            },
            w.WM_ENTERSIZEMOVE => self.in_live_resize = true,
            w.WM_EXITSIZEMOVE => {
                self.in_live_resize = false;
                self.send(.{ .resize = self.size() });
            },
            w.WM_SIZE => self.send(.{ .resize = self.size() }),
            w.WM_MOVE => self.send(.move),
            w.WM_DISPLAYCHANGE => {
                self.refresh_hz = self.monitorRefreshRate();
                self.surface_invalidated = true;
            },
            w.WM_WINDOWPOSCHANGED => {
                if (!self.isMinimized()) {
                    const monitor = w.MonitorFromWindow(hwnd, w.MONITOR_DEFAULTTONEAREST);
                    if (self.monitor != monitor) {
                        self.monitor = monitor;
                        self.refresh_hz = self.monitorRefreshRate();
                        self.surface_invalidated = true;
                    }
                }
                // DefWindowProc delivers WM_SIZE and WM_MOVE for this change.
                return w.DefWindowProcW(hwnd, msg, wp, lp);
            },
            w.WM_MOUSEMOVE => {
                if (!self.tracking) {
                    var track = w.TRACKMOUSEEVENT{ .cbSize = @sizeOf(w.TRACKMOUSEEVENT), .dwFlags = w.TME_LEAVE, .hwndTrack = hwnd };
                    self.tracking = w.TrackMouseEvent(&track) != 0;
                }
                self.send(.{ .pointer_move = point(lp) });
            },
            w.WM_MOUSELEAVE => {
                self.tracking = false;
                self.send(.pointer_leave);
            },
            w.WM_LBUTTONDOWN, w.WM_LBUTTONDBLCLK, w.WM_LBUTTONUP, w.WM_RBUTTONDOWN, w.WM_RBUTTONUP, w.WM_MBUTTONDOWN, w.WM_MBUTTONUP, w.WM_XBUTTONDOWN, w.WM_XBUTTONUP => {
                const down = msg == w.WM_LBUTTONDOWN or msg == w.WM_LBUTTONDBLCLK or msg == w.WM_RBUTTONDOWN or msg == w.WM_MBUTTONDOWN or msg == w.WM_XBUTTONDOWN;
                const b: ui.Button = switch (msg) {
                    w.WM_LBUTTONDOWN, w.WM_LBUTTONDBLCLK, w.WM_LBUTTONUP => .left,
                    w.WM_RBUTTONDOWN, w.WM_RBUTTONUP => .right,
                    w.WM_MBUTTONDOWN, w.WM_MBUTTONUP => .middle,
                    else => if (hi(wp) == 1) .x1 else .x2,
                };
                const mask = @as(u8, 1) << @backingInt(b);
                if (down) {
                    _ = w.SetCapture(hwnd);
                    self.pressed_buttons |= mask;
                } else {
                    self.pressed_buttons &= ~mask;
                    if (self.pressed_buttons == 0) _ = w.ReleaseCapture();
                }
                const p = ui.Pointer{ .at = point(lp), .button = b };
                self.send(if (down) .{ .pointer_down = p } else .{ .pointer_up = p });
            },
            w.WM_CAPTURECHANGED => self.pressed_buttons = 0,
            w.WM_MOUSEWHEEL, w.WM_MOUSEHWHEEL => {
                const pt = point(lp);
                var pos = w.POINT{ .x = pt.x, .y = pt.y };
                _ = w.ScreenToClient(hwnd, &pos);
                const delta = @as(f32, @floatFromInt(signed(hi(wp)))) / 120;
                const v_delta = delta * (@as(f32, @floatFromInt(self.wheel_lines)) / 3.0);
                self.send(.{ .scroll = .{
                    .at = .{ .x = pos.x, .y = pos.y },
                    .dx = if (msg == w.WM_MOUSEHWHEEL) delta else 0,
                    .dy = if (msg == w.WM_MOUSEWHEEL) v_delta else 0,
                } });
            },
            w.WM_KEYDOWN, w.WM_KEYUP, w.WM_SYSKEYDOWN, w.WM_SYSKEYUP => {
                const k = ui.Key{
                    .code = @truncate(wp),
                    .scan = @truncate(hi(lp)),
                    .extended = (hi(lp) & 256) != 0,
                    .repeated = (hi(lp) & 0x4000) != 0,
                    .shift = pressed(w.VK_SHIFT),
                    .ctrl = pressed(w.VK_CONTROL),
                    .alt = pressed(w.VK_MENU),
                    .super = pressed(w.VK_LWIN) or pressed(w.VK_RWIN),
                };
                self.send(if (msg == w.WM_KEYDOWN or msg == w.WM_SYSKEYDOWN) .{ .key_down = k } else .{ .key_up = k });
                return w.DefWindowProcW(hwnd, msg, wp, lp);
            },
            w.WM_CHAR => self.character(lo(wp)),
            w.WM_IME_SETCONTEXT => return w.DefWindowProcW(hwnd, msg, wp, lp & ~@as(i64, 0x80000000)),
            w.WM_IME_STARTCOMPOSITION => {
                if (self.caret) |last| {
                    self.caret = null;
                    self.setImeCaretRect(last[0], last[1], last[2]);
                }
                self.send(.{ .ime_composition = .{ .text = "", .caret = 0 } });
            },
            w.WM_IME_COMPOSITION => self.composition(lp) catch {},
            w.WM_IME_ENDCOMPOSITION => self.send(.ime_end),
            w.WM_SETFOCUS, w.WM_KILLFOCUS => {
                self.high = 0;
                self.send(.{ .focus_change = msg == w.WM_SETFOCUS });
            },
            w.WM_DROPFILES => self.drop(@ptrFromInt(wp)) catch {},
            w.WM_CLOSE => self.send(.close_requested),
            w.WM_SETTINGCHANGE, w.WM_THEMECHANGED => {
                self.wheel_lines = systemWheelLines();
                self.appearance_changed = true;
                self.send(.wake);
            },
            w.WM_APP + 1 => self.send(.wake),
            w.WM_ERASEBKGND => return 1,
            w.WM_PAINT => {
                var ps: w.PAINTSTRUCT = .{};
                _ = w.BeginPaint(hwnd, &ps);
                _ = w.EndPaint(hwnd, &ps);
                self.send(.wake);
            },
            w.WM_SETCURSOR => {
                if (lo(lp) == w.HTCLIENT) {
                    self.setCursor(self.cursor);
                    return 1;
                }
                return w.DefWindowProcW(hwnd, msg, wp, lp);
            },
            else => return w.DefWindowProcW(hwnd, msg, wp, lp),
        }
        return 0;
    }
};

test "window icons have separate native sizes and transparent corners in the shell mask" {
    const Probe = struct {
        fn onEvent(_: *anyopaque, _: ui.Event) void {}
    };
    var probe = Probe{};
    var window: Window = undefined;
    try window.open(&probe, Probe.onEvent, true);
    defer window.close();
    for ([_]bool{ false, true }) |small| {
        const px = window.iconSize(small);
        const rgba = try std.testing.allocator.alloc(u8, @as(usize, px) * px * 4);
        defer std.testing.allocator.free(rgba);
        @memset(rgba, 255);
        @memset(rgba[0..4], 0);
        @memset(rgba[rgba.len - 4 ..], 0);
        window.setWindowIcon(rgba, px, small);
        const icon = window.app_icons[@intFromBool(small)];
        try std.testing.expect(icon != null);
        try std.testing.expectEqual(@intFromPtr(icon), @as(usize, @intCast(w.SendMessageW(window.hwnd, w.WM_GETICON, if (small) w.ICON_SMALL else w.ICON_BIG, 0))));
        var info: w.ICONINFO = undefined;
        try std.testing.expect(w.GetIconInfo(icon, &info) != 0);
        defer _ = w.DeleteObject(info.hbmColor);
        defer _ = w.DeleteObject(info.hbmMask);
        var bitmap: w.BITMAP = undefined;
        try std.testing.expect(w.GetObjectW(info.hbmMask, @sizeOf(w.BITMAP), &bitmap) != 0);
        try std.testing.expectEqual(px, bitmap.bmWidth);
        const stride: usize = @intCast(bitmap.bmWidthBytes);
        var mask: [256 * 32]u8 = undefined;
        try std.testing.expectEqual(@as(c_long, @intCast(stride * px)), w.GetBitmapBits(info.hbmMask, mask.len, &mask));
        try std.testing.expectEqual(0x80, mask[0]);
        try std.testing.expectEqual(0, mask[stride]);
        try std.testing.expectEqual(@as(u8, 0x80) >> @intCast((px - 1) % 8), mask[(px - 1) * stride + (px - 1) / 8]);
    }
}

test "Win32 UTF-16, composition lifecycle, wheel and posted wake dispatch" {
    const Probe = struct {
        text: [32]u8 = undefined,
        length: usize = 0,
        started: bool = false,
        ended: bool = false,
        woke: bool = false,
        dx: f32 = 0,
        fn onEvent(ctx: *anyopaque, event: ui.Event) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            switch (event) {
                .text_input => |buf| {
                    if (self.length + buf.len <= self.text.len) {
                        @memcpy(self.text[self.length..][0..buf.len], buf);
                        self.length += buf.len;
                    }
                },
                .ime_composition => |c| self.started = c.text.len == 0 and c.caret == 0,
                .ime_end => self.ended = true,
                .wake => self.woke = true,
                .scroll => |v| self.dx = v.dx,
                else => {},
            }
        }
    };
    var probe = Probe{};
    var window: Window = undefined;
    try window.open(&probe, Probe.onEvent, true);
    defer window.close();
    window.pump();
    for (wide("你好😀")) |ch| _ = w.SendMessageW(window.hwnd, w.WM_CHAR, ch, 0);
    window.setImeCaretRect(10, 24, 17);
    window.setImeCaretRect(10, 24, 17);
    _ = w.SendMessageW(window.hwnd, w.WM_IME_STARTCOMPOSITION, 0, 0);
    _ = w.SendMessageW(window.hwnd, w.WM_IME_ENDCOMPOSITION, 0, 0);
    _ = w.SendMessageW(window.hwnd, w.WM_MOUSEHWHEEL, 120 << 16, 0);
    probe.woke = false;
    window.postWake();
    window.pump();
    try std.testing.expectEqualStrings("你好😀", probe.text[0..probe.length]);
    try std.testing.expect(probe.started and probe.ended and probe.woke and probe.dx == 1);
    const write_fn: *const fn (*Window, []const u8) anyerror!void = Window.clipboardWrite;
    const read_fn: *const fn (*Window, std.mem.Allocator) anyerror![]u8 = Window.clipboardRead;
    std.mem.doNotOptimizeAway(write_fn);
    std.mem.doNotOptimizeAway(read_fn);
}

test "Native non-client hit testing follows painted exclusions and modal ownership" {
    const Probe = struct {
        fn event(_: *anyopaque, _: ui.Event) void {}
        fn hit(window: *Window, x: i32, y: i32) !w.LRESULT {
            var pt = w.POINT{ .x = ui.pixels(x, window.dpi), .y = ui.pixels(y, window.dpi) };
            if (w.ClientToScreen(window.hwnd, &pt) == 0) return error.WindowCoordinates;
            const point_bits: u32 = (@as(u32, @as(u16, @truncate(@as(u32, @bitCast(pt.y))))) << 16) | @as(u16, @truncate(@as(u32, @bitCast(pt.x))));
            return w.SendMessageW(window.hwnd, w.WM_NCHITTEST, 0, @intCast(point_bits));
        }
    };
    var marker: u8 = 0;
    var window: Window = undefined;
    try window.open(&marker, Probe.event, true);
    defer window.close();
    window.caption_buttons_width = 0;
    window.caption_exclusions = &.{.{ .x = 120, .y = 5, .w = 80, .h = 30 }};
    try std.testing.expectEqual(@as(w.LRESULT, w.HTCLIENT), try Probe.hit(&window, 140, 20));
    try std.testing.expectEqual(@as(w.LRESULT, w.HTCAPTION), try Probe.hit(&window, 240, 20));
    window.modal = true;
    try std.testing.expectEqual(@as(w.LRESULT, w.HTCLIENT), try Probe.hit(&window, 240, 20));
    try std.testing.expectEqual(@as(w.LRESULT, w.HTTOPLEFT), try Probe.hit(&window, 2, 2));
}

test "Win32 DIB-to-PNG conversion handles bottom-up all-zero-alpha, top-down RGBA, 24bpp padded and 16bpp bitfields" {
    const t = std.testing;
    const alloc = t.allocator;

    // Helper: inflate the IDAT payload of a PNG and reconstruct PNG Sub-filtered scanlines.
    const decodeTestPng = struct {
        fn run(al: std.mem.Allocator, png: []const u8) !struct { w: u32, h: u32, rgba: []u8 } {
            try t.expect(std.mem.startsWith(u8, png, png_signature));
            const trimmed = trimPngToIend(png) orelse return error.InvalidPng;
            try t.expectEqual(png.len, trimmed.len);
            // Parse IHDR
            const ihdr_len = std.mem.readInt(u32, png[8..12], .big);
            try t.expectEqual(@as(u32, 13), ihdr_len);
            try t.expectEqualStrings("IHDR", png[12..16]);
            const width = std.mem.readInt(u32, png[16..20], .big);
            const height = std.mem.readInt(u32, png[20..24], .big);
            try t.expectEqual(@as(u8, 8), png[24]);
            try t.expectEqual(@as(u8, 6), png[25]);

            var idat_bytes: std.ArrayList(u8) = .empty;
            defer idat_bytes.deinit(al);
            var pos: usize = png_signature.len;
            while (pos + 12 <= png.len) {
                const len: usize = std.mem.readInt(u32, png[pos..][0..4], .big);
                const ctype = png[pos + 4 ..][0..4];
                const payload = png[pos + 8 ..][0..len];
                var crc = std.hash.Crc32.init();
                crc.update(ctype);
                crc.update(payload);
                try t.expectEqual(crc.final(), std.mem.readInt(u32, png[pos + 8 + len ..][0..4], .big));
                if (std.mem.eql(u8, ctype, "IDAT")) try idat_bytes.appendSlice(al, payload);
                pos += 12 + len;
            }

            var in_reader = std.Io.Reader.fixed(idat_bytes.items);
            const dec_buf = try al.alloc(u8, std.compress.flate.max_window_len);
            defer al.free(dec_buf);
            var decomp = std.compress.flate.Decompress.init(&in_reader, .zlib, dec_buf);
            const row_bytes: usize = @as(usize, width) * 4;
            const scanline = try al.alloc(u8, row_bytes + 1);
            defer al.free(scanline);
            const rgba = try al.alloc(u8, row_bytes * height);
            errdefer al.free(rgba);
            for (0..height) |y| {
                try decomp.reader.readSliceAll(scanline);
                const filter = scanline[0];
                const dst = rgba[y * row_bytes ..][0..row_bytes];
                if (filter == 0) {
                    @memcpy(dst, scanline[1..]);
                } else if (filter == 1) {
                    @memcpy(dst[0..4], scanline[1..5]);
                    var i: usize = 4;
                    while (i < row_bytes) : (i += 1) {
                        dst[i] = scanline[1 + i] +% dst[i - 4];
                    }
                } else return error.UnexpectedFilter;
            }
            return .{ .w = width, .h = height, .rgba = rgba };
        }
    }.run;

    // 1. 32bpp bottom-up BI_RGB with all-zero alpha (PrintScreen / Paint screenshot)
    {
        var dib: [40 + 2 * 2 * 4]u8 = @splat(0);
        std.mem.writeInt(u32, dib[0..4], 40, .little);
        std.mem.writeInt(i32, dib[4..8], 2, .little);
        std.mem.writeInt(i32, dib[8..12], 2, .little); // bottom-up
        std.mem.writeInt(u16, dib[12..14], 1, .little);
        std.mem.writeInt(u16, dib[14..16], 32, .little);
        // Bottom row (y=1): Blue, Green (BGRA with A=0)
        dib[40..44].* = .{ 255, 0, 0, 0 };
        dib[44..48].* = .{ 0, 255, 0, 0 };
        // Top row (y=0): Red, White (BGRA with A=0)
        dib[48..52].* = .{ 0, 0, 255, 0 };
        dib[52..56].* = .{ 255, 255, 255, 0 };
        const png = (try dibToPngAlloc(alloc, &dib)) orelse return error.ExpectedPng;
        defer alloc.free(png);
        const img = try decodeTestPng(alloc, png);
        defer alloc.free(img.rgba);
        try t.expectEqual(@as(u32, 2), img.w);
        try t.expectEqual(@as(u32, 2), img.h);
        // All-zero alpha must be promoted to opaque 255, and rows flipped to top-down RGBA.
        try t.expectEqualSlices(u8, &.{
            255, 0,   0,   255, 255, 255, 255, 255,
            0,   0,   255, 255, 0,   255, 0,   255,
        }, img.rgba);

        // trimPngToIend strips trailing GlobalSize heap padding cleanly.
        const padded = try alloc.alloc(u8, png.len + 11);
        defer alloc.free(padded);
        @memcpy(padded[0..png.len], png);
        @memset(padded[png.len..], 0);
        try t.expectEqual(png.len, trimPngToIend(padded).?.len);
    }

    // 2. 32bpp top-down with real alpha (preserves alpha=0 and alpha=128)
    {
        var dib: [40 + 2 * 4]u8 = @splat(0);
        std.mem.writeInt(u32, dib[0..4], 40, .little);
        std.mem.writeInt(i32, dib[4..8], 2, .little);
        std.mem.writeInt(i32, dib[8..12], -1, .little); // top-down
        std.mem.writeInt(u16, dib[12..14], 1, .little);
        std.mem.writeInt(u16, dib[14..16], 32, .little);
        dib[40..44].* = .{ 10, 20, 30, 0 };
        dib[44..48].* = .{ 40, 50, 60, 128 };
        const png = (try dibToPngAlloc(alloc, &dib)) orelse return error.ExpectedPng;
        defer alloc.free(png);
        const img = try decodeTestPng(alloc, png);
        defer alloc.free(img.rgba);
        try t.expectEqualSlices(u8, &.{ 30, 20, 10, 0, 60, 50, 40, 128 }, img.rgba);
    }

    // 3. 24bpp bottom-up with 4-byte row padding (1x2 -> stride=4, 1 pad byte per row)
    {
        var dib: [40 + 2 * 4]u8 = @splat(0);
        std.mem.writeInt(u32, dib[0..4], 40, .little);
        std.mem.writeInt(i32, dib[4..8], 1, .little);
        std.mem.writeInt(i32, dib[8..12], 2, .little);
        std.mem.writeInt(u16, dib[12..14], 1, .little);
        std.mem.writeInt(u16, dib[14..16], 24, .little);
        dib[40..43].* = .{ 1, 2, 3 }; // bottom pixel
        dib[44..47].* = .{ 4, 5, 6 }; // top pixel
        const png = (try dibToPngAlloc(alloc, &dib)) orelse return error.ExpectedPng;
        defer alloc.free(png);
        const img = try decodeTestPng(alloc, png);
        defer alloc.free(img.rgba);
        try t.expectEqualSlices(u8, &.{ 6, 5, 4, 255, 3, 2, 1, 255 }, img.rgba);
    }

    // 4. 16bpp BI_BITFIELDS RGB565
    {
        var dib: [40 + 12 + 4]u8 = @splat(0);
        std.mem.writeInt(u32, dib[0..4], 40, .little);
        std.mem.writeInt(i32, dib[4..8], 1, .little);
        std.mem.writeInt(i32, dib[8..12], -1, .little);
        std.mem.writeInt(u16, dib[12..14], 1, .little);
        std.mem.writeInt(u16, dib[14..16], 16, .little);
        std.mem.writeInt(u32, dib[16..20], w.BI_BITFIELDS, .little);
        std.mem.writeInt(u32, dib[40..44], 0xF800, .little);
        std.mem.writeInt(u32, dib[44..48], 0x07E0, .little);
        std.mem.writeInt(u32, dib[48..52], 0x001F, .little);
        std.mem.writeInt(u16, dib[52..54], 0xF800, .little); // pure red
        const png = (try dibToPngAlloc(alloc, &dib)) orelse return error.ExpectedPng;
        defer alloc.free(png);
        const img = try decodeTestPng(alloc, png);
        defer alloc.free(img.rgba);
        try t.expectEqualSlices(u8, &.{ 255, 0, 0, 255 }, img.rgba);
    }

    // 5. WIC decode -> straight RGBA -> PNG encode (used for CF_HDROP non-PNG image files).
    {
        var bmp: [14 + 40 + 2 * 4]u8 = @splat(0);
        bmp[0] = 'B';
        bmp[1] = 'M';
        std.mem.writeInt(u32, bmp[2..6], bmp.len, .little);
        std.mem.writeInt(u32, bmp[10..14], 54, .little);
        std.mem.writeInt(u32, bmp[14..18], 40, .little);
        std.mem.writeInt(i32, bmp[18..22], 2, .little);
        std.mem.writeInt(i32, bmp[22..26], -1, .little);
        std.mem.writeInt(u16, bmp[26..28], 1, .little);
        std.mem.writeInt(u16, bmp[28..30], 32, .little);
        bmp[54..58].* = .{ 0, 128, 255, 255 }; // BGRA -> RGBA (255, 128, 0, 255)
        bmp[58..62].* = .{ 255, 0, 64, 255 }; // BGRA -> RGBA (64, 0, 255, 255)
        const png = (try decodeWicImageToPng(alloc, &bmp)) orelse return error.ExpectedWicPng;
        defer alloc.free(png);
        const img = try decodeTestPng(alloc, png);
        defer alloc.free(img.rgba);
        try t.expectEqual(@as(u32, 2), img.w);
        try t.expectEqual(@as(u32, 1), img.h);
        try t.expectEqualSlices(u8, &.{ 255, 128, 0, 255, 64, 0, 255, 255 }, img.rgba);
    }

    // 6. Invalid / truncated DIBs return null cleanly without crashing.
    try t.expect((try dibToPngAlloc(alloc, "short")) == null);
    var bad: [40]u8 = @splat(0);
    std.mem.writeInt(u32, bad[0..4], 40, .little);
    std.mem.writeInt(i32, bad[4..8], 10, .little);
    std.mem.writeInt(i32, bad[8..12], 10, .little);
    std.mem.writeInt(u16, bad[14..16], 32, .little);
    try t.expect((try dibToPngAlloc(alloc, &bad)) == null);
}

test "Win32 drawable and client rect stay aligned across minimize to maximize and restore" {
    const Probe = struct {
        fn onEvent(_: *anyopaque, _: ui.Event) void {}
        fn expectClientInsideWindow(win: *const Window) !void {
            var wr: w.RECT = .{};
            try std.testing.expect(w.GetWindowRect(win.hwnd, &wr) != 0);
            const sz = win.size();
            try std.testing.expect(sz.w > 0 and sz.h > 0);
            var origin = w.POINT{ .x = 0, .y = 0 };
            try std.testing.expect(w.ClientToScreen(win.hwnd, &origin) != 0);
            const right = origin.x + @as(i32, @intCast(sz.w));
            const bottom = origin.y + @as(i32, @intCast(sz.h));
            try std.testing.expect(origin.x >= wr.left and origin.y >= wr.top);
            try std.testing.expect(right <= wr.right and bottom <= wr.bottom);
        }
    };
    var marker: u8 = 0;
    var win: Window = undefined;
    try win.openConfigured(&marker, Probe.onEvent, false, .{ .width = 800, .height = 600, .defer_show = true });
    defer win.close();
    try std.testing.expect(win.needsInitialPresent());
    try std.testing.expect(w.IsWindowVisible(win.hwnd) == 0);
    try Probe.expectClientInsideWindow(&win);
    win.showAfterFirstPresent();
    try std.testing.expect(!win.needsInitialPresent());
    win.pump();
    try std.testing.expect(win.drawable());
    try Probe.expectClientInsideWindow(&win);

    // Normal -> Minimize: must report non-drawable and 0x0 size.
    win.caption(.minimize);
    w.Sleep(100);
    win.pump();
    try std.testing.expect(win.isMinimized());
    try std.testing.expect(!win.drawable());
    try std.testing.expectEqual(ui.Size{ .w = 0, .h = 0 }, win.size());

    // Minimized -> Maximize directly: client rect must stay inside the destination monitor's window rect.
    win.caption(.maximize);
    w.Sleep(100);
    win.pump();
    try std.testing.expect(!win.isMinimized());
    try std.testing.expect(win.isMaximized());
    try std.testing.expect(win.drawable());
    try std.testing.expect(win.size().w > 800 and win.size().h > 600);
    try Probe.expectClientInsideWindow(&win);

    // Maximized -> Minimize -> Restore via bringToFront: client rect must stay aligned.
    win.caption(.minimize);
    w.Sleep(100);
    win.pump();
    try std.testing.expect(!win.drawable());

    win.bringToFront();
    w.Sleep(100);
    win.pump();
    try std.testing.expect(!win.isMinimized());
    try std.testing.expect(win.isMaximized());
    try std.testing.expect(win.drawable());
    try Probe.expectClientInsideWindow(&win);

    // Maximized -> Minimize -> Restore via WM_SYSCOMMAND(SC_RESTORE) (taskbar click): client rect must stay aligned.
    win.caption(.minimize);
    w.Sleep(100);
    win.pump();
    try std.testing.expect(!win.drawable());

    _ = w.SendMessageW(win.hwnd, w.WM_SYSCOMMAND, w.SC_RESTORE, 0);
    w.Sleep(100);
    win.pump();
    try std.testing.expect(!win.isMinimized());
    try std.testing.expect(win.isMaximized());
    try std.testing.expect(win.drawable());
    try Probe.expectClientInsideWindow(&win);
}
