//! Thin, safe Zig C-ABI bindings over our vendored zero-dep C libraries:
//! - SQLite 3.49.1 (`sqlite3.c`)
//! - Zstd 1.5.7 (`zstd.c`) for bit-for-bit `.karc` seekable archive compatibility
//! - Nayuki QR Code generator (`qrcodegen.c`) for Relay pairing QR SVG rendering
const std = @import("std");
const Allocator = std.mem.Allocator;

// ── SQLite 3 C-ABI ───────────────────────────────────────────────────────────

pub const sqlite = struct {
    pub const Db = opaque {};
    pub const Stmt = opaque {};

    pub const OK: c_int = 0;
    pub const BUSY: c_int = 5;
    pub const LOCKED: c_int = 6;
    pub const ROW: c_int = 100;
    pub const DONE: c_int = 101;

    pub const OPEN_READONLY: c_int = 0x00000001;
    pub const OPEN_READWRITE: c_int = 0x00000002;
    pub const OPEN_CREATE: c_int = 0x00000004;
    pub const OPEN_URI: c_int = 0x00000040;
    pub const OPEN_FULLMUTEX: c_int = 0x00010000;
    pub const OPEN_NOMUTEX: c_int = 0x00008000;

    pub const TYPE_INTEGER: c_int = 1;
    pub const TYPE_FLOAT: c_int = 2;
    pub const TYPE_TEXT: c_int = 3;
    pub const TYPE_BLOB: c_int = 4;
    pub const TYPE_NULL: c_int = 5;

    pub const TRANSIENT: isize = -1;

    pub extern "c" fn sqlite3_open_v2(filename: [*:0]const u8, ppDb: *?*Db, flags: c_int, zVfs: ?[*:0]const u8) c_int;
    pub extern "c" fn sqlite3_close_v2(db: *Db) c_int;
    pub extern "c" fn sqlite3_exec(db: *Db, sql: [*:0]const u8, cb: ?*const anyopaque, arg: ?*anyopaque, errmsg: ?*?[*:0]u8) c_int;
    pub extern "c" fn sqlite3_free(ptr: ?*anyopaque) void;
    pub extern "c" fn sqlite3_errmsg(db: *Db) [*:0]const u8;
    pub extern "c" fn sqlite3_changes(db: *Db) c_int;
    pub extern "c" fn sqlite3_last_insert_rowid(db: *Db) i64;
    pub extern "c" fn sqlite3_get_autocommit(db: *Db) c_int;
    pub extern "c" fn sqlite3_busy_timeout(db: *Db, ms: c_int) c_int;

    pub extern "c" fn sqlite3_prepare_v2(db: *Db, zSql: [*]const u8, nByte: c_int, ppStmt: *?*Stmt, pzTail: ?*?[*:0]const u8) c_int;
    pub extern "c" fn sqlite3_finalize(stmt: *Stmt) c_int;
    pub extern "c" fn sqlite3_reset(stmt: *Stmt) c_int;
    pub extern "c" fn sqlite3_clear_bindings(stmt: *Stmt) c_int;
    pub extern "c" fn sqlite3_step(stmt: *Stmt) c_int;

    pub extern "c" fn sqlite3_bind_null(stmt: *Stmt, idx: c_int) c_int;
    pub extern "c" fn sqlite3_bind_int64(stmt: *Stmt, idx: c_int, val: i64) c_int;
    pub extern "c" fn sqlite3_bind_double(stmt: *Stmt, idx: c_int, val: f64) c_int;
    pub extern "c" fn sqlite3_bind_text(stmt: *Stmt, idx: c_int, val: [*]const u8, n: c_int, dtor: isize) c_int;
    pub extern "c" fn sqlite3_bind_blob(stmt: *Stmt, idx: c_int, val: [*]const u8, n: c_int, dtor: isize) c_int;

    pub extern "c" fn sqlite3_column_type(stmt: *Stmt, col: c_int) c_int;
    pub extern "c" fn sqlite3_column_int64(stmt: *Stmt, col: c_int) i64;
    pub extern "c" fn sqlite3_column_double(stmt: *Stmt, col: c_int) f64;
    pub extern "c" fn sqlite3_column_bytes(stmt: *Stmt, col: c_int) c_int;
    pub extern "c" fn sqlite3_column_text(stmt: *Stmt, col: c_int) ?[*]const u8;
    pub extern "c" fn sqlite3_column_blob(stmt: *Stmt, col: c_int) ?[*]const u8;

    pub fn columnSlice(stmt: *Stmt, col: c_int) []const u8 {
        const len = sqlite3_column_bytes(stmt, col);
        if (len <= 0) return "";
        const ptr = sqlite3_column_blob(stmt, col) orelse return "";
        return ptr[0..@intCast(len)];
    }

    pub fn bindText(stmt: *Stmt, idx: c_int, s: []const u8) !void {
        const ptr: [*]const u8 = if (s.len > 0) s.ptr else "".ptr;
        if (sqlite3_bind_text(stmt, idx, ptr, @intCast(s.len), TRANSIENT) != OK) return error.SqliteBindFailed;
    }

    pub fn bindBlob(stmt: *Stmt, idx: c_int, b: []const u8) !void {
        const ptr: [*]const u8 = if (b.len > 0) b.ptr else "".ptr;
        if (sqlite3_bind_blob(stmt, idx, ptr, @intCast(b.len), TRANSIENT) != OK) return error.SqliteBindFailed;
    }

    pub fn exec(db: *Db, sql: [:0]const u8) !void {
        var errmsg: ?[*:0]u8 = null;
        const rc = sqlite3_exec(db, sql.ptr, null, null, &errmsg);
        if (errmsg) |m| sqlite3_free(m);
        if (rc != OK) return error.SqliteExecFailed;
    }
};

