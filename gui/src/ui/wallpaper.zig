//! Window-space sampling shared by the shell and settings previews.
const std = @import("std");
const theme = @import("theme.zig");
const Rect = @import("core").geometry.Rect;

pub fn fit(r: Rect, width: f32, height: f32, contain: bool) Rect {
    const k = if (contain) @min(r.w / width, r.h / height) else @max(r.w / width, r.h / height);
    const w = width * k;
    const h = height * k;
    return .{ .x = r.x + (r.w - w) * 0.5, .y = r.y + (r.h - h) * 0.5, .w = w, .h = h };
}

pub fn uv(bounds: Rect, r: Rect) [4]f32 {
    return .{ (r.x - bounds.x) / bounds.w, (r.y - bounds.y) / bounds.h, (r.right() - bounds.x) / bounds.w, (r.bottom() - bounds.y) / bounds.h };
}

// Each cell stores a conservative RGB envelope, not a colour to be drawn.
// This accounts for small bright features even on a mostly black image.
pub const Grid = struct {
    const cols = 32;
    const rows = 20;
    const Range = struct {
        lo: [3]u8 = @splat(255),
        hi: [3]u8 = @splat(0),
        fn include(self: *Range, low: [3]u8, high: [3]u8) void {
            inline for (0..3) |i| {
                self.lo[i] = @min(self.lo[i], low[i]);
                self.hi[i] = @max(self.hi[i], high[i]);
            }
        }
    };
    cells: [rows][cols]Range = @splat(@splat(.{})),
    pub fn scan(self: *Grid, rgba: []const u8, width: usize, height: usize) void {
        self.* = .{};
        for (0..height) |y| {
            const row = &self.cells[y * rows / height];
            for (0..width) |x| {
                const px = rgba[(y * width + x) * 4 ..][0..4];
                const hi: [3]u8 = .{ px[0] +| (255 - px[3]), px[1] +| (255 - px[3]), px[2] +| (255 - px[3]) };
                row[x * cols / width].include(px[0..3].*, hi);
            }
        }
    }

    fn index(v: f32, n: usize) usize {
        return @intFromFloat(@min(@as(f32, @floatFromInt(n - 1)), @max(0, v * @as(f32, @floatFromInt(n)))));
    }

    fn extreme(self: *const Grid, tex: [4]f32, dark: bool) theme.Color {
        var all: Range = .{};
        for (self.cells[index(tex[1], rows) .. index(tex[3], rows) + 1]) |*row| {
            for (row[index(tex[0], cols) .. index(tex[2], cols) + 1]) |cell| all.include(cell.lo, cell.hi);
        }
        const col = if (dark) all.hi else all.lo;
        return theme.rgb(col[0], col[1], col[2]);
    }
};

pub const Frame = struct {
    base: u64 = 0,
    panel: u64 = 0,
    revision: u64 = 0,
    bounds: Rect = .{},
    grid: ?*const Grid = null,
    reference_ink: theme.Color = @splat(0),

    pub fn minOpacity(self: Frame, area: Rect, tint: theme.Color, p: theme.Palette) f32 {
        const grid = self.grid orelse return 0;
        const visible = area.intersect(self.bounds);
        if (visible.isEmpty()) return 0;
        const worst = grid.extreme(uv(self.bounds, visible), p.dark);
        // Linearise the actual composed RGB, not the mean of the image.
        // Use pre-clarity ink so clarity never alters the panel itself.
        const fg = theme.relativeLuminance(self.reference_ink);
        const limit = if (p.dark) (fg + 0.05) / 4.75 - 0.05 else (fg + 0.05) * 4.75 - 0.05;
        var lo: f32 = 0;
        var hi: f32 = 1;
        for (0..8) |_| {
            const a = (lo + hi) * 0.5;
            const bg = theme.relativeLuminance(theme.mix(worst, tint, a));
            if (if (p.dark) bg > limit else bg < limit) lo = a else hi = a;
        }
        if (hi < 0.01) return 0;
        // Reserve headroom for the soft corner washes, and retain travel
        // above 60% even when the natural tint would clip at the floor.
        return @min(1, hi + 0.025 + 0.055 * (1 - theme.glassClearMix(p.glass_level)));
    }
};

pub fn adaptInk(p: *theme.Palette) void {
    const amount = std.math.clamp(p.wallpaper_clarity, 0, 1);
    const ink = theme.hex(if (p.dark) 0xffffff else 0x000000);
    p.text = theme.mix(p.text, ink, amount * 0.50);
    p.text_muted = theme.mix(p.text_muted, ink, amount * 0.43);
    p.text_subtle = theme.mix(p.text_subtle, ink, amount * 0.40);
    p.icon_muted = theme.mix(p.icon_muted, ink, amount * 0.35);
}

test "panel protection follows crop and does not change with foreground clarity" {
    const t = std.testing;
    var grid: Grid = .{};
    var pixels: [32 * 20 * 4]u8 = @splat(0);
    for (0..32 * 20) |i| pixels[i * 4 + 3] = 255;
    @memset(pixels[8..12], 255);
    grid.scan(&pixels, 32, 20);
    const whole: Rect = .{ .x = 0, .y = 0, .w = 320, .h = 200 };
    const right: Rect = .{ .x = 170, .y = 0, .w = 150, .h = 200 };
    for (std.enums.values(theme.Preset)) |preset| {
        for ([_]bool{ false, true }) |dark| {
            var p = theme.palette(preset, dark);
            p.glass_level = 1;
            const f: Frame = .{ .bounds = whole, .grid = &grid, .reference_ink = p.text_subtle };
            const k = f.minOpacity(whole, p.panel_opaque, p);
            try t.expect(k > 0);
            if (dark) try t.expectEqual(@as(f32, 0), f.minOpacity(right, p.panel_opaque, p));
            const worst = theme.hex(if (dark) 0xffffff else 0);
            adaptInk(&p);
            try t.expectEqual(k, f.minOpacity(whole, p.panel_opaque, p));
            try t.expect(theme.contrastRatio(p.text_subtle, theme.mix(worst, p.panel_opaque, k)) >= 4.5);
        }
    }
}

/// The shell occupies four slots. Miniatures share a second set so opening
/// Settings doesn't invalidate protection during scrolling or typing.
pub const Protection = struct {
    const Key = struct {
        revision: u64,
        area: Rect,
        bounds: Rect,
        dark: bool,
        ink: theme.Color,
        tint: theme.Color,
        level: f32,
    };
    key: ?Key = null,
    opacity: f32 = 0,

    pub fn resolve(self: *Protection, frame: Frame, area: Rect, tint: theme.Color, p: theme.Palette) f32 {
        if (frame.grid == null) return 0;
        const key: Key = .{ .revision = frame.revision, .area = area, .bounds = frame.bounds, .dark = p.dark, .ink = frame.reference_ink, .tint = tint, .level = p.glass_level };
        if (self.key) |old| if (std.meta.eql(old, key)) return self.opacity;
        self.key = key;
        self.opacity = frame.minOpacity(area, tint, p);
        return self.opacity;
    }
};
