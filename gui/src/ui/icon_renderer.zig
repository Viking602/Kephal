//! Logical icon rectangles share the text engine's mask and premultiplied color atlases.
const std = @import("std");
const rich = @import("rich");
const Rect = @import("core").geometry.Rect;
const draw = @import("scene.zig");
const text = @import("text.zig");
const theme = @import("theme.zig");
pub const IconId = rich.icons.IconId;
pub const FileIconId = rich.file_icons.FileIconId;
const white = rich.svg.Color{ 255, 255, 255, 255 };

fn pixelSize(side: f32, scale: f32) !u16 {
    const physical = side * scale;
    if (!(scale > 0) or !std.math.isFinite(physical) or physical > 16382) return error.InvalidIconSize;
    return @intFromFloat(@max(1, @round(physical)));
}

fn centered(rect: Rect, w: f32, h: f32) Rect {
    return .{ .x = rect.x + (rect.w - w) / 2, .y = rect.y + (rect.h - h) / 2, .w = w, .h = h };
}

fn squareDest(rect: Rect, px: u16, scale: f32) draw.Rect {
    const side = draw.number(px);
    return .{ @round((rect.x + rect.w / 2) * scale - side / 2), @round((rect.y + rect.h / 2) * scale - side / 2), side, side };
}

fn pixels(rect: Rect, scale: f32) draw.Rect {
    return .{ rect.x * scale, rect.y * scale, rect.w * scale, rect.h * scale };
}

/// SVG rasterization is independent of the UI thread. The caller owns the
/// pixels and keeps the slug alive until the atlas has consumed the result.
pub const BrandBitmap = struct {
    slug: []const u8,
    px: u16,
    dark: bool,
    colored: bool,
    data: []u8,

    pub fn prepare(a: std.mem.Allocator, slug: []const u8, dip: f32, scale: f32, dark: bool) !BrandBitmap {
        return rasterize(a, slug, try pixelSize(dip, scale), dark);
    }

    fn rasterize(a: std.mem.Allocator, slug: []const u8, px: u16, dark: bool) !BrandBitmap {
        const source = try rich.ai_logo.resolveBrandSvg(a, slug, true);
        defer source.deinit(a);
        const current_color: rich.svg.Color = if (dark) white else .{ 0, 0, 0, 255 };
        const data = if (source.colored)
            try rich.svg.rasterizeRgba(a, source.svg, px, px, current_color, dark)
        else
            try rich.svg.rasterizeAlphaMask(a, source.svg, px, px);
        return .{ .slug = slug, .px = px, .dark = dark, .colored = source.colored, .data = data };
    }

    pub fn deinit(bitmap: BrandBitmap, a: std.mem.Allocator) void {
        a.free(bitmap.data);
    }
};