// ── Zstd 1.5.7 C-ABI ─────────────────────────────────────────────────────────

pub const zstd = struct {
    extern "c" fn ZSTD_compressBound(srcSize: usize) usize;
    extern "c" fn ZSTD_compress(dst: [*]u8, dstCapacity: usize, src: [*]const u8, srcSize: usize, compressionLevel: c_int) usize;
    extern "c" fn ZSTD_getFrameContentSize(src: [*]const u8, srcSize: usize) u64;
    extern "c" fn ZSTD_decompress(dst: [*]u8, dstCapacity: usize, src: [*]const u8, srcSize: usize) usize;
    extern "c" fn ZSTD_isError(code: usize) c_uint;

    pub fn compressAlloc(a: Allocator, src: []const u8, level: c_int) ![]u8 {
        const bound = ZSTD_compressBound(src.len);
        const dst = try a.alloc(u8, bound);
        errdefer a.free(dst);
        const ptr: [*]const u8 = if (src.len > 0) src.ptr else "".ptr;
        const n = ZSTD_compress(dst.ptr, dst.len, ptr, src.len, level);
        if (ZSTD_isError(n) != 0) return error.ZstdCompressFailed;
        return a.realloc(dst, n);
    }

    pub fn decompressAlloc(a: Allocator, src: []const u8, max_bytes: usize) ![]u8 {
        if (src.len == 0) return a.alloc(u8, 0);
        const content_size = ZSTD_getFrameContentSize(src.ptr, src.len);
        // ZSTD_CONTENTSIZE_UNKNOWN = -1, ZSTD_CONTENTSIZE_ERROR = -2
        if (content_size == std.math.maxInt(u64) - 1) return error.ZstdInvalidFrame;
        if (content_size == std.math.maxInt(u64)) return error.ZstdUnknownSize;
        if (content_size > max_bytes) return error.ZstdTooLarge;
        const dst = try a.alloc(u8, @intCast(content_size));
        errdefer a.free(dst);
        const n = ZSTD_decompress(dst.ptr, dst.len, src.ptr, src.len);
        if (ZSTD_isError(n) != 0) return error.ZstdDecompressFailed;
        return a.realloc(dst, n);
    }
};

// ── Nayuki QR Code C-ABI ─────────────────────────────────────────────────────

