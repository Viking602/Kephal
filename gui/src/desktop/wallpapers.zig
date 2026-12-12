//! Complete wallpaper asset pipeline:
//! - Rich procedural 1280x800 multi-layered mountain / silk-wave / nebula presets
//! - Managed `<dataDir>/wallpapers/` directory (copy import, paste PNG, list, delete)
//! - Luminance sampling for automatic foreground text contrast adaptation
const std = @import("std");

pub const PresetId = enum {
    aurora_peaks,
    silk_dusk,
    nebula_horizon,
    mist_forest,
    graphite_wave,
    solar_sand,
};

pub const PresetSpec = struct {
    id: []const u8,
    name_en: []const u8,
    name_zh: []const u8,
    preset: PresetId,
};

pub const presets = [_]PresetSpec{
    .{ .id = "preset:aurora_peaks", .name_en = "Aurora Peaks", .name_zh = "极光群峰", .preset = .aurora_peaks },
    .{ .id = "preset:silk_dusk", .name_en = "Silk Dusk", .name_zh = "暮色丝绸", .preset = .silk_dusk },
    .{ .id = "preset:nebula_horizon", .name_en = "Nebula Horizon", .name_zh = "星云视界", .preset = .nebula_horizon },
    .{ .id = "preset:mist_forest", .name_en = "Mist Forest", .name_zh = "雾林幽谷", .preset = .mist_forest },
    .{ .id = "preset:graphite_wave", .name_en = "Graphite Wave", .name_zh = "石墨流光", .preset = .graphite_wave },
    .{ .id = "preset:solar_sand", .name_en = "Solar Sand", .name_zh = "暖金沙丘", .preset = .solar_sand },
};

pub const GeneratedImage = struct {
    width: u32,
    height: u32,
    rgba: []u8,
    luminance: f32,

    pub fn deinit(self: *GeneratedImage, a: std.mem.Allocator) void {
        a.free(self.rgba);
        self.* = undefined;
    }
};

pub fn matchPreset(id: []const u8) ?PresetId {
    for (presets) |p| {
        if (std.ascii.eqlIgnoreCase(p.id, id)) return p.preset;
    }
    if (std.mem.startsWith(u8, id, "preset:")) {
        if (std.ascii.findIgnoreCase(id, "mountain") != null or std.ascii.findIgnoreCase(id, "aurora") != null) return .aurora_peaks;
        if (std.ascii.findIgnoreCase(id, "silk") != null or std.ascii.findIgnoreCase(id, "dusk") != null) return .silk_dusk;
        if (std.ascii.findIgnoreCase(id, "nebula") != null) return .nebula_horizon;
        if (std.ascii.findIgnoreCase(id, "forest") != null or std.ascii.findIgnoreCase(id, "mist") != null) return .mist_forest;
        if (std.ascii.findIgnoreCase(id, "graphite") != null or std.ascii.findIgnoreCase(id, "wave") != null) return .graphite_wave;
        return .solar_sand;
    }
    return null;
}

