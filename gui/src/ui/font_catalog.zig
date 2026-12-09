//! FreeType and HarfBuzz share the same mapped bytes, collection index and axes.
const std = @import("std");
const builtin = @import("builtin");
const ft = @import("freetype");
const hb = @import("harfbuzz");
const windows = builtin.os.tag == .windows;
const macos = builtin.os.tag == .macos;
const linux = builtin.os.tag == .linux;
const dw = @import("directwrite.zig");
const platform = @import("platform");
const System = if (windows) dw.System else void;
const A = std.mem.Allocator;

pub const Weight = enum { regular, medium, semibold, bold };
pub fn numeric(w: Weight) u16 {
    return switch (w) {
        .regular => 400,
        .medium => 500,
        .semibold => 600,
        .bold => 700,
    };
}
pub const Family = enum { sans, medium, semibold, bold, mono, mono_bold, cjk, cjk_bold, emoji, symbol };
pub const Face = struct {
    ptr: ft.FT_Face,
    hb_font: *hb.hb_font_t,
    path: [:0]u8,
    index: c_long,
    weight: Weight,
    actual_weight: f32,
    requested_italic: bool,
    slanted: bool,
    family: Family,
    variants: std.enums.EnumArray(Weight, ?u16) = .initFill(null),
    italics: std.enums.EnumArray(Weight, ?u16) = .initFill(null),

    pub fn italic(f: Face) bool {
        return f.slanted;
    }
    pub fn name(f: Face) []const u8 {
        return if (f.ptr.*.family_name != null) std.mem.span(f.ptr.*.family_name) else "";
    }
};

const embedded_opensi_regular = @embedFile("fonts/OpenSI Mono - Regular.ttf");
const embedded_opensi_bold = @embedFile("fonts/OpenSI Mono - Bold.ttf");

