// Copyright (c) 2026 Bintis@Xiryn
// SPDX-License-Identifier: MIT
const std = @import("std");
const com = @import("kit_com");
const c = com.c;
const call = com.call;
const release = com.release;
const ok = com.ok;
const Allocator = std.mem.Allocator;

const iid_factory = com.guid("0439fc60-ca44-4994-8dee-3a9af7b732ec");
const iid_face2 = com.guid("d8b768ff-64bc-4e66-982b-ec8e87f693f7");
const iid_local = com.guid("b2d9f3ec-c9fe-4a11-a2ec-d86208f7c0a2");
const iid_source = com.guid("688e1a58-5094-47c8-adc8-fbcea60ae92b");
const iid_unknown = com.guid("00000000-0000-0000-c000-000000000046");
const default_family = std.unicode.utf8ToUtf16LeStringLiteral("Segoe UI");

const Source = extern struct {
    table: *const [8]*const anyopaque = &methods,
    text: [*]const u16,
    len: u32,
    locale: [*:0]const u16,

    const methods = [8]*const anyopaque{
        &query, &count, &count, &after, &before, &direction, &localeAt, &numbers,
    };

    fn query(s: *Source, iid: *const c.GUID, out: *?*anyopaque) callconv(.winapi) i32 {
        const known = same(iid, &iid_source) or same(iid, &iid_unknown);
        out.* = if (known) s else null;
        return if (known) 0 else @bitCast(@as(u32, 0x80004002));
    }

    fn count(_: *Source) callconv(.winapi) u32 {
        return 1;
    }

    fn after(s: *Source, at: u32, text: *?[*]const u16, len: *u32) callconv(.winapi) i32 {
        text.* = if (at < s.len) s.text + at else null;
        len.* = s.len -| at;
        return 0;
    }

    fn before(s: *Source, at: u32, text: *?[*]const u16, len: *u32) callconv(.winapi) i32 {
        const inside = at > 0 and at <= s.len;
        text.* = if (inside) s.text else null;
        len.* = if (inside) at else 0;
        return 0;
    }

    fn direction(_: *Source) callconv(.winapi) i32 {
        return 0;
    }

    fn localeAt(s: *Source, at: u32, len: *u32, out: *?[*:0]const u16) callconv(.winapi) i32 {
        len.* = s.len -| at;
        out.* = s.locale;
        return 0;
    }

    fn numbers(s: *Source, at: u32, len: *u32, out: *?*anyopaque) callconv(.winapi) i32 {
        len.* = s.len -| at;
        out.* = null;
        return 0;
    }
};

fn same(a: *const c.GUID, b: *const c.GUID) bool {
    return std.mem.eql(u8, std.mem.asBytes(a), std.mem.asBytes(b));
}

