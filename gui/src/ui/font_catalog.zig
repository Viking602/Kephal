//! FreeType and HarfBuzz share the same mapped bytes, collection index and axes.
const std = @import("std");
const builtin = @import("builtin");
const ft = @import("freetype");
const hb = @import("harfbuzz");
const windows = builtin.os.tag == .windows;
const macos = builtin.os.tag == .macos;
const linux = builtin.os.tag == .linux;
const dw = platform.directwrite;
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
    native: ?(if (windows) dw.Face else void) = null,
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
const embedded_jetbrains_regular = @embedFile("fonts/JetBrainsMono-Regular.ttf");
const embedded_jetbrains_bold = @embedFile("fonts/JetBrainsMono-Bold.ttf");
const embedded_jetbrains_italic = @embedFile("fonts/JetBrainsMono-Italic.ttf");
const embedded_jetbrains_bold_italic = @embedFile("fonts/JetBrainsMono-BoldItalic.ttf");

pub const CachedFallback = struct {
    role: Family,
    weight: Weight,
    italic: bool,
    index: c_long,
    path: [:0]u8,
};

pub const Catalog = struct {
    a: A,
    lib: ft.FT_Library = null,
    system: ?System = null,
    faces: std.ArrayList(Face) = .empty,
    ps_indices: std.StringHashMapUnmanaged(c_long) = .empty,
    name_cache: std.StringHashMapUnmanaged(?u16) = .empty,
    cached_fallbacks: std.ArrayList(CachedFallback) = .empty,
    fallback_cache_dirty: bool = false,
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
            c.byName("sans-serif", .regular, false, .sans) orelse c.byName("Noto Sans", .regular, false, .sans) orelse c.byName("DejaVu Sans", .regular, false, .sans) orelse c.stock(.sans, false) orelse c.stock(.cjk, false) orelse return error.NoSystemFonts
        else
            c.byName("Segoe UI", .regular, false, .sans) orelse c.byName("Tahoma", .regular, false, .sans) orelse c.byName("Arial", .regular, false, .sans) orelse c.stock(.sans, false) orelse c.stock(.cjk, false) orelse return error.NoSystemFonts;
        c.mono = if (macos)
            c.stock(.mono, false) orelse c.byName("Menlo", .regular, false, .mono) orelse c.sans
        else if (linux)
            c.byName("monospace", .regular, false, .mono) orelse c.byName("DejaVu Sans Mono", .regular, false, .mono) orelse c.stock(.mono, false) orelse c.sans
        else
            c.byName("Cascadia Mono", .regular, false, .mono) orelse c.byName("Consolas", .regular, false, .mono) orelse c.byName("Courier New", .regular, false, .mono) orelse c.stock(.mono, false) orelse c.sans;
        return c;
    }
    pub fn deinit(c: *Catalog) void {
        for (c.faces.items) |f| {
            if (windows) if (f.native) |native| native.deinit();
            _ = ft.FT_Done_Face(f.ptr);
            hb.hb_font_destroy(f.hb_font);
            c.a.free(f.path);
        }
        c.faces.deinit(c.a);
        var ps_it = c.ps_indices.keyIterator();
        while (ps_it.next()) |k| c.a.free(k.*);
        c.ps_indices.deinit(c.a);
        var nc_it = c.name_cache.keyIterator();
        while (nc_it.next()) |k| c.a.free(k.*);
        c.name_cache.deinit(c.a);
        for (c.cached_fallbacks.items) |entry| c.a.free(entry.path);
        c.cached_fallbacks.deinit(c.a);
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
        var default_axes = true;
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
                if (v.* != axis.def) default_axes = false;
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
        const last = c.faces.items.len - 1;
        // Factory2 opens the default variable instance. Keep explicitly set
        // axes, bitmap strikes and color layers on the FreeType path.
        if (windows and default_axes and index >= 0 and face.*.face_flags & (ft.FT_FACE_FLAG_COLOR | ft.FT_FACE_FLAG_SCALABLE) == ft.FT_FACE_FLAG_SCALABLE) {
            if (c.system) |*system| c.faces.items[last].native = dw.Face.open(system, c.a, path, @intCast(index));
        }
        return @intCast(last);
    }
    fn findFaceIndex(c: *Catalog, path: [:0]const u8, ps_name: []const u8) c_long {
        if (ps_name.len == 0) return 0;
        if (c.ps_indices.get(ps_name)) |cached| return cached;
        var shared: ?*hb.hb_face_t = null;
        for (c.faces.items) |f| {
            if (std.ascii.eqlIgnoreCase(f.path, path)) {
                shared = hb.hb_font_get_face(f.hb_font);
                break;
            }
        }
        const blob = (if (shared) |existing| hb.hb_face_reference_blob(existing) else hb.hb_blob_create_from_file_or_fail(path.ptr)) orelse return 0;
        defer hb.hb_blob_destroy(blob);
        const count = hb.hb_face_count(blob);
        if (count <= 1) return 0;
        var size: c_uint = 0;
        const data = hb.hb_blob_get_data(blob, &size);
        if (data == null or size > std.math.maxInt(c_long)) return 0;
        var found: c_long = 0;
        var idx: c_uint = 0;
        while (idx < count) : (idx += 1) {
            var face: ft.FT_Face = null;
            if (ft.FT_New_Memory_Face(c.lib, @ptrCast(data), @intCast(size), @intCast(idx), &face) != 0) continue;
            defer _ = ft.FT_Done_Face(face);
            if (ft.FT_Get_Postscript_Name(face)) |raw| {
                const name = std.mem.span(raw);
                if (!c.ps_indices.contains(name)) {
                    if (c.a.dupe(u8, name)) |owned| {
                        c.ps_indices.put(c.a, owned, @intCast(idx)) catch c.a.free(owned);
                    } else |_| {}
                }
                if (std.ascii.eqlIgnoreCase(name, ps_name)) found = @intCast(idx);
            }
        }
        return found;
    }
    fn byName(c: *Catalog, name: []const u8, weight: Weight, italic: bool, family: Family) ?u16 {
        if (std.ascii.eqlIgnoreCase(name, "JetBrains Mono") or std.ascii.eqlIgnoreCase(name, "JetBrainsMono")) {
            if (italic) {
                if (numeric(weight) >= 600) {
                    if (c.openMemory("embedded:JetBrains Mono Bold Italic", embedded_jetbrains_bold_italic, weight, true, .mono_bold)) |idx| return idx;
                }
                if (c.openMemory("embedded:JetBrains Mono Italic", embedded_jetbrains_italic, weight, true, .mono)) |idx| return idx;
            }
            if (numeric(weight) >= 600) {
                if (c.openMemory("embedded:JetBrains Mono Bold", embedded_jetbrains_bold, weight, false, .mono_bold)) |idx| return idx;
            }
            if (c.openMemory("embedded:JetBrains Mono Regular", embedded_jetbrains_regular, weight, false, .mono)) |idx| return idx;
        }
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
        if (c.name_cache.get(name)) |cached| return cached;
        const resolved: ?u16 = blk: {
            for (c.faces.items, 0..) |f, i| {
                if (f.weight == .regular and !f.italic() and std.ascii.eqlIgnoreCase(name, f.name())) break :blk @intCast(i);
            }
            for (stock_fonts) |p| {
                if (p.weight == .regular and !p.italic and std.ascii.eqlIgnoreCase(name, p.name))
                    if (c.openStock(p)) |idx| break :blk idx;
            }
            if (c.byName(name, .regular, false, .sans)) |idx| break :blk idx;
            break :blk null;
        };
        if (c.a.dupe(u8, name)) |owned| {
            c.name_cache.put(c.a, owned, resolved) catch c.a.free(owned);
        } else |_| {}
        return resolved;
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
        const idx = blk: {
            // Fast-path 1: variable fonts (e.g. macOS SFNS.ttf / Windows SegUIVar.ttf) can
            // instantiate weight variants directly from the already-mapped blob with zero
            // CoreText / DirectWrite / Fontconfig IPC.
            if (!italic and (f.ptr.*.face_flags & ft.FT_FACE_FLAG_MULTIPLE_MASTERS) != 0) {
                if (c.open(f.path, f.index, w, false, role)) |i| {
                    if (c.faces.items[i].actual_weight == @as(f32, @floatFromInt(numeric(w)))) break :blk i;
                }
            }
            // Fast-path 2: known stock OS font files matching this family (including SFNSItalic & Menlo TTC faces).
            for (stock_fonts) |p| if (p.italic == italic and p.weight == w and (std.ascii.eqlIgnoreCase(f.name(), p.name) or (macos and std.mem.eql(u8, p.name, "SF") and std.mem.endsWith(u8, f.path, "/SFNS.ttf")))) {
                if (c.openStock(p)) |i| break :blk i;
            };
            const matched = c.byName(f.name(), w, italic, role);
            if (matched) |i| {
                const resolved = c.faces.items[i];
                if (resolved.actual_weight == @as(f32, @floatFromInt(numeric(w))) and (!italic or resolved.italic())) break :blk i;
            }
            if (matched) |i| break :blk i;
            break :blk if (italic) c.variant(base, w, false, mono) else base;
        };
        if (italic) c.faces.items[base].italics.set(w, idx) else c.faces.items[base].variants.set(w, idx);
        return idx;
    }
    fn isCjkCodepoint(cp: u21) bool {
        return (cp >= 0x2e80 and cp <= 0x3134f) or
            (cp >= 0xf900 and cp <= 0xfaff) or
            (cp >= 0xfe30 and cp <= 0xfe4f) or
            (cp >= 0xff00 and cp <= 0xffef);
    }
    // Unicode 17 Emoji_Presentation in the BMP. Only default emoji should
    // take the color-face shortcut. Text symbols such as ✓ and ♥ still
    // use the normal symbol fallback when absent from the primary face.
    fn isBmpEmoji(cp: u21) bool {
        return switch (cp) {
            0x231a...0x231b, 0x23e9...0x23ec, 0x23f0, 0x23f3, 0x25fd...0x25fe => true,
            0x2614...0x2615, 0x2648...0x2653, 0x267f, 0x2693, 0x26a1 => true,
            0x26aa...0x26ab, 0x26bd...0x26be, 0x26c4...0x26c5, 0x26ce, 0x26d4 => true,
            0x26ea, 0x26f2...0x26f3, 0x26f5, 0x26fa, 0x26fd => true,
            0x2705, 0x270a...0x270b, 0x2728, 0x274c, 0x274e => true,
            0x2753...0x2755, 0x2757, 0x2795...0x2797, 0x27b0, 0x27bf => true,
            0x2b1b...0x2b1c, 0x2b50, 0x2b55 => true,
            else => false,
        };
    }
    fn pingFangSibling(c: *Catalog, cp: u21, w: Weight, italic: bool, role: Family) ?u16 {
        if (!macos or italic) return null;
        // Once any face from PingFang.ttc has been opened, c.ps_indices already knows
        // every TTC face index in that file. Instantiate sibling weights directly from
        // the shared mapped blob without another CoreText XPC roundtrip.
        const pf_path: ?[:0]const u8 = for (c.faces.items) |f| {
            if (std.mem.endsWith(u8, f.path, "PingFang.ttc")) break f.path;
        } else null;
        const path = pf_path orelse return null;
        const ps_candidates: []const []const u8 = switch (w) {
            .regular => &.{ "PingFangSC-Regular", "PingFangTC-Regular" },
            .medium => &.{ "PingFangSC-Medium", "PingFangTC-Medium" },
            .semibold, .bold => &.{ "PingFangSC-Semibold", "PingFangTC-Semibold" },
        };
        for (ps_candidates) |ps| {
            if (c.ps_indices.get(ps)) |face_idx| {
                if (c.open(path, face_idx, w, italic, role)) |idx| {
                    if (ft.FT_Get_Char_Index(c.faces.items[idx].ptr, cp) != 0) return idx;
                }
            }
        }
        return null;
    }
    fn recordFallbackCache(c: *Catalog, role: Family, w: Weight, italic: bool, index: c_long, path: [:0]const u8) void {
        for (c.cached_fallbacks.items) |entry| {
            if (entry.role == role and entry.weight == w and entry.italic == italic and entry.index == index and std.mem.eql(u8, entry.path, path)) return;
        }
        const copy = c.a.dupeSentinel(u8, path, 0) catch return;
        c.cached_fallbacks.append(c.a, .{
            .role = role,
            .weight = w,
            .italic = italic,
            .index = index,
            .path = copy,
        }) catch {
            c.a.free(copy);
            return;
        };
        c.fallback_cache_dirty = true;
    }

    pub fn loadFallbackCache(c: *Catalog, io: std.Io, dir: []const u8) void {
        if (dir.len == 0) return;
        const path = std.fs.path.join(c.a, &.{ dir, "font-fallback-cache.tsv" }) catch return;
        defer c.a.free(path);
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, c.a, .limited(64 << 10)) catch return;
        defer c.a.free(bytes);
        var lines = std.mem.splitScalar(u8, bytes, '\n');
        while (lines.next()) |raw_line| {
            const line = std.mem.trim(u8, raw_line, " \t\r");
            if (line.len == 0) continue;
            var cols = std.mem.splitScalar(u8, line, '\t');
            const kind = cols.next() orelse continue;
            if (std.mem.eql(u8, kind, "F")) {
                const role_n = std.fmt.parseInt(u8, cols.next() orelse continue, 10) catch continue;
                const weight_n = std.fmt.parseInt(u8, cols.next() orelse continue, 10) catch continue;
                const italic_n = std.fmt.parseInt(u8, cols.next() orelse continue, 10) catch continue;
                const idx = std.fmt.parseInt(c_long, cols.next() orelse continue, 10) catch continue;
                const font_path = cols.next() orelse continue;
                if (font_path.len == 0) continue;
                const role = std.enums.fromInt(Family, role_n) orelse continue;
                const weight = std.enums.fromInt(Weight, weight_n) orelse continue;
                const copy = c.a.dupeSentinel(u8, font_path, 0) catch continue;
                c.cached_fallbacks.append(c.a, .{
                    .role = role,
                    .weight = weight,
                    .italic = italic_n != 0,
                    .index = idx,
                    .path = copy,
                }) catch c.a.free(copy);
            } else if (std.mem.eql(u8, kind, "P")) {
                const idx = std.fmt.parseInt(c_long, cols.next() orelse continue, 10) catch continue;
                const ps_name = cols.next() orelse continue;
                if (ps_name.len == 0 or c.ps_indices.contains(ps_name)) continue;
                const owned = c.a.dupe(u8, ps_name) catch continue;
                c.ps_indices.put(c.a, owned, idx) catch c.a.free(owned);
            }
        }
    }

    pub fn saveFallbackCache(c: *Catalog, io: std.Io, dir: []const u8) void {
        if (!c.fallback_cache_dirty or dir.len == 0 or c.cached_fallbacks.items.len == 0) return;
        var out: std.Io.Writer.Allocating = .init(c.a);
        defer out.deinit();
        for (c.cached_fallbacks.items) |entry| {
            out.writer.print("F\t{d}\t{d}\t{d}\t{d}\t{s}\n", .{
                @backingInt(entry.role),
                @backingInt(entry.weight),
                @intFromBool(entry.italic),
                entry.index,
                entry.path,
            }) catch return;
        }
        var ps_it = c.ps_indices.iterator();
        while (ps_it.next()) |kv| {
            out.writer.print("P\t{d}\t{s}\n", .{ kv.value_ptr.*, kv.key_ptr.* }) catch return;
        }
        const tmp_path = std.fs.path.join(c.a, &.{ dir, "font-fallback-cache.tsv.tmp" }) catch return;
        defer c.a.free(tmp_path);
        const dst_path = std.fs.path.join(c.a, &.{ dir, "font-fallback-cache.tsv" }) catch return;
        defer c.a.free(dst_path);
        std.Io.Dir.cwd().createDirPath(io, dir) catch return;
        std.Io.Dir.cwd().writeFile(io, .{ .sub_path = tmp_path, .data = out.written() }) catch return;
        std.Io.Dir.cwd().rename(tmp_path, std.Io.Dir.cwd(), dst_path, io) catch {
            std.Io.Dir.cwd().deleteFile(io, tmp_path) catch {};
            return;
        };
        c.fallback_cache_dirty = false;
    }

    pub fn fallback(c: *Catalog, cp: u21, w: Weight, italic: bool, family_name: []const u8) ?u16 {
        const role: Family = if ((cp >= 0x1f000 and cp <= 0x1faff) or (macos and isBmpEmoji(cp)))
            .emoji
        else if (isCjkCodepoint(cp))
            (if (numeric(w) >= 600) .cjk_bold else .cjk)
        else
            .symbol;
        // Fast-path 1: check already-opened faces in memory (~15ns via FT_Get_Char_Index)
        // before incurring OS font-fallback IPC (CoreText XPC / Fontconfig / DirectWrite).
        for (c.faces.items, 0..) |f, i| {
            if (f.family != role) continue;
            const weight_ok = role == .emoji or role == .symbol or (f.weight == w and f.requested_italic == italic);
            if (weight_ok and ft.FT_Get_Char_Index(f.ptr, cp) != 0) return @intCast(i);
        }
        // Fast-path 2: check persisted OS fallback font paths/indices from prior launch
        // so cold starts open PingFang / CJK / Emoji directly without CoreText/Fontconfig IPC.
        for (c.cached_fallbacks.items) |entry| {
            if (entry.role != role) continue;
            const weight_ok = role == .emoji or role == .symbol or (entry.weight == w and entry.italic == italic);
            if (!weight_ok) continue;
            if (c.open(entry.path, entry.index, w, italic, role)) |idx| {
                if (ft.FT_Get_Char_Index(c.faces.items[idx].ptr, cp) != 0) return idx;
            }
        }
        // The first CoreText fallback for a pictograph can stall a scroll
        // frame. Open the system color face on demand, and leave unsupported
        // code points to the normal fallback chain.
        if (macos and role == .emoji) {
            if (c.stock(.emoji, false)) |idx| {
                if (ft.FT_Get_Char_Index(c.faces.items[idx].ptr, cp) != 0) return idx;
            }
        }
        // For CJK weight siblings in an already-mapped PingFang.ttc collection,
        // open the matching weight directly from ps_indices without another CoreText XPC call.
        if (role == .cjk or role == .cjk_bold) {
            if (c.pingFangSibling(cp, w, italic, role)) |idx| {
                const opened = c.faces.items[idx];
                c.recordFallbackCache(role, w, italic, opened.index, opened.path);
                return idx;
            }
        }
        // For punctuation/symbols, check any already-opened non-emoji face at
        // matching weight (e.g. CJK punctuation or box/arrow symbols covered by PingFang/SFNS).
        if (role == .symbol) {
            for (c.faces.items, 0..) |f, i| {
                if (f.family == .emoji) continue;
                if (f.weight == w and f.requested_italic == italic and ft.FT_Get_Char_Index(f.ptr, cp) != 0) return @intCast(i);
            }
        }
        if (windows) if (c.system) |*s| {
            if (s.map(c.a, cp, numeric(w), italic, family_name)) |result| {
                defer c.a.free(result.path);
                if (c.open(result.path, result.index, w, italic, role)) |idx|
                    if (ft.FT_Get_Char_Index(c.faces.items[idx].ptr, cp) != 0) {
                        c.recordFallbackCache(role, w, italic, result.index, result.path);
                        return idx;
                    };
            }
        };
        if (macos or linux) if (platform.fallbackFont(c.a, cp, numeric(w), italic, family_name)) |result| {
            defer result.deinit(c.a);
            const face_idx = if (result.ps_name.len > 0) c.findFaceIndex(result.path, result.ps_name) else result.index;
            if (c.open(result.path, face_idx, w, italic, role)) |idx|
                if (ft.FT_Get_Char_Index(c.faces.items[idx].ptr, cp) != 0) {
                    c.recordFallbackCache(role, w, italic, face_idx, result.path);
                    return idx;
                };
        };
        for ([_]Family{ role, .cjk, .emoji, .symbol, .sans }) |group| {
            const idx = c.stock(group, italic) orelse c.stock(group, false) orelse continue;
            if (ft.FT_Get_Char_Index(c.faces.items[idx].ptr, cp) != 0) return idx;
        }
        return null;
    }
    fn openStock(c: *Catalog, p: Stock) ?u16 {
        if (windows != p.windows) return null;
        if (!windows) return c.open(p.file, p.index, p.weight, p.italic, p.family);
        const path = std.fmt.allocPrintSentinel(c.a, "{s}\\Fonts\\{s}", .{ c.font_dir, p.file }, 0) catch return null;
        defer c.a.free(path);
        return c.open(path, p.index, p.weight, p.italic, p.family);
    }
    fn stock(c: *Catalog, family: Family, italic: bool) ?u16 {
        for (stock_fonts) |p| if (p.family == family and p.italic == italic) {
            if (c.openStock(p)) |idx| return idx;
        };
        return null;
    }
};
const Stock = struct { name: []const u8, file: [:0]const u8, family: Family, windows: bool = true, italic: bool = false, weight: Weight = .regular, index: c_long = 0 };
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
    .{ .name = "Menlo", .file = "/System/Library/Fonts/Menlo.ttc", .family = .mono, .windows = false, .index = 0 },
    .{ .name = "Menlo", .file = "/System/Library/Fonts/Menlo.ttc", .family = .mono, .windows = false, .weight = .medium, .index = 0 },
    .{ .name = "Menlo", .file = "/System/Library/Fonts/Menlo.ttc", .family = .mono_bold, .windows = false, .weight = .semibold, .index = 1 },
    .{ .name = "Menlo", .file = "/System/Library/Fonts/Menlo.ttc", .family = .mono_bold, .windows = false, .weight = .bold, .index = 1 },
    .{ .name = "Menlo", .file = "/System/Library/Fonts/Menlo.ttc", .family = .mono, .windows = false, .italic = true, .index = 2 },
    .{ .name = "Menlo", .file = "/System/Library/Fonts/Menlo.ttc", .family = .mono_bold, .windows = false, .weight = .bold, .italic = true, .index = 3 },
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