/// Generate a layered 1280x800 procedural RGBA wallpaper (sky gradient, volumetric glow orbs,
/// silk ribbons / layered mountain ridges) in ~12ms with zero external asset files.
pub fn generatePreset(a: std.mem.Allocator, kind: PresetId, dark: bool, width: u32, height: u32) !GeneratedImage {
    const w: usize = @max(64, width);
    const h: usize = @max(64, height);
    const rgba = try a.alloc(u8, w * h * 4);
    errdefer a.free(rgba);

    const Palette = struct {
        top: [3]f32,
        mid: [3]f32,
        bot: [3]f32,
        glow_a: [3]f32,
        glow_b: [3]f32,
        ridge_1: [3]f32,
        ridge_2: [3]f32,
        ridge_3: [3]f32,
        mountains: bool,
    };

    const pal: Palette = switch (kind) {
        .aurora_peaks => if (dark) .{
            .top = .{ 0.04, 0.07, 0.14 },
            .mid = .{ 0.07, 0.18, 0.28 },
            .bot = .{ 0.05, 0.10, 0.18 },
            .glow_a = .{ 0.16, 0.82, 0.68 },
            .glow_b = .{ 0.42, 0.34, 0.92 },
            .ridge_1 = .{ 0.08, 0.14, 0.22 },
            .ridge_2 = .{ 0.05, 0.09, 0.16 },
            .ridge_3 = .{ 0.03, 0.05, 0.10 },
            .mountains = true,
        } else .{
            .top = .{ 0.72, 0.86, 0.96 },
            .mid = .{ 0.82, 0.91, 0.96 },
            .bot = .{ 0.88, 0.92, 0.95 },
            .glow_a = .{ 0.42, 0.82, 0.76 },
            .glow_b = .{ 0.68, 0.72, 0.96 },
            .ridge_1 = .{ 0.56, 0.68, 0.80 },
            .ridge_2 = .{ 0.42, 0.54, 0.68 },
            .ridge_3 = .{ 0.28, 0.39, 0.52 },
            .mountains = true,
        },
        .silk_dusk => if (dark) .{
            .top = .{ 0.10, 0.06, 0.16 },
            .mid = .{ 0.22, 0.11, 0.25 },
            .bot = .{ 0.08, 0.05, 0.12 },
            .glow_a = .{ 0.95, 0.42, 0.56 },
            .glow_b = .{ 0.48, 0.38, 0.96 },
            .ridge_1 = .{ 0.28, 0.14, 0.30 },
            .ridge_2 = .{ 0.18, 0.09, 0.22 },
            .ridge_3 = .{ 0.10, 0.05, 0.14 },
            .mountains = false,
        } else .{
            .top = .{ 0.96, 0.86, 0.88 },
            .mid = .{ 0.94, 0.89, 0.95 },
            .bot = .{ 0.86, 0.88, 0.96 },
            .glow_a = .{ 0.98, 0.64, 0.68 },
            .glow_b = .{ 0.72, 0.68, 0.96 },
            .ridge_1 = .{ 0.92, 0.78, 0.84 },
            .ridge_2 = .{ 0.84, 0.74, 0.88 },
            .ridge_3 = .{ 0.74, 0.68, 0.84 },
            .mountains = false,
        },
        .nebula_horizon => if (dark) .{
            .top = .{ 0.04, 0.05, 0.12 },
            .mid = .{ 0.10, 0.09, 0.24 },
            .bot = .{ 0.04, 0.06, 0.13 },
            .glow_a = .{ 0.36, 0.52, 0.98 },
            .glow_b = .{ 0.86, 0.32, 0.74 },
            .ridge_1 = .{ 0.13, 0.12, 0.26 },
            .ridge_2 = .{ 0.08, 0.09, 0.20 },
            .ridge_3 = .{ 0.05, 0.06, 0.13 },
            .mountains = false,
        } else .{
            .top = .{ 0.84, 0.88, 0.98 },
            .mid = .{ 0.90, 0.87, 0.96 },
            .bot = .{ 0.86, 0.91, 0.97 },
            .glow_a = .{ 0.56, 0.68, 0.98 },
            .glow_b = .{ 0.92, 0.66, 0.86 },
            .ridge_1 = .{ 0.78, 0.80, 0.94 },
            .ridge_2 = .{ 0.72, 0.76, 0.90 },
            .ridge_3 = .{ 0.64, 0.70, 0.86 },
            .mountains = false,
        },
        .mist_forest => if (dark) .{
            .top = .{ 0.05, 0.10, 0.10 },
            .mid = .{ 0.08, 0.18, 0.16 },
            .bot = .{ 0.04, 0.09, 0.08 },
            .glow_a = .{ 0.26, 0.76, 0.58 },
            .glow_b = .{ 0.56, 0.82, 0.52 },
            .ridge_1 = .{ 0.08, 0.16, 0.14 },
            .ridge_2 = .{ 0.05, 0.11, 0.10 },
            .ridge_3 = .{ 0.03, 0.07, 0.06 },
            .mountains = true,
        } else .{
            .top = .{ 0.84, 0.92, 0.90 },
            .mid = .{ 0.88, 0.94, 0.91 },
            .bot = .{ 0.78, 0.88, 0.84 },
            .glow_a = .{ 0.56, 0.84, 0.72 },
            .glow_b = .{ 0.76, 0.88, 0.72 },
            .ridge_1 = .{ 0.62, 0.76, 0.70 },
            .ridge_2 = .{ 0.48, 0.64, 0.58 },
            .ridge_3 = .{ 0.34, 0.48, 0.43 },
            .mountains = true,
        },
        .graphite_wave => if (dark) .{
            .top = .{ 0.07, 0.08, 0.10 },
            .mid = .{ 0.12, 0.13, 0.16 },
            .bot = .{ 0.06, 0.07, 0.09 },
            .glow_a = .{ 0.42, 0.52, 0.68 },
            .glow_b = .{ 0.30, 0.36, 0.46 },
            .ridge_1 = .{ 0.16, 0.17, 0.21 },
            .ridge_2 = .{ 0.11, 0.12, 0.15 },
            .ridge_3 = .{ 0.08, 0.09, 0.11 },
            .mountains = false,
        } else .{
            .top = .{ 0.88, 0.90, 0.93 },
            .mid = .{ 0.92, 0.93, 0.95 },
            .bot = .{ 0.84, 0.86, 0.90 },
            .glow_a = .{ 0.68, 0.75, 0.86 },
            .glow_b = .{ 0.78, 0.80, 0.85 },
            .ridge_1 = .{ 0.80, 0.82, 0.86 },
            .ridge_2 = .{ 0.74, 0.76, 0.81 },
            .ridge_3 = .{ 0.66, 0.69, 0.74 },
            .mountains = false,
        },
        .solar_sand => if (dark) .{
            .top = .{ 0.12, 0.08, 0.07 },
            .mid = .{ 0.24, 0.15, 0.10 },
            .bot = .{ 0.10, 0.06, 0.05 },
            .glow_a = .{ 0.96, 0.62, 0.26 },
            .glow_b = .{ 0.86, 0.36, 0.32 },
            .ridge_1 = .{ 0.28, 0.16, 0.11 },
            .ridge_2 = .{ 0.18, 0.10, 0.07 },
            .ridge_3 = .{ 0.11, 0.06, 0.04 },
            .mountains = true,
        } else .{
            .top = .{ 0.97, 0.91, 0.84 },
            .mid = .{ 0.95, 0.88, 0.78 },
            .bot = .{ 0.90, 0.82, 0.72 },
            .glow_a = .{ 0.98, 0.76, 0.46 },
            .glow_b = .{ 0.94, 0.64, 0.56 },
            .ridge_1 = .{ 0.86, 0.74, 0.62 },
            .ridge_2 = .{ 0.76, 0.62, 0.49 },
            .ridge_3 = .{ 0.64, 0.50, 0.38 },
            .mountains = true,
        },
    };

    const wf: f32 = @floatFromInt(w);
    const hf: f32 = @floatFromInt(h);
    var lum_sum: f64 = 0;

    for (0..h) |yi| {
        const v = @as(f32, @floatFromInt(yi)) / hf;
        // Vertical 3-stop sky gradient
        var base: [3]f32 = undefined;
        if (v < 0.55) {
            const t = v / 0.55;
            for (0..3) |c| base[c] = pal.top[c] * (1 - t) + pal.mid[c] * t;
        } else {
            const t = (v - 0.55) / 0.45;
            for (0..3) |c| base[c] = pal.mid[c] * (1 - t) + pal.bot[c] * t;
        }
        for (0..w) |xi| {
            const u = @as(f32, @floatFromInt(xi)) / wf;
            var r = base[0];
            var g = base[1];
            var b = base[2];

            // Soft volumetric dual orbs
            const d1 = (u - 0.24) * (u - 0.24) * 1.4 + (v - 0.28) * (v - 0.28) * 2.2;
            const d2 = (u - 0.78) * (u - 0.78) * 1.3 + (v - 0.36) * (v - 0.36) * 2.0;
            const g1 = @exp(-d1 * 4.5) * 0.42;
            const g2 = @exp(-d2 * 4.0) * 0.36;
            r += pal.glow_a[0] * g1 + pal.glow_b[0] * g2;
            g += pal.glow_a[1] * g1 + pal.glow_b[1] * g2;
            b += pal.glow_a[2] * g1 + pal.glow_b[2] * g2;

            if (pal.mountains) {
                const r1 = 0.52 + 0.08 * @sin(u * 5.2 + 0.4) + 0.035 * @sin(u * 13.7 + 1.2) + 0.015 * @cos(u * 27.0);
                const r2 = 0.65 + 0.07 * @sin(u * 4.4 + 2.1) + 0.03 * @cos(u * 11.3 + 0.5);
                const r3 = 0.78 + 0.06 * @sin(u * 3.8 + 4.0) + 0.025 * @sin(u * 15.1);
                if (v > r1) {
                    const f = @min(1.0, (v - r1) * 18.0);
                    r = r * (1 - f) + pal.ridge_1[0] * f;
                    g = g * (1 - f) + pal.ridge_1[1] * f;
                    b = b * (1 - f) + pal.ridge_1[2] * f;
                }
                if (v > r2) {
                    const f = @min(1.0, (v - r2) * 24.0);
                    r = r * (1 - f) + pal.ridge_2[0] * f;
                    g = g * (1 - f) + pal.ridge_2[1] * f;
                    b = b * (1 - f) + pal.ridge_2[2] * f;
                }
                if (v > r3) {
                    const f = @min(1.0, (v - r3) * 32.0);
                    r = r * (1 - f) + pal.ridge_3[0] * f;
                    g = g * (1 - f) + pal.ridge_3[1] * f;
                    b = b * (1 - f) + pal.ridge_3[2] * f;
                }
            } else {
                // Smooth silk wave ribbons
                const w1 = 0.42 + 0.14 * @sin(u * 4.2 + 0.6) + 0.05 * @cos(u * 8.4);
                const w2 = 0.62 + 0.12 * @sin(u * 3.6 + 2.4);
                const band1 = @exp(-((v - w1) * (v - w1)) * 42.0) * 0.34;
                const band2 = @exp(-((v - w2) * (v - w2)) * 32.0) * 0.28;
                r = r * (1 - band1) + pal.glow_a[0] * band1;
                g = g * (1 - band1) + pal.glow_a[1] * band1;
                b = b * (1 - band1) + pal.glow_a[2] * band1;
                r = r * (1 - band2) + pal.ridge_1[0] * band2;
                g = g * (1 - band2) + pal.ridge_1[1] * band2;
                b = b * (1 - band2) + pal.ridge_1[2] * band2;
            }

            const cr = std.math.clamp(r, 0, 1);
            const cg = std.math.clamp(g, 0, 1);
            const cb = std.math.clamp(b, 0, 1);
            const off = (yi * w + xi) * 4;
            rgba[off + 0] = @intFromFloat(cr * 255.0 + 0.5);
            rgba[off + 1] = @intFromFloat(cg * 255.0 + 0.5);
            rgba[off + 2] = @intFromFloat(cb * 255.0 + 0.5);
            rgba[off + 3] = 255;
            if ((xi & 7) == 0 and (yi & 7) == 0) {
                lum_sum += 0.2126 * cr + 0.7152 * cg + 0.0722 * cb;
            }
        }
    }

    const samples = @as(f64, @floatFromInt(((w + 7) / 8) * ((h + 7) / 8)));
    return .{
        .width = @intCast(w),
        .height = @intCast(h),
        .rgba = rgba,
        .luminance = @floatCast(if (samples > 0) lum_sum / samples else 0.5),
    };
}