pub const System = struct {
    factory: *c.IDWriteFactory2,
    collection: *c.IDWriteFontCollection,
    mapper: *c.IDWriteFontFallback,
    params: ?*c.IDWriteRenderingParams = null,
    locale: [85:0]u16 = @splat(0),
    pub fn init() error{Unavailable}!System {
        var factory: ?*c.IDWriteFactory2 = null;
        const made = c.DWriteCreateFactory(0, &iid_factory, @ptrCast(&factory));
        if (!ok(made)) return error.Unavailable;
        errdefer release(factory);
        var collection: ?*c.IDWriteFontCollection = null;
        const listed = call(factory.?, "GetSystemFontCollection", .{ &collection, 0 });
        if (!ok(listed)) return error.Unavailable;
        errdefer release(collection);
        var mapper: ?*c.IDWriteFontFallback = null;
        if (!ok(call(factory.?, "GetSystemFontFallback", .{&mapper}))) return error.Unavailable;
        var s: System = .{ .factory = factory.?, .collection = collection.?, .mapper = mapper.? };
        _ = c.GetUserDefaultLocaleName(&s.locale, s.locale.len);
        _ = call(s.factory, "CreateRenderingParams", .{&s.params});
        return s;
    }

    pub fn deinit(s: *System) void {
        release(s.params);
        release(s.mapper);
        release(s.collection);
        release(s.factory);
    }

    // Enumerate the same collection that FindFamilyName resolves, including
    // per-user installs. Keep one localized name per family, not per style.
    pub fn families(s: *const System, a: Allocator) ![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        errdefer {
            for (out.items) |item| a.free(item);
            out.deinit(a);
        }
        const count = call(s.collection, "GetFontFamilyCount", .{});
        try out.ensureTotalCapacity(a, count);
        for (0..count) |i| {
            var family: ?*c.IDWriteFontFamily = null;
            if (!ok(call(s.collection, "GetFontFamily", .{ i, &family }))) continue;
            defer release(family);
            var names: ?*c.IDWriteLocalizedStrings = null;
            if (!ok(call(family.?, "GetFamilyNames", .{&names}))) continue;
            defer release(names);
            var index: u32 = 0;
            var found: c.BOOL = 0;
            for ([_][*:0]const u16{ &s.locale, std.unicode.utf8ToUtf16LeStringLiteral("en-us") }) |locale| {
                if (ok(call(names.?, "FindLocaleName", .{ locale, &index, &found })) and found != 0) break;
            } else index = 0;
            var len: u32 = 0;
            if (!ok(call(names.?, "GetStringLength", .{ index, &len })) or len == 0 or len >= 32768) continue;
            const wide = try a.alloc(u16, len + 1);
            defer a.free(wide);
            if (!ok(call(names.?, "GetString", .{ index, wide.ptr, len + 1 }))) continue;
            const name = std.unicode.utf16LeToUtf8Alloc(a, wide[0..len]) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => continue,
            };
            out.appendAssumeCapacity(name);
        }
        std.mem.sort([]const u8, out.items, {}, struct {
            fn less(_: void, x: []const u8, y: []const u8) bool {
                return std.ascii.lessThanIgnoreCase(x, y);
            }
        }.less);
        return try out.toOwnedSlice(a);
    }

    pub fn match(s: *const System, gpa: Allocator, family_name: []const u8, weight: u16, italic: bool) ?Resolved {
        const name = std.unicode.utf8ToUtf16LeAllocZ(gpa, family_name) catch return null;
        defer gpa.free(name);
        var at: u32 = 0;
        var exists: c.BOOL = 0;
        const looked = call(s.collection, "FindFamilyName", .{ name.ptr, &at, &exists });
        if (!ok(looked) or exists == 0) return null;
        var family: ?*c.IDWriteFontFamily = null;
        if (!ok(call(s.collection, "GetFontFamily", .{ at, &family }))) return null;
        defer release(family);
        var font: ?*c.IDWriteFont = null;
        const slant: u32 = if (italic) 2 else 0;
        const matched = call(family.?, "GetFirstMatchingFont", .{
            weight,
            5,
            slant,
            &font,
        });
        if (!ok(matched)) return null;
        defer release(font);
        return resolve(gpa, font.?);
    }

    pub fn map(s: *const System, gpa: Allocator, scalar: u21, weight: u16, italic: bool, family_name: []const u8) ?Resolved {
        var bytes: [4]u8 = undefined;
        const size = std.unicode.utf8Encode(scalar, &bytes) catch return null;
        var wide: [2]u16 = undefined;
        const n: u32 = @intCast(std.unicode.utf8ToUtf16Le(&wide, bytes[0..size]) catch return null);
        var source: Source = .{ .text = &wide, .len = n, .locale = &s.locale };
        var mapped: u32 = 0;
        var font: ?*c.IDWriteFont = null;
        var scale: f32 = 1;
        const slant: u32 = if (italic) 2 else 0;
        const base = std.unicode.utf8ToUtf16LeAllocZ(gpa, family_name) catch return null;
        defer gpa.free(base);
        const result = call(s.mapper, "MapCharacters", .{
            &source,
            0,
            n,
            s.collection,
            if (base.len > 0) base.ptr else default_family,
            weight,
            slant,
            5,
            &mapped,
            &font,
            &scale,
        });
        if (!ok(result)) return null;
        const chosen = font orelse return null;
        defer release(chosen);
        return resolve(gpa, chosen);
    }
};