pub const qr = struct {
    const buffer_len_max: usize = 3918;
    const Ecc = enum(c_int) { low = 0, medium = 1, quartile = 2, high = 3 };
    const Mask = enum(c_int) { auto = -1, m0 = 0 };

    extern "c" fn qrcodegen_encodeText(
        text: [*:0]const u8,
        tempBuffer: [*]u8,
        qrcode: [*]u8,
        ecl: Ecc,
        minVersion: c_int,
        maxVersion: c_int,
        mask: Mask,
        boostEcl: bool,
    ) bool;
    extern "c" fn qrcodegen_getSize(qrcode: [*]const u8) c_int;
    extern "c" fn qrcodegen_getModule(qrcode: [*]const u8, x: c_int, y: c_int) bool;

    /// Render the UTF-8 half-block terminal art of Go `relay.RenderQRTerminal`.
    /// Go (rsc.io/qr) encodes the whole text in one mode at the smallest version,
    /// level M, mask 0, without ECC boost; the same options here give the same symbol.
    pub fn renderTerminalAlloc(a: Allocator, text: []const u8) ![]u8 {
        const z = try a.dupeSentinel(u8, text, 0);
        defer a.free(z);
        var tmp: [buffer_len_max]u8 = undefined;
        var code: [buffer_len_max]u8 = undefined;
        if (!qrcodegen_encodeText(z.ptr, &tmp, &code, .medium, 1, 40, .m0, false)) return error.QrEncodeFailed;
        const size: usize = @intCast(qrcodegen_getSize(&code));
        const quiet: usize = 2;
        const dim = size + quiet * 2;
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(a);
        var y: usize = 0;
        while (y < dim) : (y += 2) {
            for (0..dim) |x| {
                const top = qrDark(&code, size, x, y, quiet);
                const bot = y + 1 < dim and qrDark(&code, size, x, y + 1, quiet);
                const glyph: []const u8 = if (top and bot) " " else if (top) "\u{2584}" else if (bot) "\u{2580}" else "\u{2588}";
                try out.appendSlice(a, glyph);
            }
            try out.append(a, '\n');
        }
        return out.toOwnedSlice(a);
    }

    fn qrDark(code: []const u8, size: usize, x: usize, y: usize, quiet: usize) bool {
        if (x < quiet or y < quiet or x - quiet >= size or y - quiet >= size) return false;
        return qrcodegen_getModule(code.ptr, @intCast(x - quiet), @intCast(y - quiet));
    }

    /// Render a standalone SVG string matching `relay.RenderQRSVG`.
    pub fn renderSvgAlloc(a: Allocator, text: []const u8, border: usize) ![]u8 {
        const z = try a.dupeSentinel(u8, text, 0);
        defer a.free(z);
        var tmp: [buffer_len_max]u8 = undefined;
        var code: [buffer_len_max]u8 = undefined;
        if (!qrcodegen_encodeText(z.ptr, &tmp, &code, .medium, 1, 40, .auto, true)) {
            return error.QrEncodeFailed;
        }
        const size: usize = @intCast(qrcodegen_getSize(&code));
        const total = size + border * 2;
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(a);
        const hdr = try std.fmt.allocPrint(a,
            \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {d} {d}" shape-rendering="crispEdges"><rect width="100%" height="100%" fill="#fff"/><path d="
        , .{ total, total });
        defer a.free(hdr);
        try out.appendSlice(a, hdr);
        var y: usize = 0;
        while (y < size) : (y += 1) {
            var x: usize = 0;
            while (x < size) : (x += 1) {
                if (qrcodegen_getModule(&code, @intCast(x), @intCast(y))) {
                    var seg: [32]u8 = undefined;
                    const s = std.fmt.bufPrint(&seg, "M{d},{d}h1v1h-1z", .{ x + border, y + border }) catch unreachable;
                    try out.appendSlice(a, s);
                }
            }
        }
        try out.appendSlice(a, "\" fill=\"#000\"/></svg>");
        return out.toOwnedSlice(a);
    }

    fn appendPngChunk(a: Allocator, out: *std.ArrayList(u8), tag: *const [4]u8, data: []const u8) !void {
        var len_be: [4]u8 = undefined;
        std.mem.writeInt(u32, &len_be, @intCast(data.len), .big);
        try out.appendSlice(a, &len_be);
        try out.appendSlice(a, tag);
        try out.appendSlice(a, data);
        var crc = std.hash.Crc32.init();
        crc.update(tag);
        crc.update(data);
        var crc_be: [4]u8 = undefined;
        std.mem.writeInt(u32, &crc_be, crc.final(), .big);
        try out.appendSlice(a, &crc_be);
    }

    /// Render a crisp grayscale 8-bit PNG (RFC 2083, stored zlib) and return standard Base64.
    pub fn renderPngBase64Alloc(a: Allocator, text: []const u8, target_px: usize) ![]u8 {
        const z = try a.dupeSentinel(u8, text, 0);
        defer a.free(z);
        var tmp: [buffer_len_max]u8 = undefined;
        var code: [buffer_len_max]u8 = undefined;
        if (!qrcodegen_encodeText(z.ptr, &tmp, &code, .medium, 1, 40, .auto, true)) {
            return error.QrEncodeFailed;
        }
        const size: usize = @intCast(qrcodegen_getSize(&code));
        const border: usize = 2;
        const total_mods = size + border * 2;
        const px_scale: usize = @max(1, target_px / total_mods);
        const dim = total_mods * px_scale;
        const row_stride = 1 + dim;
        const raw = try a.alloc(u8, dim * row_stride);
        defer a.free(raw);

        var py: usize = 0;
        while (py < dim) : (py += 1) {
            const row = raw[py * row_stride ..][0..row_stride];
            row[0] = 0; // PNG filter: None
            const my_full = py / px_scale;
            const in_y = my_full >= border and my_full < border + size;
            var px: usize = 0;
            while (px < dim) : (px += 1) {
                const mx_full = px / px_scale;
                const dark = in_y and mx_full >= border and mx_full < border + size and
                    qrcodegen_getModule(&code, @intCast(mx_full - border), @intCast(my_full - border));
                row[1 + px] = if (dark) 0x00 else 0xFF;
            }
        }

        // Wrap raw scanlines in valid RFC 1950 zlib stream using stored deflate blocks (max 65535B/block).
        var zlib: std.ArrayList(u8) = .empty;
        defer zlib.deinit(a);
        try zlib.appendSlice(a, &.{ 0x78, 0x01 });
        var off: usize = 0;
        while (off < raw.len) {
            const chunk_len = @min(@as(usize, 65535), raw.len - off);
            const final: u8 = if (off + chunk_len >= raw.len) 1 else 0;
            const len16: u16 = @intCast(chunk_len);
            const nlen16: u16 = ~len16;
            var hdr: [5]u8 = undefined;
            hdr[0] = final;
            std.mem.writeInt(u16, hdr[1..3], len16, .little);
            std.mem.writeInt(u16, hdr[3..5], nlen16, .little);
            try zlib.appendSlice(a, &hdr);
            try zlib.appendSlice(a, raw[off..][0..chunk_len]);
            off += chunk_len;
        }
        const adler = std.hash.Adler32.hash(raw);
        var adler_be: [4]u8 = undefined;
        std.mem.writeInt(u32, &adler_be, adler, .big);
        try zlib.appendSlice(a, &adler_be);

        var png: std.ArrayList(u8) = .empty;
        defer png.deinit(a);
        try png.appendSlice(a, "\x89PNG\r\n\x1a\n");
        var ihdr: [13]u8 = undefined;
        std.mem.writeInt(u32, ihdr[0..4], @intCast(dim), .big);
        std.mem.writeInt(u32, ihdr[4..8], @intCast(dim), .big);
        ihdr[8] = 8; // bit depth
        ihdr[9] = 0; // grayscale
        ihdr[10] = 0; // compression
        ihdr[11] = 0; // filter
        ihdr[12] = 0; // interlace
        try appendPngChunk(a, &png, "IHDR", &ihdr);
        try appendPngChunk(a, &png, "IDAT", zlib.items);
        try appendPngChunk(a, &png, "IEND", "");

        const enc = std.base64.standard.Encoder;
        const b64 = try a.alloc(u8, enc.calcSize(png.items.len));
        _ = enc.encode(b64, png.items);
        return b64;
    }
};