pub const Catalog = struct {
    a: A,
    lib: ft.FT_Library = null,
    system: ?System = null,
    faces: std.ArrayList(Face) = .empty,
    font_dir: []const u8 = "",
    sans: u16 = 0,
    mono: u16 = 0,

    pub fn init(a: A) !*Catalog {
        const c = try a.create(Catalog);
        c.* = .{ .a = a };
        if (ft.FT_Init_FreeType(&c.lib) != 0) {
            a.destroy(c);
            return error.FreeTypeInit;
        }
        errdefer c.deinit();
        if (windows) {
            c.system = dw.System.init() catch null;
            if (platform.windowsDirectory(a)) |dir| c.font_dir = dir;
        }
        c.sans = if (macos)
            c.stock(.sans, false) orelse c.byName("Helvetica Neue", .regular, false, .sans) orelse c.stock(.cjk, false) orelse return error.NoSystemFonts
        else if (linux)
            c.byName("Inter", .regular, false, .sans) orelse c.byName("Noto Sans", .regular, false, .sans) orelse c.byName("DejaVu Sans", .regular, false, .sans) orelse c.stock(.sans, false) orelse c.stock(.cjk, false) orelse return error.NoSystemFonts
        else
            c.byName("Segoe UI", .regular, false, .sans) orelse c.stock(.sans, false) orelse c.stock(.cjk, false) orelse return error.NoSystemFonts;
        c.mono = if (macos)
            c.byName("SF Mono", .regular, false, .mono) orelse c.byName("Menlo", .regular, false, .mono) orelse c.stock(.mono, false) orelse c.sans
        else if (linux)
            c.byName("JetBrains Mono", .regular, false, .mono) orelse c.byName("Noto Sans Mono", .regular, false, .mono) orelse c.byName("DejaVu Sans Mono", .regular, false, .mono) orelse c.stock(.mono, false) orelse c.sans
        else
            c.byName("Cascadia Mono", .regular, false, .mono) orelse c.byName("Consolas", .regular, false, .mono) orelse c.stock(.mono, false) orelse c.sans;
        return c;
    }
    pub fn deinit(c: *Catalog) void {
        for (c.faces.items) |f| {
            _ = ft.FT_Done_Face(f.ptr);
            hb.hb_font_destroy(f.hb_font);
            c.a.free(f.path);
        }
        c.faces.deinit(c.a);
        _ = ft.FT_Done_FreeType(c.lib);
        if (windows) if (c.system) |*s| s.deinit();
        c.a.free(c.font_dir);
        c.a.destroy(c);
    }
    fn openMemory(c: *Catalog, key: [:0]const u8, bytes: []const u8, weight: Weight, italic: bool, family: Family) ?u16 {
        for (c.faces.items, 0..) |f, i| {
            if (std.ascii.eqlIgnoreCase(f.path, key) and f.weight == weight and f.requested_italic == italic) return @intCast(i);
        }
        if (c.faces.items.len >= std.math.maxInt(u16)) return null;
        if (bytes.len > std.math.maxInt(c_long)) return null;
        const blob = hb.hb_blob_create(bytes.ptr, @intCast(bytes.len), hb.HB_MEMORY_MODE_READONLY, null, null) orelse return null;
        defer hb.hb_blob_destroy(blob);
        var face: ft.FT_Face = null;
        if (ft.FT_New_Memory_Face(c.lib, @ptrCast(bytes.ptr), @intCast(bytes.len), 0, &face) != 0) return null;
        var owned = false;
        defer if (!owned) {
            _ = ft.FT_Done_Face(face);
        };
        const hface = hb.hb_face_create(blob, 0) orelse return null;
        defer hb.hb_face_destroy(hface);
        const font = hb.hb_font_create(hface) orelse return null;
        defer if (!owned) hb.hb_font_destroy(font);
        hb.hb_ot_font_set_funcs(font);
        const saved = c.a.dupeSentinel(u8, key, 0) catch return null;
        c.faces.append(c.a, .{
            .ptr = face,
            .hb_font = font,
            .index = 0,
            .weight = weight,
            .actual_weight = @floatFromInt(numeric(weight)),
            .requested_italic = italic,
            .slanted = face.*.style_flags & ft.FT_STYLE_FLAG_ITALIC != 0,
            .family = family,
            .path = saved,
        }) catch {
            c.a.free(saved);
            return null;
        };
        owned = true;
        return @intCast(c.faces.items.len - 1);
    }
    fn open(c: *Catalog, path: [:0]const u8, index: c_long, weight: Weight, italic: bool, family: Family) ?u16 {
        var shared: ?*hb.hb_face_t = null;
        for (c.faces.items, 0..) |f, i| {
            if (!std.ascii.eqlIgnoreCase(f.path, path)) continue;
            if (f.index == index and f.weight == weight and f.requested_italic == italic) return @intCast(i);
            shared = hb.hb_font_get_face(f.hb_font);
        }
        if (c.faces.items.len >= std.math.maxInt(u16)) return null;
        const blob = (if (shared) |existing| hb.hb_face_reference_blob(existing) else hb.hb_blob_create_from_file_or_fail(path.ptr)) orelse return null;
        defer hb.hb_blob_destroy(blob);
        var size: c_uint = 0;
        const data = hb.hb_blob_get_data(blob, &size);
        var face: ft.FT_Face = null;
        if (data == null or size > std.math.maxInt(c_long) or ft.FT_New_Memory_Face(c.lib, @ptrCast(data), @intCast(size), index, &face) != 0) return null;
        var owned = false;
        defer if (!owned) {
            _ = ft.FT_Done_Face(face);
        };
        const hface = hb.hb_face_create(blob, @intCast(index)) orelse return null;
        defer hb.hb_face_destroy(hface);
        const font = hb.hb_font_create(hface) orelse return null;
        defer if (!owned) hb.hb_font_destroy(font);
        hb.hb_ot_font_set_funcs(font);
        var axes: [*c]ft.FT_MM_Var = null;
        if (ft.FT_Get_MM_Var(face, &axes) == 0) {
            defer _ = ft.FT_Done_MM_Var(c.lib, axes);
            const values = c.a.alloc(ft.FT_Fixed, axes.*.num_axis) catch return null;
            defer c.a.free(values);
            const design = c.a.alloc(f32, values.len) catch return null;
            defer c.a.free(design);
            for (values, design, axes.*.axis[0..values.len]) |*v, *coord, axis| {
                const target: ft.FT_Fixed = switch (axis.tag) {
                    hb.HB_STYLE_TAG_WEIGHT => @as(ft.FT_Fixed, numeric(weight)) << 16,
                    hb.HB_STYLE_TAG_ITALIC => if (italic) 1 << 16 else axis.def,
                    hb.HB_STYLE_TAG_SLANT_ANGLE => if (italic and axis.def == 0) (if (axis.minimum < 0) -12 << 16 else 12 << 16) else axis.def,
                    else => axis.def,
                };
                v.* = std.math.clamp(target, axis.minimum, axis.maximum);
                coord.* = @as(f32, @floatFromInt(v.*)) / 65536;
            }
            if (ft.FT_Set_Var_Design_Coordinates(face, @intCast(values.len), values.ptr) == 0)
                hb.hb_font_set_var_coords_design(font, design.ptr, @intCast(design.len));
        }
        const saved = c.a.dupeSentinel(u8, path, 0) catch return null;
        c.faces.append(c.a, .{ .ptr = face, .hb_font = font, .index = index, .weight = weight, .actual_weight = hb.hb_style_get_value(font, hb.HB_STYLE_TAG_WEIGHT), .requested_italic = italic, .slanted = face.*.style_flags & ft.FT_STYLE_FLAG_ITALIC != 0 or hb.hb_style_get_value(font, hb.HB_STYLE_TAG_ITALIC) > 0 or hb.hb_style_get_value(font, hb.HB_STYLE_TAG_SLANT_ANGLE) != 0, .family = family, .path = saved }) catch {
            c.a.free(saved);
            return null;
        };
        owned = true;
        return @intCast(c.faces.items.len - 1);
    }
    fn findFaceIndex(c: *Catalog, path: [:0]const u8, ps_name: []const u8) c_long {
        if (ps_name.len == 0) return 0;
        const blob = hb.hb_blob_create_from_file_or_fail(path.ptr) orelse return 0;
        defer hb.hb_blob_destroy(blob);
        const count = hb.hb_face_count(blob);
        if (count <= 1) return 0;
        var size: c_uint = 0;
        const data = hb.hb_blob_get_data(blob, &size);
        if (data == null or size > std.math.maxInt(c_long)) return 0;
        var idx: c_uint = 0;
        while (idx < count) : (idx += 1) {
            var face: ft.FT_Face = null;
            if (ft.FT_New_Memory_Face(c.lib, @ptrCast(data), @intCast(size), @intCast(idx), &face) != 0) continue;
            defer _ = ft.FT_Done_Face(face);
            if (ft.FT_Get_Postscript_Name(face)) |raw| {
                if (std.ascii.eqlIgnoreCase(std.mem.span(raw), ps_name)) return @intCast(idx);
            }
        }
        return 0;
    }
    fn byName(c: *Catalog, name: []const u8, weight: Weight, italic: bool, family: Family) ?u16 {
        if (std.ascii.eqlIgnoreCase(name, "OpenSI Mono") or std.ascii.eqlIgnoreCase(name, "OpenSI")) {
            if (numeric(weight) >= 600) {
                if (c.openMemory("embedded:OpenSI Mono Bold", embedded_opensi_bold, weight, italic, .mono_bold)) |idx| return idx;
            }
            if (c.openMemory("embedded:OpenSI Mono Regular", embedded_opensi_regular, weight, italic, .mono)) |idx| return idx;
        }
        if (windows) if (c.system) |*s| {
            const result = s.match(c.a, name, numeric(weight), italic) orelse return null;
            defer c.a.free(result.path);
            return c.open(result.path, result.index, weight, italic, family);
        };
        if (macos or linux) if (platform.matchFont(c.a, name, numeric(weight), italic)) |result| {
            defer result.deinit(c.a);
            const idx = if (result.ps_name.len > 0) c.findFaceIndex(result.path, result.ps_name) else result.index;
            return c.open(result.path, idx, weight, italic, family);
        };
        return null;
    }
    pub fn familyIndex(c: *Catalog, name: []const u8) ?u16 {
        if (name.len == 0) return null;
        for (c.faces.items, 0..) |f, i| {
            if (f.weight == .regular and !f.italic() and std.ascii.eqlIgnoreCase(name, f.name())) return @intCast(i);
        }
        if (c.byName(name, .regular, false, .sans)) |idx| return idx;
        for (stock_fonts) |p| {
            if (p.weight == .regular and !p.italic and std.ascii.eqlIgnoreCase(name, p.name))
                if (c.openStock(p)) |idx| return idx;
        }
        return null;
    }
    pub fn variant(c: *Catalog, base: u16, w: Weight, italic: bool, mono: bool) u16 {
        if (w == .regular and !italic) return base;
        const f = c.faces.items[base];
        if ((if (italic) f.italics else f.variants).get(w)) |idx| return idx;
        const role: Family = if (mono) (if (w == .bold or w == .semibold) .mono_bold else .mono) else if (f.family == .cjk or std.ascii.eqlIgnoreCase(f.name(), "Microsoft YaHei")) (if (numeric(w) >= 600) .cjk_bold else .cjk) else switch (w) {
            .regular => .sans,
            .medium => .medium,
            .semibold => .semibold,
            .bold => .bold,
        };
        const matched = c.byName(f.name(), w, italic, role);
        const idx = blk: {
            if (matched) |i| {
                const resolved = c.faces.items[i];
                if (resolved.actual_weight == @as(f32, @floatFromInt(numeric(w))) and (!italic or resolved.italic())) break :blk i;
            }
            for (stock_fonts) |p| if (p.italic == italic and p.weight == w and std.ascii.eqlIgnoreCase(f.name(), p.name)) {
                if (c.openStock(p)) |i| break :blk i;
            };
            if (matched) |i| break :blk i;
            break :blk if (italic) c.variant(base, w, false, mono) else base;
        };
        if (italic) c.faces.items[base].italics.set(w, idx) else c.faces.items[base].variants.set(w, idx);
        return idx;
    }
    pub fn fallback(c: *Catalog, cp: u21, w: Weight, italic: bool, family_name: []const u8) ?u16 {
        const role: Family = if (cp >= 0x1f000 and cp <= 0x1faff) .emoji else if (cp >= 0x2e80 and cp <= 0x3134f) (if (numeric(w) >= 600) .cjk_bold else .cjk) else .symbol;
        if (windows) if (c.system) |*s| {
            if (s.map(c.a, cp, numeric(w), italic, family_name)) |result| {
                defer c.a.free(result.path);
                if (c.open(result.path, result.index, w, italic, role)) |idx|
                    if (ft.FT_Get_Char_Index(c.faces.items[idx].ptr, cp) != 0) return idx;
            }
        };
        if (macos or linux) if (platform.fallbackFont(c.a, cp, numeric(w), italic, family_name)) |result| {
            defer result.deinit(c.a);
            const face_idx = if (result.ps_name.len > 0) c.findFaceIndex(result.path, result.ps_name) else result.index;
            if (c.open(result.path, face_idx, w, italic, role)) |idx|
                if (ft.FT_Get_Char_Index(c.faces.items[idx].ptr, cp) != 0) return idx;
        };
        for ([_]Family{ role, .cjk, .emoji, .symbol, .sans }) |group| {
            const idx = c.stock(group, italic) orelse c.stock(group, false) orelse continue;
            if (ft.FT_Get_Char_Index(c.faces.items[idx].ptr, cp) != 0) return idx;
        }
        return null;
    }
    fn openStock(c: *Catalog, p: Stock) ?u16 {
        if (windows != p.windows) return null;
        if (!windows) return c.open(p.file, 0, p.weight, p.italic, p.family);
        const path = std.fmt.allocPrintSentinel(c.a, "{s}\\Fonts\\{s}", .{ c.font_dir, p.file }, 0) catch return null;
        defer c.a.free(path);
        return c.open(path, 0, p.weight, p.italic, p.family);
    }
    fn stock(c: *Catalog, family: Family, italic: bool) ?u16 {
        for (stock_fonts) |p| if (p.family == family and p.italic == italic) {
            if (c.openStock(p)) |idx| return idx;
        };
        return null;
    }
};
const Stock = struct { name: []const u8, file: [:0]const u8, family: Family, windows: bool = true, italic: bool = false, weight: Weight = .regular };
const stock_fonts = [_]Stock{
    .{ .name = "Segoe UI", .file = "segoeui.ttf", .family = .sans },
    .{ .name = "Segoe UI", .file = "segoeuii.ttf", .family = .sans, .weight = .regular, .italic = true },
    .{ .name = "Segoe UI", .file = "seguisb.ttf", .family = .semibold, .weight = .semibold },
    .{ .name = "Segoe UI", .file = "seguisbi.ttf", .family = .semibold, .weight = .semibold, .italic = true },
    .{ .name = "Segoe UI", .file = "segoeuib.ttf", .family = .bold, .weight = .bold },
    .{ .name = "Segoe UI", .file = "segoeuiz.ttf", .family = .bold, .weight = .bold, .italic = true },
    .{ .name = "Segoe UI", .file = "SegUIVar.ttf", .family = .medium, .weight = .medium },
    .{ .name = "Microsoft YaHei", .file = "msyh.ttc", .family = .cjk },
    .{ .name = "Microsoft YaHei", .file = "msyhbd.ttc", .family = .cjk_bold, .weight = .bold },
    .{ .name = "Segoe UI Emoji", .file = "seguiemj.ttf", .family = .emoji },
    .{ .name = "Segoe UI Symbol", .file = "seguisym.ttf", .family = .symbol },
    .{ .name = "Inter", .file = "Inter.ttf", .family = .sans },
    .{ .name = "Inter", .file = "Inter-Regular.ttf", .family = .sans },
    .{ .name = "Inter", .file = "Inter-Medium.ttf", .family = .medium, .weight = .medium },
    .{ .name = "Inter", .file = "Inter-SemiBold.ttf", .family = .semibold, .weight = .semibold },
    .{ .name = "Inter", .file = "Inter-Bold.ttf", .family = .bold, .weight = .bold },
    .{ .name = "Inter", .file = "Inter-Italic.ttf", .family = .sans, .weight = .regular, .italic = true },
    .{ .name = "Cascadia Mono", .file = "CascadiaMono.ttf", .family = .mono },
    .{ .name = "Cascadia Code", .file = "CascadiaCode.ttf", .family = .mono },
    .{ .name = "Consolas", .file = "consola.ttf", .family = .mono },
    .{ .name = "Consolas", .file = "consolai.ttf", .family = .mono, .weight = .regular, .italic = true },
    .{ .name = "Consolas", .file = "consolab.ttf", .family = .mono_bold, .weight = .bold },
    .{ .name = "Consolas", .file = "consolaz.ttf", .family = .mono_bold, .weight = .bold, .italic = true },
    .{ .name = "SF", .file = "/System/Library/Fonts/SFNS.ttf", .family = .sans, .windows = false },
    .{ .name = "SF", .file = "/System/Library/Fonts/SFNSItalic.ttf", .family = .sans, .windows = false, .italic = true },
    .{ .name = "SF", .file = "/System/Library/Fonts/SFNS.ttf", .family = .medium, .windows = false, .weight = .medium },
    .{ .name = "SF", .file = "/System/Library/Fonts/SFNS.ttf", .family = .semibold, .windows = false, .weight = .semibold },
    .{ .name = "SF", .file = "/System/Library/Fonts/SFNS.ttf", .family = .bold, .windows = false, .weight = .bold },
    .{ .name = "Helvetica", .file = "/System/Library/Fonts/Helvetica.ttc", .family = .sans, .windows = false },
    .{ .name = "Menlo", .file = "/System/Library/Fonts/Menlo.ttc", .family = .mono, .windows = false },
    .{ .name = "Menlo", .file = "/System/Library/Fonts/Menlo.ttc", .family = .mono_bold, .windows = false, .weight = .bold },
    .{ .name = "PingFang", .file = "/System/Library/Fonts/PingFang.ttc", .family = .cjk, .windows = false },
    .{ .name = "Hiragino Sans GB", .file = "/System/Library/Fonts/Hiragino Sans GB.ttc", .family = .cjk, .windows = false },
    .{ .name = "Hiragino Sans GB", .file = "/System/Library/Fonts/Hiragino Sans GB.ttc", .family = .cjk_bold, .windows = false, .weight = .bold },
    .{ .name = "Songti", .file = "/System/Library/Fonts/Supplemental/Songti.ttc", .family = .cjk, .windows = false },
    .{ .name = "Apple Symbols", .file = "/System/Library/Fonts/Apple Symbols.ttf", .family = .symbol, .windows = false },
    .{ .name = "Apple Color Emoji", .file = "/System/Library/Fonts/Apple Color Emoji.ttc", .family = .emoji, .windows = false },
    .{ .name = "DejaVu Sans", .file = "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf", .family = .sans, .windows = false },
    .{ .name = "DejaVu Sans", .file = "/usr/share/fonts/TTF/DejaVuSans.ttf", .family = .sans, .windows = false },
    .{ .name = "DejaVu Sans", .file = "/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf", .family = .bold, .windows = false, .weight = .bold },
    .{ .name = "DejaVu Sans Mono", .file = "/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf", .family = .mono, .windows = false },
    .{ .name = "DejaVu Sans Mono", .file = "/usr/share/fonts/TTF/DejaVuSansMono.ttf", .family = .mono, .windows = false },
    .{ .name = "Noto Sans CJK", .file = "/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc", .family = .cjk, .windows = false },
    .{ .name = "Noto Sans CJK", .file = "/usr/share/fonts/noto-cjk/NotoSansCJK-Regular.ttc", .family = .cjk, .windows = false },
    .{ .name = "Noto Color Emoji", .file = "/usr/share/fonts/truetype/noto/NotoColorEmoji.ttf", .family = .emoji, .windows = false },
    .{ .name = "Noto Color Emoji", .file = "/usr/share/fonts/noto/NotoColorEmoji.ttf", .family = .emoji, .windows = false },
};