pub const IconAtlas = struct {
    const Variant = enum { mask, light, dark };
    const Key = union(enum) {
        icon: struct { id: IconId, px: u16 },
        motion: struct { part: @import("kubai_parts.zig").Part, px: u16 },
        brand: struct { id: u32, px: u16, variant: Variant },
        mark: struct { w: u16, h: u16, accent: [3]u8, variant: Variant },
        file: struct { id: FileIconId, px: u16, dark: bool },
    };
    const BrandKind = enum { unknown, missing, mask, color };
    const Brand = struct { id: u32, preferred: BrandKind = .unknown };
    const Image = struct {
        uv: draw.Rect,
        colored: bool,
        fn emit(image: Image, scene: *draw.Scene, dest: draw.Rect, tint: draw.Vec4) !void {
            if (image.colored) try scene.glyph(dest, image.uv, @splat(1), true) else try scene.maskQuad(dest, image.uv, tint);
        }
    };

    engine: *text.Engine,
    entries: std.AutoHashMapUnmanaged(Key, draw.Rect) = .empty,
    // Intern by string equality. Runtime and model IDs often borrow a frame arena.
    brands: std.StringHashMapUnmanaged(Brand) = .empty,

    pub fn init(engine: *text.Engine) IconAtlas {
        return .{ .engine = engine };
    }
    pub fn deinit(self: *IconAtlas) void {
        const a = self.engine.a;
        var keys = self.brands.keyIterator();
        while (keys.next()) |key| a.free(key.*);
        self.brands.deinit(a);
        self.entries.deinit(a);
    }

    pub fn motionMask(self: *IconAtlas, part: @import("kubai_parts.zig").Part, physical_size: f32) !draw.Rect {
        const px = try pixelSize(physical_size, 1);
        const key = Key{ .motion = .{ .part = part, .px = px } };
        if (self.entries.get(key)) |uv| return uv;
        const a = self.engine.a;
        try self.entries.ensureUnusedCapacity(a, 1);
        const mask = try rich.svg.rasterizeAlphaMask(a, part.svg(), px, px);
        defer a.free(mask);
        const uv = try self.engine.cacheMask(px, mask);
        self.entries.putAssumeCapacity(key, uv);
        return uv;
    }

    /// Pre-rasterize an icon into the shared mask atlas so first modal/view open
    /// never stalls on vector rasterization.
    pub fn warmIcon(self: *IconAtlas, id: IconId, dip_size: f32, scale: f32) void {
        const px = pixelSize(dip_size, scale) catch return;
        const key = Key{ .icon = .{ .id = id, .px = px } };
        if (self.entries.contains(key)) return;
        self.entries.ensureUnusedCapacity(self.engine.a, 1) catch return;
        const mask = rich.icons.rasterize(self.engine.a, id, px) catch return;
        defer self.engine.a.free(mask);
        const uv = self.engine.cacheMask(px, mask) catch return;
        self.entries.putAssumeCapacity(key, uv);
    }

    /// Pre-rasterize a brand SVG (color or mask) into the shared atlas so first
    /// popover/picker open never stalls on SVG inflation or filter blur.
    pub fn warmBrandSlug(self: *IconAtlas, slug: []const u8, dip_size: f32, scale: f32, dark: bool) void {
        if (slug.len == 0) return;
        const px = pixelSize(dip_size, scale) catch return;
        _ = self.brandImage(slug, px, dark) catch {};
    }

    pub fn warmRuntimeBrand(self: *IconAtlas, runtime_id: []const u8, dip_size: f32, scale: f32, dark: bool) void {
        if (runtime_id.len == 0) return;
        self.warmBrandSlug(rich.ai_logo.aiBrandSlug(runtime_id), dip_size, scale, dark);
    }

    pub fn warmAgentTileBrand(self: *IconAtlas, runtime_id: []const u8, tile_dip_size: f32, scale: f32, dark: bool) void {
        if (runtime_id.len == 0) return;
        self.warmBrandSlug(rich.ai_logo.aiBrandSlug(runtime_id), tile_dip_size * 0.62, scale, dark);
    }

    /// A null renderer records a quad for a batched Engine.prepare at frame end.
    pub fn drawIcon(self: *IconAtlas, scene: *draw.Scene, renderer: ?*draw.gpu.Renderer, id: IconId, rect: Rect, color: draw.Vec4, scale: f32) !void {
        if (rect.isEmpty()) return;
        const px = try pixelSize(@min(rect.w, rect.h), scale);
        const key = Key{ .icon = .{ .id = id, .px = px } };
        const uv = self.entries.get(key) orelse blk: {
            try self.entries.ensureUnusedCapacity(self.engine.a, 1);
            const mask = try rich.icons.rasterize(self.engine.a, id, px);
            defer self.engine.a.free(mask);
            const uv = try self.engine.cacheMask(px, mask);
            self.entries.putAssumeCapacity(key, uv);
            break :blk uv;
        };
        if (renderer) |r| try self.engine.prepare(r, scene);
        try scene.maskQuad(squareDest(rect, px, scale), uv, color);
    }

    pub fn drawBrand(self: *IconAtlas, scene: *draw.Scene, id: IconId, rect: Rect, ink: ?draw.Vec4, p: *const theme.Palette, scale: f32) !void {
        const slug: []const u8 = switch (id) {
            .kephal => return self.kephalMark(scene, rect, ink, p, scale),
            .codex => "openai",
            .agy => "antigravity",
            .gemini, .gemini_filled => "gemini",
            .claude, .pi, .dim, .opencode, .magpie => @tagName(id),
            else => return self.drawIcon(scene, null, id, rect, ink orelse p.accent, scale),
        };
        try self.drawBrandSlug(scene, slug, rect, ink, p, scale);
    }

    fn internBrand(self: *IconAtlas, slug: []const u8) !*Brand {
        if (self.brands.getPtr(slug)) |brand| return brand;
        const a = self.engine.a;
        try self.brands.ensureUnusedCapacity(a, 1);
        const owned = try a.dupe(u8, slug);
        const id = self.brands.count();
        const entry = self.brands.getOrPutAssumeCapacity(owned);
        entry.value_ptr.* = .{ .id = id };
        return entry.value_ptr;
    }

    fn brandImage(self: *IconAtlas, slug: []const u8, px: u16, dark: bool) !?Image {
        const brand = try self.internBrand(slug);
        const kind = brand.preferred;
        if (kind == .missing) return null;
        const color_variant: Variant = if (dark) .dark else .light;
        const key = Key{ .brand = .{ .id = brand.id, .px = px, .variant = if (kind == .color) color_variant else .mask } };
        if (kind != .unknown) {
            if (self.entries.get(key)) |uv| return .{ .uv = uv, .colored = kind == .color };
        }

        const a = self.engine.a;
        const bitmap = BrandBitmap.rasterize(a, slug, px, dark) catch |err| {
            if (err != error.BrandNotFound) return err;
            brand.preferred = .missing;
            return null;
        };
        defer bitmap.deinit(a);
        return try self.insertBrand(brand, bitmap);
    }

    pub fn cacheBrand(self: *IconAtlas, bitmap: BrandBitmap) !void {
        _ = try self.insertBrand(try self.internBrand(bitmap.slug), bitmap);
    }

    fn insertBrand(self: *IconAtlas, brand: *Brand, bitmap: BrandBitmap) !Image {
        const variant: Variant = if (!bitmap.colored) .mask else if (bitmap.dark) .dark else .light;
        const key = Key{ .brand = .{ .id = brand.id, .px = bitmap.px, .variant = variant } };
        // A click can win the race with background preparation.
        const uv = self.entries.get(key) orelse blk: {
            try self.entries.ensureUnusedCapacity(self.engine.a, 1);
            const uv = if (bitmap.colored) try self.engine.cacheColorIcon(bitmap.px, bitmap.data) else try self.engine.cacheMask(bitmap.px, bitmap.data);
            self.entries.putAssumeCapacity(key, uv);
            break :blk uv;
        };
        brand.preferred = if (bitmap.colored) .color else .mask;
        return .{ .uv = uv, .colored = bitmap.colored };
    }

    pub fn drawBrandSlug(self: *IconAtlas, scene: *draw.Scene, slug: []const u8, rect: Rect, mono_ink: ?draw.Vec4, p: *const theme.Palette, scale: f32) !void {
        if (rect.isEmpty()) return;
        const px = try pixelSize(@min(rect.w, rect.h), scale);
        const image = try self.brandImage(slug, px, p.dark) orelse
            return self.drawIcon(scene, null, .sparkles, rect, mono_ink orelse p.accent, scale);
        try image.emit(scene, squareDest(rect, px, scale), mono_ink orelse p.text);
    }

    pub fn drawRuntimeBrand(self: *IconAtlas, scene: *draw.Scene, runtime_id: []const u8, rect: Rect, mono_ink: ?draw.Vec4, p: *const theme.Palette, scale: f32) !void {
        return self.drawBrandSlug(scene, rich.ai_logo.aiBrandSlug(runtime_id), rect, mono_ink, p, scale);
    }

    pub fn drawModelBrand(self: *IconAtlas, scene: *draw.Scene, runtime_id: []const u8, model_id: []const u8, rect: Rect, mono_ink: ?draw.Vec4, p: *const theme.Palette, scale: f32) !void {
        return self.drawBrandSlug(scene, rich.ai_logo.modelBrandSlug(runtime_id, model_id), rect, mono_ink, p, scale);
    }

    pub fn drawKephalMark(self: *IconAtlas, scene: *draw.Scene, rect: Rect, p: *const theme.Palette, scale: f32) !void {
        return self.kephalMark(scene, rect, null, p, scale);
    }

    fn kephalMark(self: *IconAtlas, scene: *draw.Scene, rect: Rect, ink: ?draw.Vec4, p: *const theme.Palette, scale: f32) !void {
        if (rect.isEmpty()) return;
        const height = @min(rect.w / 2, rect.h);
        const w = try pixelSize(height * 2, scale);
        const h = try pixelSize(height, scale);
        var accent = [3]u8{ 0, 0, 0 };
        if (ink == null) {
            const brand_col = if (p.preset == .spring_missive)
                (if (p.dark) p.primary else p.primary_fill)
            else if (p.primary_fill[3] > 0)
                p.primary_fill
            else if (p.primary[3] > 0)
                p.primary
            else
                p.accent;
            for (&accent, brand_col[0..3]) |*out, ch| out.* = @intFromFloat(std.math.clamp(ch * 255, 0, 255));
        }
        const key = Key{ .mark = .{ .w = w, .h = h, .accent = accent, .variant = if (ink != null) .mask else if (p.dark) .dark else .light } };
        const uv = self.entries.get(key) orelse blk: {
            const a = self.engine.a;
            try self.entries.ensureUnusedCapacity(a, 1);
            const data = if (ink != null) try rich.kephal_brand.rasterizeMarkMono(a, w, h) else try rich.kephal_brand.rasterizeMarkColor(a, w, h, accent, p.dark);
            defer a.free(data);
            const uv = if (ink != null) try self.engine.cacheMaskRect(w, h, data) else try self.engine.cacheColorRect(w, h, data);
            self.entries.putAssumeCapacity(key, uv);
            break :blk uv;
        };
        const image = Image{ .uv = uv, .colored = ink == null };
        try image.emit(scene, pixels(centered(rect, height * 2, height), scale), ink orelse p.text);
    }

    pub fn drawAgentTile(self: *IconAtlas, scene: *draw.Scene, runtime_id: []const u8, rect: Rect, p: *const theme.Palette, glow: bool, scale: f32) !void {
        if (rect.isEmpty()) return;
        const size = @min(rect.w, rect.h);
        const icon_sz = size * 0.62;
        const px = try pixelSize(icon_sz, scale);
        const spec = rich.ai_logo.agentSpec(runtime_id, p.dark);
        const tile = centered(rect, size, size);
        const q = pixels(tile, scale);
        const rad = size * 0.30 * scale;
        const accent2 = theme.hex(spec.accent2);
        if (glow) try scene.shadow(q, rad, theme.withAlpha(accent2, 0.22), 4 * scale, q, false);
        if (spec.rainbow_rim) {
            try scene.gradient(q, rad, false, .{ q[0], q[1], q[0] + q[2], q[1] + q[3] }, &.{
                .{ .at = 0, .color = theme.hex(0x4285F4) }, .{ .at = 0.5, .color = theme.hex(0xA142F4) }, .{ .at = 1, .color = theme.hex(0xF4B400) },
            });
            const inner = tile.inset(.all(1));
            if (!inner.isEmpty()) try scene.box(pixels(inner, scale), @max(0, rad - scale), theme.hex(spec.tile));
        } else {
            try scene.border(q, rad, theme.hex(spec.tile), theme.withAlpha(accent2, 0.53), @splat(scale), false);
        }
        const slug = rich.ai_logo.aiBrandSlug(runtime_id);
        if (try self.brandImage(slug, px, p.dark)) |image| {
            try image.emit(scene, squareDest(tile, px, scale), theme.hex(spec.logo_mono));
        } else {
            var buf: [8]u8 = undefined;
            var label = try self.engine.layoutLines(scene.a, monogram(slug, &buf), .{ .px = @max(8, size * 0.50) * scale, .weight = .bold }, 0, .none, false);
            defer label.deinit();
            try label.emitGlyphs(scene, q[0] + (q[2] - label.metrics.width) / 2, q[1] + (q[3] - label.line_height) / 2, theme.hex(spec.accent));
        }
    }

    pub fn drawFileIcon(self: *IconAtlas, scene: *draw.Scene, id: FileIconId, rect: Rect, p: *const theme.Palette, scale: f32) !void {
        if (rect.isEmpty()) return;
        // One mask per symbol and pixel size, shared with controls in every theme.
        if (rich.file_icons.lineIcon(id) != null or id == .file_zig) {
            const ink = switch (id) {
                .file_generic, .file_binary, .file_doc, .file_log, .file_lock => p.icon_muted,
                .file_folder, .file_folder_open, .file_app, .file_sql, .file_code, .file_link, .file_web, .file_disc => p.info,
                .file_archive, .file_zig, .file_env, .file_json => p.warning,
                .file_sheet, .file_certificate, .file_diff => p.success,
                .file_pdf => p.danger,
                .file_slide, .file_git, .file_html => theme.hex(if (p.dark) 0xE8A686 else 0xAA5234),
                .file_config, .file_library, .file_video, .file_audio, .file_font => p.accent2,
                else => p.accent,
            };
            return self.drawIcon(scene, null, rich.icons.iconForFile(id), rect, ink, scale);
        }
        const dark = p.dark;
        const px = try pixelSize(@min(rect.w, rect.h), scale);
        const key = Key{ .file = .{ .id = id, .px = px, .dark = dark } };
        const uv = self.entries.get(key) orelse blk: {
            const a = self.engine.a;
            try self.entries.ensureUnusedCapacity(a, 1);
            const data = try rich.svg.rasterizeRgba(a, rich.file_icons.svgForFileIcon(id), px, px, white, dark);
            defer a.free(data);
            const uv = try self.engine.cacheColorIcon(px, data);
            self.entries.putAssumeCapacity(key, uv);
            break :blk uv;
        };
        try scene.glyph(squareDest(rect, px, scale), uv, @splat(1), true);
    }

    pub fn drawFileIconForPath(self: *IconAtlas, scene: *draw.Scene, path: []const u8, rect: Rect, p: *const theme.Palette, scale: f32) !void {
        return self.drawFileIcon(scene, rich.file_icons.iconForPath(path), rect, p, scale);
    }
};