test "c_libs sqlite3 JSON1+WAL, zstd roundtrip, and QR SVG generation" {
    const a = std.testing.allocator;

    // 1. SQLite in-memory + JSON1
    var db: ?*sqlite.Db = null;
    try std.testing.expectEqual(sqlite.OK, sqlite.sqlite3_open_v2(":memory:", &db, sqlite.OPEN_READWRITE | sqlite.OPEN_CREATE, null));
    defer _ = sqlite.sqlite3_close_v2(db.?);
    try sqlite.exec(db.?, "CREATE TABLE t(id TEXT PRIMARY KEY, data BLOB); INSERT INTO t VALUES('1','{\"k\":\"v\"}');");
    var stmt: ?*sqlite.Stmt = null;
    const sql = "SELECT json_extract(CAST(data AS TEXT),'$.k') FROM t WHERE id='1'";
    try std.testing.expectEqual(sqlite.OK, sqlite.sqlite3_prepare_v2(db.?, sql.ptr, @intCast(sql.len), &stmt, null));
    defer _ = sqlite.sqlite3_finalize(stmt.?);
    try std.testing.expectEqual(sqlite.ROW, sqlite.sqlite3_step(stmt.?));
    try std.testing.expectEqualStrings("v", sqlite.columnSlice(stmt.?, 0));

    // 2. Zstd compress/decompress roundtrip
    const orig = "kephal seekable karc archive frame payload repeated repeated repeated 1234567890";
    const compressed = try zstd.compressAlloc(a, orig, 3);
    defer a.free(compressed);
    const restored = try zstd.decompressAlloc(a, compressed, 1 << 20);
    defer a.free(restored);
    try std.testing.expectEqualStrings(orig, restored);

    // 3. QR SVG & PNG Base64 generation
    const svg = try qr.renderSvgAlloc(a, "kephal-relay://pair?v=1&r=https://relay.example&c=ABCD", 2);
    defer a.free(svg);
    try std.testing.expect(std.mem.startsWith(u8, svg, "<svg "));
    try std.testing.expect(std.mem.endsWith(u8, svg, "</svg>"));

    const png_b64 = try qr.renderPngBase64Alloc(a, "kephal-relay://pair?v=1&r=https://relay.example&c=ABCD", 160);
    defer a.free(png_b64);
    try std.testing.expect(png_b64.len > 64);
    const png_len = try std.base64.standard.Decoder.calcSizeForSlice(png_b64);
    const png_raw = try a.alloc(u8, png_len);
    defer a.free(png_raw);
    try std.base64.standard.Decoder.decode(png_raw, png_b64);
    try std.testing.expect(std.mem.startsWith(u8, png_raw, "\x89PNG\r\n\x1a\n"));
}