/// Compute average perceptual luminance [0..1] of an RGBA buffer for adaptive text contrast.
pub fn averageLuminance(rgba: []const u8, width: u32, height: u32) f32 {
    if (width == 0 or height == 0 or rgba.len < @as(usize, width) * height * 4) return 0.5;
    const step_x = @max(1, width / 64);
    const step_y = @max(1, height / 64);
    var sum: f64 = 0;
    var count: usize = 0;
    var y: u32 = 0;
    while (y < height) : (y += step_y) {
        var x: u32 = 0;
        while (x < width) : (x += step_x) {
            const off = (@as(usize, y) * width + x) * 4;
            const r = @as(f64, @floatFromInt(rgba[off + 0])) / 255.0;
            const g = @as(f64, @floatFromInt(rgba[off + 1])) / 255.0;
            const b = @as(f64, @floatFromInt(rgba[off + 2])) / 255.0;
            sum += 0.2126 * r + 0.7152 * g + 0.0722 * b;
            count += 1;
        }
    }
    return @floatCast(if (count > 0) sum / @as(f64, @floatFromInt(count)) else 0.5);
}

pub fn wallpaperDir(a: std.mem.Allocator, data_dir: []const u8) ![]u8 {
    return std.fs.path.join(a, &.{ data_dir, "wallpapers" });
}