pub fn monogram(name: []const u8, buf: *[8]u8) []const u8 {
    var words = std.mem.tokenizeAny(u8, name, "-_ ./");
    const first = words.next() orelse return "P";
    var len: usize = 0;
    const ascii_pair = first.len > 1 and std.ascii.isAscii(first[0]) and std.ascii.isAscii(first[1]);
    const second = words.next() orelse if (ascii_pair) first[1..] else "";
    for ([_][]const u8{ first, second }) |word| {
        const initial = @import("core").utf8.firstScalar(word) orelse continue;
        @memcpy(buf[len..][0..initial.len], initial);
        if (initial.len == 1) buf[len] = std.ascii.toUpper(buf[len]);
        len += initial.len;
    }
    return if (len == 0) "P" else buf[0..len];
}

test "monograms share two initials across project and icon labels" {
    const t = std.testing;
    var buf: [8]u8 = undefined;
    try t.expectEqualStrings("KE", monogram("kephal", &buf));
    try t.expectEqualStrings("A中", monogram("api/中文", &buf));
    try t.expectEqualStrings("中", monogram("中文", &buf));
    try t.expectEqualStrings("🌿🌱", monogram("🌿-🌱", &buf));
    try t.expectEqualStrings("P", monogram("\xe4\xb8", &buf));
    try t.expectEqualStrings("P", monogram(" /", &buf));
}