/// Use the same file and collection index as the shaper, including for
/// cached fallback faces opened without a family lookup.
pub const Face = struct {
    handle: *c.IDWriteFontFace2,
    metrics: c.DWRITE_FONT_METRICS,
    last_grid: ?Grid = null,

    const Grid = struct {
        px: f32,
        mode: c.DWRITE_RENDERING_MODE,
        fit: c.DWRITE_GRID_FIT_MODE,
    };

    fn rendering(face: *Face, system: *const System, px: f32) Grid {
        if (face.last_grid) |grid| if (grid.px == px) return grid;
        var mode: c.DWRITE_RENDERING_MODE = 0;
        var fit: c.DWRITE_GRID_FIT_MODE = 0;
        const recommended = call(face.handle, "IDWriteFontFace2_GetRecommendedRenderingMode", .{
            px, 96.0, 96.0, null, 0, c.DWRITE_OUTLINE_THRESHOLD_ANTIALIASED, c.DWRITE_MEASURING_MODE_NATURAL, system.params, &mode, &fit,
        });
        if (!ok(recommended) or mode == 0 or mode == c.DWRITE_RENDERING_MODE_OUTLINE) mode = c.DWRITE_RENDERING_MODE_NATURAL_SYMMETRIC;
        const grid = Grid{ .px = px, .mode = mode, .fit = fit };
        face.last_grid = grid;
        return grid;
    }

    /// Number of distinct grayscale mask positions in one device pixel.
    pub fn positions(face: *Face, system: *const System, px: f32) u8 {
        return switch (face.rendering(system, px).mode) {
            c.DWRITE_RENDERING_MODE_ALIASED, c.DWRITE_RENDERING_MODE_GDI_CLASSIC, c.DWRITE_RENDERING_MODE_GDI_NATURAL => 1,
            c.DWRITE_RENDERING_MODE_NATURAL => 8,
            else => 4,
        };
    }

    pub fn open(s: *const System, a: Allocator, path: []const u8, index: u32) ?Face {
        const wide = std.unicode.utf8ToUtf16LeAllocZ(a, path) catch return null;
        defer a.free(wide);
        var file: ?*c.IDWriteFontFile = null;
        if (!ok(call(s.factory, "CreateFontFileReference", .{ wide.ptr, null, &file }))) return null;
        defer release(file);
        var supported: c.BOOL = 0;
        var kind: c.DWRITE_FONT_FILE_TYPE = 0;
        var format: c.DWRITE_FONT_FACE_TYPE = 0;
        var count: u32 = 0;
        if (!ok(call(file.?, "Analyze", .{ &supported, &kind, &format, &count })) or supported == 0 or index >= count) return null;
        var base: ?*c.IDWriteFontFace = null;
        if (!ok(call(s.factory, "CreateFontFace", .{ format, 1, &file, index, 0, &base }))) return null;
        defer release(base);
        var metrics: c.DWRITE_FONT_METRICS = .{};
        call(base.?, "GetMetrics", .{&metrics});
        if (metrics.designUnitsPerEm == 0) return null;
        return .{ .handle = com.query(c.IDWriteFontFace2, base.?, &iid_face2) orelse return null, .metrics = metrics };
    }

    pub fn deinit(face: Face) void {
        release(face.handle);
    }

    const Mask = struct {
        left: i32,
        top: i32,
        width: u32,
        height: u32,
        advance: f32,
        pixels: []const u8,
    };

    /// Grayscale coverage works on translucent surfaces. Only the temporary
    /// tightly packed mask is needed before copying into the shared R8 atlas.
    pub fn raster(face: *Face, system: *const System, scratch: *std.ArrayList(u8), a: Allocator, id: u16, px: f32, x: f32) !?Mask {
        var gm: c.DWRITE_GLYPH_METRICS = .{};
        if (!ok(call(face.handle, "GetDesignGlyphMetrics", .{ &id, 1, &gm, 0 }))) return null;
        const advance = @as(f32, @floatFromInt(gm.advanceWidth)) * px / @as(f32, @floatFromInt(face.metrics.designUnitsPerEm));
        const run = c.DWRITE_GLYPH_RUN{
            .fontFace = @ptrCast(face.handle),
            .fontEmSize = px,
            .glyphCount = 1,
            .glyphIndices = &id,
            .glyphAdvances = &advance,
        };
        const grid = face.rendering(system, px);
        var analysis: ?*c.IDWriteGlyphRunAnalysis = null;
        if (!ok(call(system.factory, "IDWriteFactory2_CreateGlyphRunAnalysis", .{
            &run, null, grid.mode, c.DWRITE_MEASURING_MODE_NATURAL, grid.fit, c.DWRITE_TEXT_ANTIALIAS_MODE_GRAYSCALE, x, 0.0, &analysis,
        }))) return null;
        defer release(analysis);
        const texture = c.DWRITE_TEXTURE_ALIASED_1x1;
        var bounds: c.RECT = .{};
        if (!ok(call(analysis.?, "GetAlphaTextureBounds", .{ texture, &bounds }))) return null;
        const width = @as(i64, bounds.right) - bounds.left;
        const height = @as(i64, bounds.bottom) - bounds.top;
        if (width < 0 or height < 0 or width > 16382 or height > 16382) return null;
        const size: u32 = @intCast(width * height);
        try scratch.resize(a, size);
        if (size != 0 and !ok(call(analysis.?, "CreateAlphaTexture", .{ texture, &bounds, scratch.items.ptr, size }))) return null;
        return .{
            .left = bounds.left,
            .top = bounds.top,
            .width = @intCast(width),
            .height = @intCast(height),
            .advance = advance,
            .pixels = scratch.items,
        };
    }
};