pub fn importFile(a: std.mem.Allocator, io: std.Io, data_dir: []const u8, src_path: []const u8) ![]u8 {
    const dir_path = try wallpaperDir(a, data_dir);
    defer a.free(dir_path);
    std.Io.Dir.cwd().createDirPath(io, dir_path) catch {};
    const base = std.fs.path.basename(src_path);
    const ext = std.fs.path.extension(base);
    const hash = std.hash.Wyhash.hash(0x57414c4c, src_path);
    const dest_name = try std.fmt.allocPrint(a, "wp-{x}{s}", .{ hash, if (ext.len > 0) ext else ".png" });
    defer a.free(dest_name);
    const dest_path = try std.fs.path.join(a, &.{ dir_path, dest_name });
    errdefer a.free(dest_path);

    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, src_path, a, .limited(64 << 20));
    defer a.free(bytes);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = dest_path, .data = bytes });
    return dest_path;
}

/// Stores a pasted wallpaper under a new name. unix_s is wall-clock time; a
/// random id keeps names unique, so an earlier wallpaper is never replaced.
pub fn savePastedPng(a: std.mem.Allocator, io: std.Io, data_dir: []const u8, png_bytes: []const u8, unix_s: i64) ![]u8 {
    const dir_path = try wallpaperDir(a, data_dir);
    defer a.free(dir_path);
    std.Io.Dir.cwd().createDirPath(io, dir_path) catch {};
    const stored = try @import("workbench").attachment_names.store(a, io, dir_path, "paste-", ".png", png_bytes, unix_s);
    a.free(stored.id);
    return stored.path;
}

pub fn listSaved(a: std.mem.Allocator, io: std.Io, data_dir: []const u8) ![][]u8 {
    const dir_path = try wallpaperDir(a, data_dir);
    defer a.free(dir_path);
    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return &.{};
    defer dir.close(io);
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |p| a.free(p);
        out.deinit(a);
    }
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file) continue;
        const ext = std.fs.path.extension(entry.name);
        if (std.ascii.eqlIgnoreCase(ext, ".png") or std.ascii.eqlIgnoreCase(ext, ".jpg") or std.ascii.eqlIgnoreCase(ext, ".jpeg") or std.ascii.eqlIgnoreCase(ext, ".webp")) {
            try out.append(a, try std.fs.path.join(a, &.{ dir_path, entry.name }));
        }
    }
    return try out.toOwnedSlice(a);
}

pub fn deleteSaved(io: std.Io, path: []const u8) void {
    std.Io.Dir.cwd().deleteFile(io, path) catch {};
}