test "prepared settings logos use the same atlas entries as on-demand draws" {
    const t = std.testing;
    var engine = try text.Engine.init(t.allocator);
    defer engine.deinit();
    var atlas = IconAtlas.init(&engine);
    defer atlas.deinit();

    const prepared = try BrandBitmap.prepare(t.allocator, "antigravity", 26 * 0.56, 2, false);
    defer prepared.deinit(t.allocator);
    try t.expectEqual(29, prepared.px);
    try atlas.cacheBrand(prepared);
    const version = engine.version;
    const icon = (try atlas.brandImage("antigravity", 29, false)).?;
    try t.expect(icon.colored);
    try t.expectEqual(version, engine.version);

    // The other appearance needs its own color entry. A late worker result
    // must not allocate the same entry again or displace the light variant.
    const dark = (try atlas.brandImage("antigravity", 29, true)).?;
    try t.expect(!std.meta.eql(icon.uv, dark.uv));
    const after_click = engine.version;
    const late = try BrandBitmap.prepare(t.allocator, "antigravity", 26 * 0.56, 2, true);
    defer late.deinit(t.allocator);
    try atlas.cacheBrand(late);
    try t.expectEqual(after_click, engine.version);
    try t.expectEqual(icon.uv, (try atlas.brandImage("antigravity", 29, false)).?.uv);
}