pub const Resolved = struct { path: [:0]u8, index: c_int };
fn resolve(gpa: Allocator, font: *c.IDWriteFont) ?Resolved {
    var face: ?*c.IDWriteFontFace = null;
    if (!ok(call(font, "CreateFontFace", .{&face}))) return null;
    defer release(face);
    var count: u32 = 1;
    var file: ?*c.IDWriteFontFile = null;
    if (!ok(call(face.?, "GetFiles", .{ &count, &file }))) return null;
    const one = file orelse return null;
    defer release(one);
    var key: ?*const anyopaque = null;
    var size: u32 = 0;
    if (!ok(call(one, "GetReferenceKey", .{ &key, &size }))) return null;
    var loader: ?*c.IDWriteFontFileLoader = null;
    if (!ok(call(one, "GetLoader", .{&loader}))) return null;
    defer release(loader);
    const local = com.query(c.IDWriteLocalFontFileLoader, loader.?, &iid_local) orelse return null;
    defer release(local);
    var length: u32 = 0;
    if (!ok(call(local, "GetFilePathLengthFromKey", .{ key, size, &length })) or length == 0 or length >= 32768) return null;
    const wide = gpa.alloc(u16, length + 1) catch return null;
    defer gpa.free(wide);
    if (!ok(call(local, "GetFilePathFromKey", .{ key, size, wide.ptr, length + 1 }))) return null;
    const index: c_int = @intCast(call(face.?, "GetIndex", .{}));
    const path = std.unicode.utf16LeToUtf8AllocZ(gpa, wide[0..length]) catch return null;
    return .{ .path = path, .index = index };
}
