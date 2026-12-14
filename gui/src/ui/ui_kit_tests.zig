const std = @import("std");
const core = @import("core");
const rich = @import("rich");
const w = @import("widgets.zig");
const draw = @import("scene.zig");
const Tester = @import("tester.zig").Tester;
const C = w.UiContext;
const Rect = w.Rect;
const rect = w.rect;
const a = std.testing.allocator;
const expect = std.testing.expect;
const eq = std.testing.expectEqual;
fn state(comptime T: type, c: *C) *T {
    return @ptrCast(@alignCast(c.user_data.?));
}
fn tile(i: usize) Rect {
    return rect(8 + draw.number(i % 4) * 152, 8 + draw.number(i / 4) * 48, 144, 40);
}
const icons = std.enums.values(rich.icons.IconId);
fn iconTile(i: usize) Rect {
    return rect(8 + draw.number(i % 25) * 24, 208 + draw.number(i / 25) * 24, 22, 22);
}
fn gallery(c: *C, _: Rect) !void {
    for ([_]w.ButtonVariant{ .primary, .secondary, .ghost, .danger, .subtle, .accent_pill }, 0..) |variant, i|
        _ = try w.button(c, i + 1, tile(i), .{ .variant = variant, .label = "Button", .leading = .plus, .trailing = if (i == 1) .chevron_down else null });
    _ = try w.selectableCard(c, 11, tile(6), .{ .label = "Gemini", .selected = true, .icon = .gemini });
    _ = try w.switchToggle(c, 12, tile(7).inset(.symmetric(40, 5)), true);
    _ = try w.slider(c, 13, tile(8), 0.65, .{});
    _ = try w.segmentedControl(c, 14, tile(9), &.{ "One", "Two" }, 1);
    _ = try w.tabs(c, 15, tile(10), &.{ .{ .label = "Code", .icon = .code, .badge_count = 3 }, .{ .label = "Git" } }, 0, .horizontal);
    try w.badge(c, tile(11), "Running", .run);
    _ = try w.checkbox(c, 16, tile(12), true, "Enabled");
    _ = try w.iconButton(c, 17, tile(13), .settings, .{ .active = true });
    try w.quotaMeter(c, tile(14), "Quota", 4, 10, .success);
    try w.divider(c, tile(15), true);
    for (icons, 0..) |id, i| try c.icon(id, iconTile(i), if (i % 2 == 0) .{ 1, 0, 0, 1 } else .{ 0, 1, 0, 1 });
}
fn pixel(t: *Tester, bytes: []const u8, x: usize, y: usize) [4]u8 {
    return bytes[(y * t.width + x) * 4 ..][0..4].*;
}
fn nearColor(pixel_bgra: [4]u8, color: w.Color) bool {
    for (0..3) |i| {
        if (@abs(draw.number(pixel_bgra[2 - i]) - color[i] * 255) > 4) return false;
    }
    return true;
}
fn fingerprint(t: *Tester, bytes: []const u8, r: Rect) struct { hash: u64, coverage: usize } {
    var hash = std.hash.Wyhash.init(0);
    var count: usize = 0;
    const bg = pixel(t, bytes, 0, 0);
    for (@as(usize, @intFromFloat(r.y * t.scale))..@as(usize, @intFromFloat(r.bottom() * t.scale))) |y| {
        for (@as(usize, @intFromFloat(r.x * t.scale))..@as(usize, @intFromFloat(r.right() * t.scale))) |x| {
            const p = pixel(t, bytes, x, y);
            hash.update(&p);
            if (!std.mem.eql(u8, &bg, &p)) count += 1;
        }
    }
    return .{ .hash = hash.final(), .coverage = count };
}
const color_brands = [_][]const u8{ "antigravity", "gemini", "claude", "deepseek", "qwen", "zhipu", "aws", "openrouter" };
const atlas_brands = color_brands ++ [_][]const u8{ "openai", "kimi", "pi", "dim", "opencode", "magpie", "grok", "github", "ollama" };
const file_ids = std.enums.values(rich.file_icons.FileIconId);
fn atlasSlot(i: usize) Rect {
    return rect(8 + draw.number(i % 10) * 48, 8 + draw.number(i / 10) * 48, 32, 32);
}
fn atlasGallery(c: *C, bounds: Rect) !void {
    try c.box(bounds, 0, if (c.palette.dark) .{ 0, 0, 0, 1 } else @splat(1));
    for (atlas_brands, 0..) |slug, i| try c.brandSlug(slug, atlasSlot(i), null);
    for (file_ids, atlas_brands.len..) |id, i| try c.icons.drawFileIcon(c.scene, id, atlasSlot(i), &c.palette, c.scale);
    const base = atlas_brands.len + file_ids.len;
    try c.kephalMark(atlasSlot(base));
    try c.agentTile("agy", atlasSlot(base + 1), true);
    try c.agentTile("codex", atlasSlot(base + 2), false);
    try c.agentTile("unknown-agent", atlasSlot(base + 3), false);
}

fn countInk(t: *Tester, bytes: []const u8, r: Rect, ink: ?w.Color) usize {
    var count: usize = 0;
    for (@as(usize, @intFromFloat(r.y))..@as(usize, @intFromFloat(r.bottom()))) |y| {
        for (@as(usize, @intFromFloat(r.x))..@as(usize, @intFromFloat(r.right()))) |x| {
            const p = pixel(t, bytes, x, y);
            if (if (ink) |tint| nearColor(p, tint) else @max(p[0], p[1], p[2]) - @min(p[0], p[1], p[2]) > 16) count += 1;
        }
    }
    return count;
}

test "real brands, rectangular marks, agent tiles and every file icon survive Vulkan readback and allocation-free atlas replay" {
    const t = try Tester.init(a, 480, 48 * ((atlas_brands.len + file_ids.len + 4 + 9) / 10), true);
    defer t.deinit();
    const theme = @import("theme.zig");
    t.setView(atlasGallery, null);
    for ([_]bool{ false, true }) |dark| {
        t.ctx.palette = @import("theme.zig").palette(.spring_missive, dark);
        try t.frame();
        const entries = t.ctx.icons.entries.count();
        const version = t.ctx.text.version;
        const submitted = t.ctx.renderer.?.submission_id;
        {
            // Any SVG resolution, parse, rasterization or new glyph allocation would fail.
            t.ctx.text.a = std.testing.failing_allocator;
            defer t.ctx.text.a = a;
            try t.frame();
        }
        try eq(entries, t.ctx.icons.entries.count());
        try eq(version, t.ctx.text.version);
        try eq(submitted, t.ctx.renderer.?.submission_id);
        try eq(draw.Mode.unchanged, t.mode);
        const bytes = try t.readbackBGRA(a);
        defer a.free(bytes);
        for (atlas_brands, 0..) |slug, i| {
            const ink: ?w.Color = if (i >= color_brands.len) t.ctx.palette.text else if (std.mem.eql(u8, slug, "claude")) theme.hex(0xD97757) else null;
            try expect(countInk(t, bytes, atlasSlot(i), ink) > 8);
            if (std.mem.eql(u8, slug, "aws")) try expect(countInk(t, bytes, atlasSlot(i), if (dark) theme.hex(0xffffff) else theme.hex(0)) > 8);
            if (std.mem.eql(u8, slug, "openrouter")) try expect(countInk(t, bytes, atlasSlot(i), theme.hex(0xC8FF00)) > 8);
        }
        for (file_ids, atlas_brands.len..) |id, i| {
            if (rich.file_icons.lineIcon(id) != null or id == .file_zig) {
                try expect(fingerprint(t, bytes, atlasSlot(i)).coverage > 30);
            } else {
                const ink: ?w.Color = if (id == .file_go) theme.hex(if (dark) 0x82C5D5 else 0x207486) else null;
                try expect(countInk(t, bytes, atlasSlot(i), ink) > 8);
            }
        }
        const base = atlas_brands.len + file_ids.len;
        const mark = atlasSlot(base);
        try expect(countInk(t, bytes, mark.inset(.{ .top = 8, .bottom = 8 }), null) > 15);
        try eq(@as(usize, 0), fingerprint(t, bytes, rect(mark.x, mark.y, mark.w, 7)).coverage);
        try expect(countInk(t, bytes, atlasSlot(base + 1).inset(.all(7)), null) > 12);
        const codex = rich.ai_logo.agentSpec("codex", dark);
        try expect(countInk(t, bytes, atlasSlot(base + 2).inset(.all(6)), theme.hex(codex.logo_mono)) > 5);
        const unknown = rich.ai_logo.agentSpec("unknown-agent", dark);
        try expect(countInk(t, bytes, atlasSlot(base + 3).inset(.all(3)), theme.hex(unknown.accent)) > 4);
        std.debug.print("Icon atlas {s} | dark={} | {d} brands, {d} file types | warm replay: 0 allocations in atlas, 0 GPU submissions\n", .{ std.mem.sliceTo(&t.lastStats().adapter_name, 0), dark, atlas_brands.len, file_ids.len });
    }
}

test "installer chips reuse the Kubai package mask across themes at chat size" {
    const c = try C.init(a, null);
    defer c.deinit();
    try c.beginFrame(240, 120, 1, 0);
    const r = rect(4, 3, 15, 15);
    c.palette = @import("theme.zig").palette(.spring_missive, false);
    try c.icon(.package, r, c.palette.accent);
    const mark = c.scene.items.getLast().i;
    const version = c.text.version;
    try c.fileIcon("dist/Kephal-Setup-windows-amd64-dc1ceb1.exe", r);
    try eq(mark.uv, c.scene.items.getLast().i.uv);
    try eq(c.palette.accent, c.scene.items.getLast().i.color);
    c.palette = @import("theme.zig").palette(.spring_missive, true);
    try c.fileIcon("Kephal.msi", r);
    try eq(mark.uv, c.scene.items.getLast().i.uv);
    try eq(c.palette.accent, c.scene.items.getLast().i.color);
    try eq(version, c.text.version);
    try c.fileIcon("kephal.exe", r);
    try expect(!std.meta.eql(mark.uv, c.scene.items.getLast().i.uv));
}

test "brand cache owns transient slugs and separates color, size, theme and accent while sharing masks" {
    const catalogBrand = rich.ai_logo.catalogModelBrandSlug;
    try std.testing.expectEqualStrings("gemini", catalogBrand("agy", "neon", "Gemini 4 Neon"));
    try std.testing.expectEqualStrings("gemini", catalogBrand("pi", "gemini/flash", "Flash"));
    try std.testing.expectEqualStrings("openai", catalogBrand("agy", "gpt-5.4", "Claude alias"));
    try std.testing.expectEqualStrings("antigravity", catalogBrand("agy", "local", "Private model"));
    const c = try C.init(a, null);
    defer c.deinit();
    try c.beginFrame(240, 120, 1.5, 0);
    const r = rect(4, 6, 20, 20);
    const ink = @import("theme.zig").hex(0xfa2800);
    var transient = "openai".*;
    try c.brandSlug(&transient, r, null);
    @memset(&transient, 'x');
    const first = c.text.version;
    try c.runtimeBrand("codex", r, ink);
    c.palette.dark = !c.palette.dark;
    try c.modelBrand("agy", "gpt-5.4", r, null);
    try eq(first, c.text.version);
    try eq(ink, c.scene.items.items[1].i.color);
    try eq(c.palette.text, c.scene.items.items[2].i.color);
    try c.brandSlug("gemini", r, null);
    const color_uv = c.scene.items.getLast().i.uv;
    try c.brandSlug("gemini", r, ink);
    try eq(first + 1, c.text.version);
    try eq(color_uv, c.scene.items.getLast().i.uv);
    try eq(@as(draw.Vec4, @splat(1)), c.scene.items.getLast().i.color);
    c.palette.dark = !c.palette.dark;
    try c.brandSlug("gemini", r, null);
    try eq(first + 2, c.text.version);
    const other_uv = c.scene.items.getLast().i.uv;
    try expect(!std.meta.eql(color_uv, other_uv));
    try c.brandSlug("gemini", r, ink);
    try eq(first + 2, c.text.version);
    try eq(other_uv, c.scene.items.getLast().i.uv);
    try c.kephalMark(r);
    const mark = c.scene.items.getLast().i;
    try eq(draw.Rect{ 6, 16.5, 30, 15 }, mark.rect);
    try eq(@as(f32, 30), mark.uv[2] - mark.uv[0]);
    try eq(@as(f32, 15), mark.uv[3] - mark.uv[1]);
    c.palette.accent = ink;
    c.palette.primary = ink;
    c.palette.primary_fill = ink;
    try c.kephalMark(r);
    c.palette.dark = !c.palette.dark;
    try c.kephalMark(r);
    try c.icons.drawBrand(c.scene, .kephal, r, ink, &c.palette, c.scale);
    try c.kephalMark(rect(4, 6, 28, 14));
    try eq(first + 7, c.text.version);
    try c.fileIcon("tree/main.go", r);
    try c.icons.drawFileIcon(c.scene, .file_go, r, &c.palette, c.scale);
    try eq(first + 8, c.text.version);
    try c.brandSlug("absent-logo", r, null);
    try eq(c.palette.accent, c.scene.items.getLast().i.color);
    try c.icon(.sparkles, r, ink);
    try eq(first + 9, c.text.version);
    try std.testing.expectError(error.InvalidMask, c.text.cacheMaskRect(2, 1, &.{1}));
    try std.testing.expectError(error.InvalidColorIcon, c.text.cacheColorRect(2, 1, &.{ 1, 2, 3, 4 }));
}

const ModelSheet = struct {
    result: w.ModelRowResult = .{},
    favorited: bool = false,
    fn paint(c: *C, view: Rect) !void {
        try c.box(view, 0, .{ 0, 0, 0, 1 });
        try c.box(rect(view.w / 2, 0, view.w / 2, view.h), 0, @splat(1));
        _ = try w.glassModal(c, view, view.inset(.all(6)), .{ .content = contents });
    }
    fn contents(c: *C, _: Rect) !void {
        try w.sectionCard(c, rect(18, 18, 444, 102), .{});
        const s = state(ModelSheet, c);
        s.result = try w.modelRow(c, 51, rect(24, 24, 432, 44), .{
            .title = "Gemini 4 Neon",
            .icon = .gemini,
            .effort = "极高",
            .effort_icon = .agy,
            .context_badge = "1M",
            .selected = true,
            .favorited = s.favorited,
        });
        if (s.result.star_clicked) s.favorited = !s.favorited;
        _ = try w.modelRow(c, 52, rect(24, 68, 432, 44), .{ .title = "Claude", .icon = .claude });
        try w.keycap(c, rect(20, 130, 52, 22), "Ctrl M");
    }
};
test "styled labels align the weighted run and clip full text when ellipsis is disabled" {
    const c = try C.init(a, null);
    defer c.deinit();
    try c.beginFrame(200, 80, 1.5, 0);
    const r = rect(8, 4, 80, 30);
    var opts = w.LabelOptions{ .px = 13, .weight = .bold, .mono = true, .color = c.palette.accent };
    try c.labelStyled(r, "M", opts);
    opts.align_x = .center;
    try c.labelStyled(r, "M", opts);
    opts.align_x = .right;
    try c.labelStyled(r, "M", opts);
    const runs = c.scene.items.items;
    try eq(@as(usize, 3), runs.len);
    try expect(runs[0].i.rect[0] < runs[1].i.rect[0] and runs[1].i.rect[0] < runs[2].i.rect[0]);
    try std.testing.expectApproxEqAbs((runs[0].i.rect[0] + runs[2].i.rect[0]) / 2, runs[1].i.rect[0], 1);
    try eq(c.palette.accent, runs[2].i.color);
    opts.ellipsis = false;
    const small = rect(10, 12, 15, 22);
    try c.labelStyled(small, "long label", opts);
    try eq(c.pixels(small), c.scene.clips.items[c.scene.items.items[3].clip].rect);
}
test "model sheet attenuates the backdrop and routes independent row actions on the cached glass" {
    const t = try Tester.init(a, 480, 240, true);
    defer t.deinit();
    var s = ModelSheet{};
    t.setView(ModelSheet.paint, &s);
    for ([_]@import("theme.zig").Preset{ .nebula, .graphite, .spring_missive }) |preset| for ([_]bool{ true, false }) |dark| {
        t.ctx.palette = @import("theme.zig").palette(preset, dark);
        t.ctx.palette.glass_level = 0.75;
        try t.frame();
        const pixels = try t.readbackBGRA(a);
        defer a.free(pixels);
        const black = pixel(t, pixels, 125, 180);
        const white = pixel(t, pixels, 355, 180);
        var contrast: f32 = 0;
        for ([_]f32{ 0.0722, 0.7152, 0.2126 }, 0..) |coefficient, ch|
            contrast += coefficient * (draw.number(white[ch]) - draw.number(black[ch]));
        const veil = 1 - contrast / 255;
        std.debug.print("{s} dark={} | measured glass veil {d:.3}\n", .{ preset.label(), dark, veil });
        try expect(veil >= 0.80 and veil < 0.98);
        if (preset == .spring_missive) try std.testing.expectApproxEqAbs(@as(f32, if (dark) 0.882 else 0.805), veil, 0.002);
    };
    const effort = s.result.effort_rect;
    const y = effort.y + effort.h / 2;
    try t.moveMouse(effort.x - 12, y);
    try t.frame();
    try eq(draw.Mode.hit, t.mode);
    try eq(@as(u32, 0), t.lastStats().blur_passes);
    try expect(s.result.hovered);
    try t.click(effort.x - 12, y);
    try t.frame();
    try expect(s.favorited and s.result.star_clicked and !s.result.clicked and !s.result.effort_clicked);
    try t.click(effort.x + effort.w / 2, y);
    try t.frame();
    try expect(s.result.effort_clicked and !s.result.clicked and !s.result.star_clicked);
    try t.keyDown(.enter, .{});
    try t.frame();
    try expect(s.result.effort_clicked and !s.result.clicked);
    try t.click(80, y);
    try t.frame();
    try expect(s.result.clicked and !s.result.star_clicked and !s.result.effort_clicked);
    try t.moveMouse(2, 2);
    try t.keyDown(.tab, .{});
    try t.keyDown(.enter, .{});
    try t.frame();
    try expect(s.result.star_clicked and !s.result.clicked and !s.result.hovered);
    try t.keyDown(.tab, .{});
    try t.keyDown(.enter, .{});
    try t.frame();
    try expect(s.result.effort_clicked and !s.result.clicked);
    try t.frame();
    try eq(draw.Mode.unchanged, t.mode);
    try expect(!t.frameRequested());
}
test "widget gallery and all tinted atlas icons have live BGRA coverage at fractional DPI" {
    const gallery_height: u32 = @intFromFloat(@ceil((iconTile(icons.len - 1).bottom() + 6) * 1.5));
    const t = try Tester.init(a, 930, gallery_height, true);
    defer t.deinit();
    t.scale = 1.5;
    t.setView(gallery, null);
    try t.frame();
    const first = t.lastStats();
    const px = try t.readbackBGRA(a);
    defer a.free(px);
    var hashes: [16]u64 = undefined;
    for (0..16) |i| {
        const region = fingerprint(t, px, tile(i));
        try expect(region.coverage > 15);
        try expect(std.mem.indexOfScalar(u64, hashes[0..i], region.hash) == null);
        hashes[i] = region.hash;
    }
    const card = tile(6);
    const left: usize = @intFromFloat(card.x * t.scale);
    const middle: usize = @intFromFloat((card.y + card.h / 2) * t.scale);
    try expect(nearColor(pixel(t, px, left + 1, middle), t.ctx.palette.accent));
    try expect(nearColor(pixel(t, px, left + 7, middle), t.ctx.palette.accent_surface));
    const badge_x: usize = @intFromFloat((card.right() - 22) * t.scale);
    var check_pixels: usize = 0;
    var badge_pixels: usize = 0;
    for (middle - 10..middle + 10) |y| for (badge_x - 10..badge_x + 10) |x| {
        const p = pixel(t, px, x, y);
        if (nearColor(p, t.ctx.palette.accent_fg)) check_pixels += 1;
        if (nearColor(p, t.ctx.palette.accent_fill)) badge_pixels += 1;
    };
    try expect(check_pixels > 4 and badge_pixels > 40);
    for (icons, 0..) |_, i| {
        const r = iconTile(i);
        try expect(fingerprint(t, px, r).coverage > 10);
        var tinted: usize = 0;
        for (@as(usize, @intFromFloat(r.y * t.scale))..@as(usize, @intFromFloat(r.bottom() * t.scale))) |y|
            for (@as(usize, @intFromFloat(r.x * t.scale))..@as(usize, @intFromFloat(r.right() * t.scale))) |x| {
                const p = pixel(t, px, x, y);
                if (if (i % 2 == 0) p[2] > 160 and p[1] < 50 else p[1] > 160 and p[2] < 50) tinted += 1;
            };
        try expect(tinted > 3);
    }
    const n = t.ctx.icons.entries.count();
    const revision = t.ctx.text.version;
    try t.frame();
    try eq(draw.Mode.unchanged, t.mode);
    try eq(n, t.ctx.icons.entries.count());
    try eq(revision, t.ctx.text.version);
    try eq(@as(u32, 0), t.lastStats().draw_calls);
    std.debug.print("Widget gallery {s} | {d} icons | {d} ns | {d} draws | warm unchanged, 0 draws\n", .{ std.mem.sliceTo(&first.adapter_name, 0), icons.len, first.gpu_ns, first.draw_calls });
}
const ListView = struct {
    list: core.virtual_list.VirtualList,
    rows: usize = 0,
    first: usize = 0,
    fn row(c: *C, i: usize, r: Rect) !void {
        const s = state(ListView, c);
        if (s.rows == 0) s.first = i;
        s.rows += 1;
        _ = try w.button(c, w.childId(80, i), r, .{ .label = "Row" });
    }
    fn paint(c: *C, r: Rect) !void {
        const s = state(ListView, c);
        s.rows = 0;
        try w.virtualListView(c, 80, r, &s.list, 10000, row);
    }
};
test "10000-row viewport routes wheel through child buttons, scrollbar drag and trackpad to exact idle" {
    const t = try Tester.init(a, 220, 400, false);
    defer t.deinit();
    var s = ListView{ .list = .init(a) };
    defer s.list.deinit();
    s.list.setEstimatedHeight(20);
    t.setView(ListView.paint, &s);
    try t.frame();
    try eq(@as(usize, 20), s.rows);
    try t.wheel(50, 50, 410);
    try t.advance(16);
    try expect(t.frameRequested() and s.first > 0);
    var frames: usize = 0;
    while (t.frameRequested() and frames < 180) : (frames += 1) {
        try t.advance(16);
        try expect(s.rows >= 20 and s.rows <= 21);
    }
    try expect(!t.frameRequested());
    try eq(@as(f64, 410), s.list.scroll_y);
    try t.mouseDown(214, 10);
    try t.frame();
    try t.moveMouse(214, 180);
    try t.frame();
    try t.mouseUp(214, 180);
    try t.frame();
    try expect(s.first > 1000 and s.list.grab_fraction == null);
    const start = s.list.scroll_y;
    try t.trackpad(50, 50, 30);
    try t.advance(16);
    try t.endTrackpad(true);
    try t.advance(16);
    try expect(s.list.scroll_y > start + 30);
    for (0..160) |_| if (t.frameRequested()) try t.advance(16);
    try expect(!t.frameRequested());
}
const EditorView = struct {
    editor: core.editor_core.EditorCore,
    borderless: bool = false,
    fn paint(c: *C, r: Rect) !void {
        const s = state(EditorView, c);
        _ = try w.textArea(c, 91, r, &s.editor, .{ .placeholder = "Type here", .borderless = s.borderless });
    }
};
test "native IME keeps Chinese preedit out of the document and follows writable editor focus" {
    const Fields = struct {
        first: core.editor_core.EditorCore,
        second: core.editor_core.EditorCore,
        readonly: core.editor_core.EditorCore,
        fn paint(c: *C, _: Rect) !void {
            const s = state(@This(), c);
            _ = try w.textInput(c, 10, rect(0, 0, 240, 32), &s.first, .{});
            _ = try w.textArea(c, 20, rect(0, 40, 240, 70), &s.second, .{});
            _ = try w.textInput(c, 30, rect(0, 120, 240, 32), &s.readonly, .{ .read_only = true });
        }
    };
    const t = try Tester.init(a, 250, 160, false);
    defer t.deinit();
    var s = Fields{ .first = try .init(a, .{}), .second = try .init(a, .{}), .readonly = try .init(a, .{}) };
    defer s.readonly.deinit();
    defer s.first.deinit();
    defer s.second.deinit();
    t.setView(Fields.paint, &s);
    try t.frame();
    try expect(t.ctx.ime_target == null);
    try t.click(12, 12);
    try t.frame();
    try expect(t.ctx.ime_target.?.id == 10 and !t.ctx.ime_target.?.multiline);
    try t.ctx.platformEvent(.{ .ime_composition = .{ .text = "ni hao", .caret = 6 } });
    try t.frame();
    try std.testing.expectEqualStrings("", s.first.text());
    try expect(t.ctx.preedit_underlines == 1);
    try t.ctx.platformEvent(.{ .ime_commit = "你好" });
    try t.ctx.platformEvent(.{ .ime_composition = .{ .text = "世", .caret = 3 } });
    try t.frame();
    try std.testing.expectEqualStrings("你好", s.first.text());
    try t.click(12, 52);
    if (@import("builtin").os.tag == .linux) try t.ctx.platformEvent(.{ .ime_commit = "旧" });
    try t.frame();
    try expect(s.first.composition() == null);
    try expect(t.ctx.ime_target.?.id == 20 and t.ctx.ime_target.?.multiline);
    try std.testing.expectEqualStrings("", s.second.text());
    try t.ctx.platformEvent(.{ .ime_composition = .{ .text = "shi", .caret = 3, .hide_caret = true } });
    try t.frame();
    if (@import("builtin").os.tag == .linux) try expect(!try t.ctx.caretBlink(20, true, 3, false, true));
    try t.ctx.platformEvent(.ime_end);
    try t.frame();
    try expect(s.second.composition() == null and s.second.text().len == 0);
    try t.ctx.platformEvent(.{ .ime_commit = "世界" });
    try t.frame();
    try std.testing.expectEqualStrings("世界", s.second.text());
    try t.click(12, 132);
    try t.frame();
    try expect(t.ctx.ime_target == null);
}

test "text area routes UTF-8, preedit marks, IMM caret, clipboard, drag selection and undo redo" {
    const t = try Tester.init(a, 300, 110, true);
    defer t.deinit();
    var s = EditorView{ .editor = try .init(a, .{}) };
    defer s.editor.deinit();
    t.setView(EditorView.paint, &s);
    try t.frame();
    try t.click(12, 14);
    try t.textInput("Hello ");
    try t.textInput("中文");
    try t.frame();
    try std.testing.expectEqualStrings("Hello 中文", s.editor.text());
    const before = t.ctx.caret_screen_rect.?;
    try t.imeUpdate("拼音", 3);
    try t.frame();
    try expect(t.ctx.preedit_underlines == 1 and t.ctx.caret_screen_rect.?[0] > before[0]);
    const composed = try t.readbackBGRA(a);
    defer a.free(composed);
    const underline_y: usize = @intFromFloat(before[1] + before[3] - 2);
    try expect(nearColor(pixel(t, composed, @intFromFloat(before[0] + 4), underline_y), t.ctx.palette.accent));
    try std.testing.expectEqualStrings("Hello 中文", s.editor.text());
    try t.imeCommit("好");
    try t.frame();
    try eq(@as(usize, 0), t.ctx.preedit_underlines);
    try std.testing.expectEqualStrings("Hello 中文好", s.editor.text());
    try t.keyDown(.z, .{ .ctrl = true });
    try t.frame();
    try std.testing.expectEqualStrings("Hello 中文", s.editor.text());
    try t.keyDown(.y, .{ .ctrl = true });
    try t.frame();
    try std.testing.expectEqualStrings("Hello 中文好", s.editor.text());
    try t.mouseDown(8, 12);
    try t.moveMouse(280, 12);
    try t.mouseUp(280, 12);
    try t.frame();
    try std.testing.expectEqualStrings(s.editor.text(), s.editor.selectedText());
    try t.keyDown(.x, .{ .ctrl = true });
    try t.frame();
    try eq(@as(usize, 0), s.editor.text().len);
    try t.keyDown(.v, .{ .ctrl = true });
    try t.frame();
    try std.testing.expectEqualStrings("Hello 中文好", s.editor.text());
    s.borderless = true;
    try t.frame();
    const transparent = try t.readbackBGRA(a);
    defer a.free(transparent);
    try expect(nearColor(pixel(t, transparent, 1, 55), t.ctx.palette.canvas));
    try expect(t.ctx.caret_screen_rect != null);
}
const ModalView = struct {
    open: bool = false,
    work: u32 = 0,
    background_clicks: usize = 0,
    clicks: usize = 0,
    fn body(c: *C, _: Rect) !void {
        const s = state(ModalView, c);
        if ((try w.button(c, 102, rect(55, 52, 90, 34), .{ .label = if (c.pressed == 102) "应用" else "Apply" })).clicked) s.clicks += 1;
        if ((try w.button(c, 103, rect(155, 52, 80, 34), .{ .label = "Close" })).clicked) s.open = false;
    }
    fn paint(c: *C, r: Rect) !void {
        const s = state(ModalView, c);
        try c.scheduler.register(107, .workbench, true);
        if (!c.paused() and c.dt > 0) s.work += 1;
        try c.box(rect(3 + draw.number(s.work), 5, 30, 30), 8, c.palette.accent);
        _ = try w.glassModal(c, r, rect(40, 32, 210, 90), .{ .id = 101, .open = &s.open, .content = body });
        if ((try w.button(c, 100, rect(5, 130, 150, 30), .{ .label = "Workbench" })).clicked) s.background_clicks += 1;
    }
};
test "modal suspends workbench frames, traps input, reuses the hardware backdrop and resumes immediately" {
    const t = try Tester.init(a, 320, 180, true);
    defer t.deinit();
    var s = ModalView{};
    t.setView(ModalView.paint, &s);
    try t.frame();
    try t.click(20, 140);
    try t.advance(16);
    try eq(@as(?u64, 100), t.ctx.layout.focused);
    s.open = true;
    try t.advance(16);
    try eq(draw.Mode.miss, t.mode);
    const miss = t.lastStats();
    const frozen = s.work;
    try t.advance(3000);
    try eq(frozen, s.work);
    try expect(!t.frameRequested());
    try t.keyDown(.tab, .{});
    try t.frame();
    try eq(@as(?u64, 103), t.ctx.layout.focused);
    try t.keyDown(.tab, .{});
    try t.frame();
    try eq(@as(?u64, 102), t.ctx.layout.focused);
    try t.moveMouse(60, 60);
    try t.frame();
    try eq(draw.Mode.hit, t.mode);
    try eq(@as(u32, 0), t.lastStats().blur_passes);
    const hit = t.lastStats();
    try t.mouseDown(60, 60);
    try t.frame();
    try eq(draw.Mode.hit, t.mode);
    try eq(@as(u32, 0), t.lastStats().blur_passes);
    try t.mouseUp(60, 60);
    try t.frame();
    try eq(draw.Mode.hit, t.mode);
    try eq(@as(usize, 1), s.clicks);
    try eq(@as(u32, 0), t.lastStats().blur_passes);
    try expect(!t.frameRequested());
    try t.click(178, 64);
    try t.frame();
    try expect(!s.open and t.frameRequested());
    try eq(@as(?u64, 100), t.ctx.layout.focused);
    try t.advance(16);
    try expect(s.work > frozen);
    s.open = true;
    try t.frame();
    try t.click(20, 140);
    try t.frame();
    try expect(!s.open);
    try eq(@as(usize, 1), s.background_clicks);
    std.debug.print("Modal 320x180 | miss {d} ns | hover hit {d} ns | {d} hit blur passes | idle 0 frames requested\n", .{ miss.gpu_ns, hit.gpu_ns, hit.blur_passes });
}
const MenuView = struct {
    open: bool = false,
    context: bool = false,
    index: usize = 0,
    background: usize = 0,
    fn paint(c: *C, _: Rect) !void {
        const s = state(MenuView, c);
        const anchor = rect(8, 8, 140, 30);
        const options = &[_][]const u8{ "First", "Second", "Third" };
        const result = if (s.context) try w.contextMenu(c, 201, anchor, options, s.index, &s.open) else try w.dropdown(c, 201, anchor, options, s.index, &s.open);
        s.index = result.index;
        if ((try w.button(c, 202, rect(8, 45, 230, 115), .{ .label = "Under menu" })).clicked) s.background += 1;
    }
};
test "dropdown and context menu paint and hit above later widgets, navigate, accept and dismiss" {
    const t = try Tester.init(a, 260, 180, false);
    defer t.deinit();
    var s = MenuView{};
    t.setView(MenuView.paint, &s);
    try t.frame();
    try t.click(32, 20);
    try t.frame();
    try expect(s.open);
    try eq(@as(?u64, w.childId(201, 1)), t.hitIdAt(40, 86));
    try t.keyDown(.down, .{});
    try t.keyDown(.down, .{});
    try t.keyDown(.up, .{});
    try t.keyDown(.enter, .{});
    try t.frame();
    try eq(@as(usize, 1), s.index);
    try expect(!s.open);
    try t.click(32, 20);
    try t.frame();
    try t.click(40, 114);
    try t.frame();
    try eq(@as(usize, 2), s.index);
    s.context = true;
    s.open = true;
    try t.frame();
    try t.keyDown(.down, .{});
    try t.keyDown(.enter, .{});
    try t.frame();
    try eq(@as(usize, 0), s.index);
    s.open = true;
    try t.frame();
    try t.keyDown(.escape, .{});
    try t.frame();
    try expect(!s.open);
    s.open = true;
    try t.frame();
    try t.click(210, 140);
    try t.frame();
    try expect(!s.open);
    try eq(@as(usize, 0), s.background);
}

const Form = struct {
    editor: core.editor_core.EditorCore,
    checked: bool = false,
    loading: bool = false,
    disabled_clicks: usize = 0,
    submitted: bool = false,
    tab: usize = 0,
    value: f32 = 0,
    fn paint(c: *C, _: Rect) !void {
        const s = state(Form, c);
        if ((try w.button(c, 301, rect(0, 0, 90, 30), .{ .label = "Load", .loading = s.loading, .disabled = true })).clicked)
            s.disabled_clicks += 1;
        s.checked = (try w.switchToggle(c, 302, rect(0, 35, 48, 24), s.checked)).checked;
        s.value = (try w.slider(c, 303, rect(0, 64, 220, 28), s.value, .{ .show_value = false })).value;
        s.tab = (try w.tabs(c, 304, rect(224, 0, 90, 120), &.{ .{ .label = "General" }, .{ .label = "Models" }, .{ .label = "Usage" } }, s.tab, .vertical)).index;
        s.submitted = (try w.textInput(c, 305, rect(0, 94, 220, 32), &s.editor, .{})).submitted;
        _ = try w.iconButton(c, 306, rect(0, 134, 32, 32), .info, .{ .tooltip = "Help" });
        try w.toastOverlay(c, rect(40, 125, 180, 84), &.{.{ .text = "Saved", .expires_at = 0.1 }});
        _ = try w.emptyState(c, rect(0, 220, 300, 150), .inbox, "Inbox", "No messages", "Compose");
    }
};
test "form controls use the native event adapter, settle springs, expire toasts and honor reduced motion" {
    const t = try Tester.init(a, 320, 384, false);
    defer t.deinit();
    var s = Form{ .editor = try .init(a, .{}) };
    defer s.editor.deinit();
    t.setView(Form.paint, &s);
    try t.frame();
    try expect(t.frameRequested());
    const with_toast = t.ctx.scene.items.items.len;
    try t.advance(150);
    try expect(!t.frameRequested() and t.ctx.scene.items.items.len < with_toast);
    try t.click(15, 12);
    try t.frame();
    try eq(@as(usize, 0), s.disabled_clicks);
    try t.click(16, 45);
    try t.frame();
    try expect(s.checked and t.frameRequested());
    try t.advance(1500);
    try expect(!t.frameRequested());
    try t.mouseDown(10, 76);
    try t.frame();
    try t.moveMouse(200, 76);
    try t.frame();
    try expect(s.value > 0.9);
    try t.mouseUp(200, 76);
    try t.frame();
    try t.click(260, 64);
    try t.frame();
    try eq(@as(usize, 1), s.tab);
    try t.keyDown(.down, .{});
    try t.frame();
    try eq(@as(usize, 2), s.tab);
    try t.ctx.platformEvent(.{ .pointer_down = .{ .at = .{ .x = 12, .y = 112 }, .button = .left } });
    try t.ctx.platformEvent(.{ .pointer_up = .{ .at = .{ .x = 12, .y = 112 }, .button = .left } });
    try t.ctx.platformEvent(.{ .text_input = "one\ntwo" });
    try t.ctx.platformEvent(.{ .key_down = .{ .code = 13, .scan = 0, .extended = false, .repeated = false, .alt = false, .ctrl = false, .shift = false } });
    try t.ctx.platformEvent(.{ .text_input = "\r" });
    try t.frame();
    try expect(s.submitted);
    try std.testing.expectEqualStrings("one two", s.editor.text());
    try t.moveMouse(10, 146);
    try t.frame();
    const without_tip = t.ctx.scene.items.items.len;
    try t.advance(501);
    try expect(t.ctx.scene.items.items.len > without_tip and !t.frameRequested());
    s.loading = true;
    try t.frame();
    try expect(t.frameRequested());
    t.ctx.scheduler.reduce_motion = true;
    try t.frame();
    try expect(!t.frameRequested());
}

const Nested = struct {
    open: bool = true,
    pop: bool = false,
    fn body(c: *C, _: Rect) !void {
        const s = state(Nested, c);
        _ = try w.button(c, 401, rect(22, 24, 50, 28), .{ .label = "One" });
        const anchor = rect(84, 24, 100, 28);
        if ((try w.button(c, 402, anchor, .{ .label = "Actions" })).clicked) s.pop = true;
        _ = try w.popover(c, 403, anchor, .{ .w = 130, .h = 86 }, &s.pop, actions);
    }
    fn actions(c: *C, r: Rect) !void {
        _ = try w.button(c, 404, rect(r.x + 4, r.y + 4, r.w - 8, 32), .{ .label = "Copy" });
        if ((try w.button(c, 405, rect(r.x + 4, r.y + 40, r.w - 8, 32), .{ .label = "Done" })).clicked) state(Nested, c).pop = false;
    }
    fn paint(c: *C, r: Rect) !void {
        _ = try w.glassModal(c, r, r.inset(.all(8)), .{ .id = 400, .open = &state(Nested, c).open, .content = body });
    }
};
test "popover restores its own opener inside a modal and accepts arrow and Enter navigation" {
    const t = try Tester.init(a, 260, 180, false);
    defer t.deinit();
    var s = Nested{};
    t.setView(Nested.paint, &s);
    try t.frame();
    try t.click(105, 40);
    try t.frame();
    try expect(s.pop and s.open);
    try eq(@as(?u64, 404), t.ctx.layout.focused);
    try t.keyDown(.down, .{});
    try t.frame();
    try eq(@as(?u64, 405), t.ctx.layout.focused);
    try t.keyDown(.enter, .{});
    try t.frame();
    try expect(!s.pop and s.open);
    try eq(@as(?u64, 402), t.ctx.layout.focused);
    try t.keyDown(.escape, .{});
    try t.frame();
    try expect(!s.open);
    t.setView(struct {
        fn paint(_: *C, _: Rect) void {}
    }.paint, null);
    try t.frame();
    try std.testing.expectError(error.GpuDisabled, t.readbackBGRA(a));
}

test "Floating toast stays above a modal and expires while workbench motion is suspended" {
    const Overlay = struct {
        open: bool = true,
        fn paint(c: *C, r: Rect) !void {
            const s = state(@This(), c);
            try c.scheduler.register(1, .workbench, true);
            _ = try w.glassModal(c, r, rect(8, 8, 280, 120), .{ .id = 77, .open = &s.open });
            try w.toastOverlay(c, r, &.{.{ .text = "Saved", .expires_at = 1 }});
        }
    };
    const t = try Tester.init(a, 320, 180, true);
    defer t.deinit();
    var s = Overlay{};
    t.setView(Overlay.paint, &s);
    try t.frame();
    try expect(t.ctx.root.children.items[t.ctx.root.children.items.len - 1].topmost);
    const modal_trap = t.ctx.layout.focus_trap orelse return error.MissingModalTrap;
    const active = try t.readbackBGRA(a);
    defer a.free(active);
    try expect(t.ctx.next_wake_at > t.ctx.now);
    try t.advance(1100);
    try t.frame();
    const expired = try t.readbackBGRA(a);
    defer a.free(expired);
    try expect(!std.mem.eql(u8, active, expired));
    try expect(!t.frameRequested());
    try expect(t.ctx.next_wake_at == 0);
    try eq(@as(?u64, modal_trap), t.ctx.layout.focus_trap);
}

const selection = @import("selection.zig");
const SelectionFixture = struct {
    painted: [2]usize = .{ 0, 0 },
    clicked: bool = false,
    fn hit(_: ?*const anyopaque, b: *const selection.Block, point: [2]f32) usize {
        // Two visual rows in the first block. "café" starts the second.
        return if (point[1] < b.rect.y + 12) @intFromFloat(@max(0, (point[0] - b.rect.x) / 10)) else 5;
    }
    fn rects(_: ?*const anyopaque, frame: std.mem.Allocator, b: *const selection.Block, range: [2]usize) std.mem.Allocator.Error![]const selection.Rect {
        const rows = try frame.alloc(selection.Rect, if (range[0] < 4 and range[1] > 4) 2 else 1);
        for (rows, 0..) |*row, i| row.* = .{ .x = b.rect.x, .y = b.rect.y + draw.number(i) * 12, .w = b.rect.w, .h = 12 };
        return rows;
    }
    fn paint(c: *C, _: Rect) !void {
        const fixture = state(SelectionFixture, c);
        const link = try c.control(3, rect(80, 0, 20, 12), true);
        fixture.clicked = fixture.clicked or link.clicked;
        try c.registerSelectable(1, rect(0, 0, 100, 24), "one café", .{ .hit = hit, .rects = rects });
        fixture.painted[0] = (try c.selection.rects(c.temp(), 1)).len;
        try c.paintSelectionFor(1, c.palette.highlight_bg);
        try c.registerSelectable(2, rect(0, 32, 60, 16), "second", .{});
        fixture.painted[1] = (try c.selection.rects(c.temp(), 2)).len;
        try c.paintSelectionFor(2, c.palette.highlight_bg);
        try c.region(4, rect(0, 60, 60, 20), true, .text);
    }
};

test "read-only selection routes cross-frame drags, UAX words, paragraphs and clipboard alongside links and editors" {
    const t = try Tester.init(a, 140, 100, true);
    defer t.deinit();
    var fixture = SelectionFixture{};
    t.setView(SelectionFixture.paint, &fixture);
    try t.frame();
    try t.mouseDown(10, 6);
    try t.moveMouse(30, 40);
    try t.frame();
    try t.mouseUp(30, 40);
    try expect(t.ctx.hasReadOnlySelection());
    try t.keyDown(.c, .{ .ctrl = true });
    try std.testing.expectEqualStrings("ne café\nsec", t.clipboard.items);
    try eq([2]usize{ 2, 1 }, fixture.painted);
    try expect(t.ctx.layout.setFocus(4));
    t.clipboard.clearRetainingCapacity();
    try t.keyDown(.c, .{ .ctrl = true });
    try eq(@as(usize, 0), t.clipboard.items.len);
    try t.click(20, 18);
    try t.advance(80);
    try t.click(20, 18);
    try t.keyDown(.c, .{ .ctrl = true });
    try std.testing.expectEqualStrings("café", t.clipboard.items);
    try t.advance(80);
    try t.click(20, 18);
    try t.keyDown(.c, .{ .ctrl = true });
    try std.testing.expectEqualStrings("one café", t.clipboard.items);
    const copy = (try t.ctx.selectedText(a)).?;
    defer a.free(copy);
    try std.testing.expectEqualStrings(t.clipboard.items, copy);
    try t.click(90, 6);
    try t.frame();
    try expect(fixture.clicked and !t.ctx.hasReadOnlySelection());
    try t.mouseDown(0, 40);
    try t.mouseUp(40, 40);
    try expect(t.ctx.hasReadOnlySelection());
    try t.click(130, 90);
    try expect(!t.ctx.hasReadOnlySelection());
}
const glass = @import("glass.zig");
const kubai = @import("kubai_motion.zig");
const palette_api = @import("theme.zig");

const Materials = struct {
    dock: bool = false,
    stripes: bool = false,
    fn paint(c: *C, view: Rect) !void {
        const s = state(Materials, c);
        try glass.paintThemeBackdrop(c, view, 0);
        if (s.stripes) {
            for (0..80) |i| try c.box(rect(draw.number(i) * 6, 0, 3, 240), 0, palette_api.hex(0));
        }
        for (std.enums.values(glass.IslandKind), 0..) |kind, i|
            try glass.paintIslandGlass(c, rect(8 + draw.number(i) * 118, 76, 110, 132), 14, kind);
        try glass.paintLiquidActivePill(c, rect(22, 145, 82, 34), 17, 1);
        if (s.dock) try glass.paintFloatingGlass(c, rect(12, 12, 452, 54), 20, true);
    }
};
test "atmosphere, all four shell materials and selection pills have distinct live coverage across all palettes" {
    const t = try Tester.init(a, 480, 220, true);
    defer t.deinit();
    var fixture = Materials{};
    t.setView(Materials.paint, &fixture);
    var hashes: [std.enums.values(palette_api.Preset).len * 2][3]u64 = undefined;
    var n: usize = 0;
    for (std.enums.values(palette_api.Preset)) |preset| for ([_]bool{ false, true }) |dark| {
        t.ctx.palette = palette_api.palette(preset, dark);
        try t.frame();
        try eq(@as(u32, 0), t.lastStats().blur_passes);
        const bytes = try t.readbackBGRA(a);
        defer a.free(bytes);
        for ([_]Rect{ rect(2, 4, 470, 62), rect(16, 86, 94, 52), rect(33, 148, 60, 24) }, 0..) |r, i| {
            const h = fingerprint(t, bytes, r).hash;
            for (hashes[0..n]) |prior| try expect(prior[i] != h);
            hashes[n][i] = h;
            const first = pixel(t, bytes, @intFromFloat(r.x), @intFromFloat(r.y));
            var variation: usize = 0;
            for (0..@as(usize, @intFromFloat(r.h))) |dy| for (0..@as(usize, @intFromFloat(r.w))) |dx| {
                if (!std.meta.eql(first, pixel(t, bytes, @as(usize, @intFromFloat(r.x)) + dx, @as(usize, @intFromFloat(r.y)) + dy))) variation += 1;
            };
            try expect(variation > 16);
        }
        t.ctx.palette.glass_level = 0;
        try t.frame();
        try eq(@as(u32, 0), t.lastStats().blur_passes);
        const solid = try t.readbackBGRA(a);
        defer a.free(solid);
        try eq(pixel(t, solid, 28, 100), pixel(t, solid, 80, 125));
        try eq(pixel(t, solid, 38, 154), pixel(t, solid, 83, 171));
        // Glass and solid can round to the same 8-bit value at one pixel (graphite
        // light does at 28,100), so compare coverage across the toolbar island.
        var samples: u32 = 0;
        var differs: u32 = 0;
        var y: usize = 80;
        while (y < 204) : (y += 4) {
            var x: usize = 12;
            while (x < 114) : (x += 4) {
                samples += 1;
                if (!std.meta.eql(pixel(t, solid, x, y), pixel(t, bytes, x, y))) differs += 1;
            }
        }
        try expect(differs * 2 > samples);
        n += 1;
    };
    t.ctx.palette = palette_api.palette(.nebula, true);
    t.ctx.wallpaper_visible = true;
    try t.frame();
    try expect(t.lastStats().blur_passes > 0);
    t.ctx.wallpaper_visible = false;
    fixture.stripes = true;
    fixture.dock = true;
    try t.frame();
    try expect(t.lastStats().blur_passes > 0);
    const blurred = try t.readbackBGRA(a);
    defer a.free(blurred);
    fixture.dock = false;
    try t.frame();
    const sharp = try t.readbackBGRA(a);
    defer a.free(sharp);
    const edge_blur = @abs(@as(i32, pixel(t, blurred, 240, 45)[0]) - pixel(t, blurred, 244, 45)[0]);
    const edge_sharp = @abs(@as(i32, pixel(t, sharp, 240, 45)[0]) - pixel(t, sharp, 244, 45)[0]);
    try expect(edge_sharp > 12 and edge_blur * 2 < edge_sharp);
}

test "dropdown and context menu hover reuse their Vulkan glass backdrop" {
    for ([_]bool{ false, true }) |context| {
        const t = try Tester.init(a, 260, 180, true);
        defer t.deinit();
        var s = MenuView{ .context = context, .open = true };
        t.setView(MenuView.paint, &s);
        try t.frame();
        try eq(draw.Mode.miss, t.mode);
        try expect(t.lastStats().blur_passes > 0);
        try t.frame();
        const before = try t.readbackBGRA(a);
        defer a.free(before);
        try t.moveMouse(40, 86);
        try t.frame();
        try eq(draw.Mode.hit, t.mode);
        try eq(@as(u32, 0), t.lastStats().blur_passes);
        const after = try t.readbackBGRA(a);
        defer a.free(after);
        try expect(fingerprint(t, before, rect(13, 75, 65, 19)).hash != fingerprint(t, after, rect(13, 75, 65, 19)).hash);
        t.ctx.palette.glass_level = 0;
        try t.frame();
        try eq(@as(u32, 0), t.lastStats().blur_passes);
    }
}

test "context menu Liquid Glass visibly transmits underlying backdrop color and respects glass_level" {
    const GlassBackdropView = struct {
        open: bool = true,
        backdrop_color: w.Color = .{ 0.05, 0.78, 0.92, 1.0 },
        fn paint(c: *C, r: Rect) !void {
            const s = state(@This(), c);
            try c.box(r, 0, s.backdrop_color);
            // High-contrast vertical stripe under the menu so refraction/translucency is unmistakable.
            try c.box(rect(20, 40, 120, 110), 0, s.backdrop_color);
            _ = try w.contextMenu(c, 901, rect(12, 8, 150, 28), &.{ "Rename", "Archive", "Delete" }, std.math.maxInt(usize), &s.open);
        }
    };
    for ([_]bool{ false, true }) |dark| {
        const t = try Tester.init(a, 240, 180, true);
        defer t.deinit();
        t.ctx.palette = @import("theme.zig").palette(.spring_missive, dark);
        var v = GlassBackdropView{ .backdrop_color = .{ 0.05, 0.80, 0.95, 1.0 } };
        t.setView(GlassBackdropView.paint, &v);
        try t.frame();
        const cyan = try t.readbackBGRA(a);
        defer a.free(cyan);

        v.backdrop_color = .{ 0.95, 0.12, 0.38, 1.0 };
        try t.frame();
        const magenta = try t.readbackBGRA(a);
        defer a.free(magenta);

        // Sample an interior menu pixel (away from text glyphs): red & blue channels must shift strongly!
        const p_cyan = pixel(t, cyan, 120, 82);
        const p_mag = pixel(t, magenta, 120, 82);
        const dr = @abs(@as(i32, p_mag[2]) - @as(i32, p_cyan[2]));
        const db = @abs(@as(i32, p_cyan[0]) - @as(i32, p_mag[0]));
        try expect(dr >= 28 and db >= 20);

        // At glass_level == 0 (solid mode), the backdrop must NOT bleed through.
        t.ctx.palette.glass_level = 0;
        v.backdrop_color = .{ 0.05, 0.80, 0.95, 1.0 };
        try t.frame();
        const solid_a = try t.readbackBGRA(a);
        defer a.free(solid_a);
        v.backdrop_color = .{ 0.95, 0.12, 0.38, 1.0 };
        try t.frame();
        const solid_b = try t.readbackBGRA(a);
        defer a.free(solid_b);
        try eq(pixel(t, solid_a, 120, 82), pixel(t, solid_b, 120, 82));
    }
}

fn motionTile(i: usize) Rect {
    return rect(6 + draw.number(i % 8) * 50, 6 + draw.number(i / 8) * 50, 40, 40);
}
const MotionIcons = struct {
    animate: bool = false,
    warm: bool = false,
    fn paint(c: *C, _: Rect) !void {
        const s = state(MotionIcons, c);
        const cols = kubai.resolveThemeColors(c.palette, .thinking);
        try c.scene.items.ensureUnusedCapacity(c.scene.a, 100);
        const scene_alloc = c.scene.a;
        const atlas_alloc = c.text.a;
        if (s.warm) {
            c.scene.a = std.testing.failing_allocator;
            c.text.a = std.testing.failing_allocator;
        }
        defer {
            c.scene.a = scene_alloc;
            c.text.a = atlas_alloc;
        }
        for (std.enums.values(kubai.Kind), 0..) |kind, i| try kubai.paintIcon(c, kind, motionTile(i), c.now, cols, 1, s.animate);
        for (c.scene.items.items) |it| try eq(@as(f32, 2), it.i.params[0]); // every part is an R8 mask
    }
};
test "all sixteen Kubai Line icons replay on Vulkan without warm allocations and freeze exactly under reduced motion" {
    const t = try Tester.init(a, 404, 104, true);
    defer t.deinit();
    var s = MotionIcons{};
    t.setView(MotionIcons.paint, &s);
    try t.frame();
    try expect(!t.frameRequested() and t.ctx.next_wake_at == 0);
    const still = try t.readbackBGRA(a);
    defer a.free(still);
    const cols = kubai.resolveThemeColors(t.ctx.palette, .thinking);
    for (std.enums.values(kubai.Kind), 0..) |kind, i| {
        const tile_rect = motionTile(i);
        try expect(fingerprint(t, still, tile_rect).coverage > 60);
        if (kind != .loader) try expect(countInk(t, still, tile_rect, cols.secondary) > 1);
        if (kind != .list_checks) try expect(countInk(t, still, tile_rect, cols.primary) > 1);
    }
    s.animate = true;
    s.warm = true;
    try t.advance(120);
    try expect(t.frameRequested() and t.ctx.next_wake_at == 0);
    const start = try t.readbackBGRA(a);
    defer a.free(start);
    const version = t.ctx.text.version;
    try t.advance(410);
    const moved = try t.readbackBGRA(a);
    defer a.free(moved);
    for (0..std.enums.values(kubai.Kind).len) |i| {
        try expect(fingerprint(t, start, motionTile(i)).hash != fingerprint(t, moved, motionTile(i)).hash);
    }
    t.ctx.scheduler.reduce_motion = true;
    try t.advance(1000);
    try expect(!t.frameRequested());
    try expect(t.ctx.next_wake_at == 0);
    const reduced = try t.readbackBGRA(a);
    defer a.free(reduced);
    try std.testing.expectEqualSlices(u8, still, reduced);
    try t.advance(1000);
    try eq(draw.Mode.unchanged, t.mode);
    try eq(version, t.ctx.text.version);
    t.ctx.scheduler.reduce_motion = false;
    s.animate = false;
    try t.advance(1000);
    try eq(draw.Mode.unchanged, t.mode);
    try expect(!t.frameRequested() and t.ctx.next_wake_at == 0);
    const mapping = [_]kubai.Kind{ .brain, .terminal, .radar, .pencil_line, .flask, .globe, .hurricane, .bell_ring, .hourglass, .hourglass, .circle_check, .circle_alert, .circle_pause, .sparkles };
    for (std.enums.values(kubai.Phase), mapping) |phase, kind| try eq(kind, kubai.kindForPhase(phase));
    for (std.enums.values(palette_api.Preset)) |preset| for ([_]bool{ false, true }) |dark| {
        const p = palette_api.palette(preset, dark);
        try eq(p.success, kubai.resolveThemeColors(p, .done).primary);
        try eq(p.fail_accent, kubai.resolveThemeColors(p, .error_state).secondary);
        try eq(p.text_subtle, kubai.resolveThemeColors(p, .interrupted).primary);
        try eq(p.wait_accent, kubai.resolveThemeColors(p, .confirm).primary);
        t.ctx.palette = p;
        try t.frame();
        try eq(version, t.ctx.text.version);
    };
}
fn gauges(c: *C, _: Rect) !void {
    for ([_]f32{ 0, 50, 100 }, 0..) |pct, i| try kubai.paintArcGauge(c, rect(draw.number(i) * 96 + 8, 8, 80, 80), 6, pct, palette_api.hex(0x21cb98), palette_api.hex(0x5a5569));
}
test "cockpit gauges leave the bottom quadrant open and place the fill and luminous endpoint at 0, 50 and 100 percent" {
    const t = try Tester.init(a, 288, 96, true);
    defer t.deinit();
    t.setView(gauges, null);
    try t.frame();
    const bytes = try t.readbackBGRA(a);
    defer a.free(bytes);
    const fg = palette_api.hex(0x21cb98);
    const track = palette_api.hex(0x5a5569);
    for (0..3) |i| {
        const x = i * 96;
        try expect(nearColor(pixel(t, bytes, x + 48, 83), t.ctx.palette.canvas));
        try expect(nearColor(pixel(t, bytes, x + 48, 48), t.ctx.palette.canvas));
        try expect(nearColor(pixel(t, bytes, x + 12, 48), if (i == 0) track else fg));
        try expect(nearColor(pixel(t, bytes, x + 83, 48), if (i == 2) fg else track));
    }
    try expect(nearColor(pixel(t, bytes, 23, 73), fg)); // start dot
    const half = pixel(t, bytes, 144, 12);
    const full = pixel(t, bytes, 265, 73);
    try expect(half[2] > 200 and full[2] > 200);
    // Sample the halo just outside the 3 DIP stroke, under the leading core.
    const halo = pixel(t, bytes, 144, 8);
    try expect(halo[1] > pixel(t, bytes, 144, 5)[1] and halo[1] < half[1]);
    try expect(!t.frameRequested());
}

const EffortPanel = struct {
    external: w.EffortSliderState = .{},
    index: usize = 1,
    compact: bool = false,
    disabled: bool = false,
    rt: []const u8 = "codex",
    changed: bool = false,
    const levels = &[_][]const u8{ "low", "medium", "high", "xhigh", "max", "ultra" };
    const labels = &[_][]const u8{ "低", "中", "高", "极高", "最大", "极致" };
    fn paint(c: *C, _: Rect) !void {
        const s = state(EffortPanel, c);
        const result = try w.effortSliderControl(c, 280, rect(12, 10, 320, w.effortControlHeight(true)), .{
            .levels = levels,
            .labels = labels,
            .current_index = s.index,
            .runtime = s.rt,
            .state = &s.external,
            .title = "思考深度",
            .description = "调整模型的思考深度",
            .compact = s.compact,
            .disabled = s.disabled,
        });
        s.index = result.index;
        s.changed = result.changed;
        _ = try w.tactileEffortSlider(c, 281, rect(12, 124, 320, 26), .{ .levels = levels, .current_index = s.index, .runtime = s.rt, .compact = true });
    }
};
test "tactile effort control routes continuous drags, direct tick clicks and keys and settles its Ultra spectrum" {
    const t = try Tester.init(a, 348, 158, true);
    defer t.deinit();
    var s = EffortPanel{};
    t.setView(EffortPanel.paint, &s);
    try t.frame();
    try expect(!t.frameRequested());
    const low = try t.readbackBGRA(a);
    defer a.free(low);
    try t.mouseDown(83, 52);
    try t.moveMouse(107, 52);
    try t.advance(16);
    try eq(@as(usize, 1), s.index);
    const p1 = s.external.position.value;
    try t.moveMouse(112, 52);
    try t.advance(16);
    try eq(@as(usize, 1), s.index);
    try expect(s.external.position.value > p1 and s.external.position.value < 0.30);
    try t.moveMouse(380, 70); // captured past the right edge
    try t.advance(16);
    try eq(@as(usize, 5), s.index);
    try expect(s.changed and t.frameRequested());
    try t.mouseUp(380, 70);
    try t.advance(2200);
    try expect(!t.frameRequested());
    const ultra = try t.readbackBGRA(a);
    defer a.free(ultra);
    try expect(!std.meta.eql(pixel(t, low, 39, 50), pixel(t, ultra, 39, 50)));
    try expect(!std.meta.eql(pixel(t, low, 260, 52), pixel(t, ultra, 260, 52)));
    try t.keyDown(.left, .{});
    try t.advance(16);
    try eq(@as(usize, 4), s.index);
    try t.keyDown(.right, .{});
    try t.advance(16);
    try eq(@as(usize, 5), s.index);
    t.ctx.scheduler.reduce_motion = true;
    try eq(@as(?u64, w.childId(280, 2)), t.hitIdAt(130, 81));
    try t.click(130, 81);
    try t.frame();
    try eq(@as(usize, 2), s.index);
    try expect(s.changed and !t.frameRequested());
    try t.moveMouse(180, 52);
    try t.frame();
    try expect(!t.frameRequested());
    s.disabled = true;
    try t.click(310, 81);
    try t.frame();
    try eq(@as(usize, 2), s.index);
    try expect(!s.changed);
    s.disabled = false;
    s.compact = true;
    s.index = 5;
    var marks: [5]u64 = undefined;
    for ([_][]const u8{ "codex", "claude", "agy", "pi", "dim" }, 0..) |rt, j| {
        s.rt = rt;
        try t.frame();
        try expect(!t.frameRequested());
        const brand_pixels = try t.readbackBGRA(a);
        defer a.free(brand_pixels);
        const mark = fingerprint(t, brand_pixels, rect(17, 46, 12, 12));
        try expect(mark.coverage > 20);
        for (marks[0..j]) |prior| try expect(mark.hash != prior);
        marks[j] = mark.hash;
    }
    try eq(@as(f32, 24), w.effortControlHeight(true) - w.effortControlHeight(false));
    try t.moveMouse(342, 154);
    try t.frame();
    t.ctx.scheduler.reduce_motion = false;
    try t.advance(16);
    try expect(!t.frameRequested());
    try t.advance(2000);
    try eq(draw.Mode.unchanged, t.mode);
}
test "kit overlay placement, system appearance and FireFly Markdown tokens" {
    const r = w.placePopover(rect(10, 20, 240, 180), rect(220, 176, 26, 20), 100, 60);
    try expect(r.bottom() <= 176 and r.right() <= 250 and r.x >= 10 and r.y >= 20);
    const theme = @import("theme.zig");
    const light = theme.palette(.spring_missive, false);
    try eq(theme.hex(0x117A6D), light.inline_code_fg);
    try eq(theme.rgba(36, 179, 162, 0.095), light.inline_code_bg);
    try eq(theme.rgba(36, 179, 162, 0.22), light.inline_code_border);
    try eq(theme.rgba(36, 179, 162, 0.065), light.trace_bar_bg);
    try eq(theme.rgba(36, 179, 162, 0.16), light.trace_bar_border);
    const dark = theme.palette(.spring_missive, true);
    try eq(theme.hex(0x84C6BD), dark.inline_code_fg);
    try eq(theme.rgba(79, 226, 205, 0.11), dark.inline_code_bg);
    try eq(theme.rgba(79, 226, 205, 0.22), dark.inline_code_border);
    try eq(theme.rgba(74, 194, 178, 0.08), dark.trace_bar_bg);
    try eq(theme.rgba(74, 194, 178, 0.16), dark.trace_bar_border);
    if (@import("builtin").os.tag == .windows) {
        const native = @import("platform");
        const settings = @import("kit_appearance").detect();
        try eq(settings.dark, native.systemPrefersDark());
    }
}
test "text input caret blinks on 530ms wake cadence, resets on typing, and centers CJK placeholders" {
    const SingleLineView = struct {
        editor: core.editor_core.EditorCore,
        fn paint(c: *C, _: Rect) !void {
            const s = state(@This(), c);
            _ = try w.textInput(c, 92, rect(10, 10, 240, 30), &s.editor, .{
                .placeholder = "搜索模型或供应商",
                .font = .{ .px = 13 },
            });
        }
    };
    const t = try Tester.init(a, 280, 60, false);
    defer t.deinit();
    var s = SingleLineView{ .editor = try .init(a, .{ .multiline = false }) };
    defer s.editor.deinit();
    t.setView(SingleLineView.paint, &s);
    try t.frame();
    try t.click(24, 25);
    try t.frame();

    // Focused at t=0: caret visible, vertically centered in [10..40] (center = 25), wake scheduled in ~530ms.
    const cr = t.ctx.caret_screen_rect.?;
    const caret_center_y = cr[1] + cr[3] / 2;
    try expect(@abs(caret_center_y - 25) <= 1.0);
    try expect(!t.frameRequested() and t.ctx.next_wake_at > t.ctx.now);
    const hasAccentCaret = struct {
        fn check(ctx: *const C, want: draw.Rect) bool {
            for (ctx.scene.items.items) |it| {
                if (std.meta.eql(it.i.rect, want) and std.meta.eql(it.i.color, ctx.palette.accent)) return true;
            }
            return false;
        }
    }.check;
    try expect(hasAccentCaret(t.ctx, cr));

    // Advance 550ms into blink-off phase: caret box hidden, IME caret_screen_rect still reported, next wake armed.
    try t.advance(550);
    try expect(t.ctx.caret_screen_rect != null);
    try expect(!hasAccentCaret(t.ctx, t.ctx.caret_screen_rect.?));
    try expect(!t.frameRequested() and t.ctx.next_wake_at > t.ctx.now);

    // Typing during blink-off phase immediately resets caret to visible.
    try t.textInput("a");
    try t.frame();
    try expect(hasAccentCaret(t.ctx, t.ctx.caret_screen_rect.?));

    // Advance 550ms -> off again; advance another 530ms -> lit again.
    try t.advance(550);
    try expect(!hasAccentCaret(t.ctx, t.ctx.caret_screen_rect.?));
    try t.advance(530);
    try expect(hasAccentCaret(t.ctx, t.ctx.caret_screen_rect.?));
}

test "discrete wheel scrolls 120 DIP immediately on wake while trackpad stays 1:1 and failing clipboard paste never freezes" {
    const t = try Tester.init(a, 240, 240, false);
    defer t.deinit();
    var lv = ListView{ .list = .init(a) };
    defer lv.list.deinit();
    lv.list.setEstimatedHeight(20);
    t.setView(ListView.paint, &lv);
    try t.frame();

    // Discrete mouse wheel notch (precise=false) maps to 120 DIP and moves on Frame 1 even when dt == 0.
    try t.ctx.platformEvent(.{ .scroll = .{ .at = .{ .x = 50, .y = 50 }, .dx = 0, .dy = -1, .precise = false } });
    try t.frame();
    try eq(@as(f64, 120), lv.list.target_y);
    try expect(lv.list.scroll_y > 0 and lv.list.scroll_y < 120);
    try expect(t.frameRequested());
    for (0..120) |_| if (t.frameRequested()) try t.advance(16);
    try eq(@as(f64, 120), lv.list.scroll_y);

    // Precise trackpad delta keeps 40x (1:1 macOS contract) and applies immediately.
    try t.ctx.platformEvent(.{ .scroll = .{ .at = .{ .x = 50, .y = 50 }, .dx = 0, .dy = -0.5, .precise = true } });
    try t.frame();
    try eq(@as(f64, 140), lv.list.scroll_y);

    // Failing clipboard read (e.g. non-text/locked Windows clipboard) never fails paint and reports pasted_empty.
    const FailingClipboard = struct {
        fn read(_: *anyopaque, _: std.mem.Allocator) ![]u8 {
            return error.Clipboard;
        }
        fn write(_: *anyopaque, _: []const u8) !void {
            return error.Clipboard;
        }
    };
    const PasteView = struct {
        editor: core.editor_core.EditorCore,
        pasted_empty: bool = false,
        fn paint(c: *C, r: Rect) !void {
            const s = state(@This(), c);
            const res = try w.textArea(c, 95, r, &s.editor, .{});
            s.pasted_empty = res.pasted_empty;
        }
    };
    var pv = PasteView{ .editor = try .init(a, .{}) };
    defer pv.editor.deinit();
    var dummy: u8 = 0;
    t.ctx.clipboard = .{ .context = &dummy, .read = FailingClipboard.read, .write = FailingClipboard.write };
    t.setView(PasteView.paint, &pv);
    try t.frame();
    try t.click(20, 20);
    try t.frame();
    try t.keyDown(.v, .{ .ctrl = true });
    try t.frame();
    try expect(pv.pasted_empty);
    try eq(@as(usize, 0), t.ctx.events.items.len);
}

test "editor baseline and caret stay pixel-locked across empty, ASCII, CJK, and IME preedit" {
    const t = try Tester.init(a, 420, 180, false);
    defer t.deinit();
    const View = struct {
        editor: core.editor_core.EditorCore,
        multi: bool = true,
        fn paint(c: *C, r: Rect) !void {
            const s = state(@This(), c);
            if (s.multi) {
                _ = try w.textArea(c, 98, r, &s.editor, .{ .placeholder = "想问什么都可以…", .borderless = true, .auto_grow_lines = 8 });
            } else {
                _ = try w.textInput(c, 99, rect(10, 10, 300, 32), &s.editor, .{ .placeholder = "搜索…", .font = .{ .px = 13 } });
            }
        }
    };
    var v = View{ .editor = try .init(a, .{}) };
    defer v.editor.deinit();
    t.setView(View.paint, &v);
    for ([_]bool{ true, false }) |multi| {
        v.multi = multi;
        try v.editor.setText("");
        try t.frame();
        try t.click(24, 24);
        try t.frame();
        const empty_caret = t.ctx.caret_screen_rect.?;

        try t.textInput("abc");
        try t.frame();
        const ascii_caret = t.ctx.caret_screen_rect.?;
        try eq(empty_caret[1], ascii_caret[1]);
        try eq(empty_caret[3], ascii_caret[3]);

        try t.imeUpdate("nihao", 5);
        try t.frame();
        const pre_caret = t.ctx.caret_screen_rect.?;
        try eq(empty_caret[1], pre_caret[1]);
        try eq(empty_caret[3], pre_caret[3]);

        try t.imeCommit("你好");
        try t.frame();
        const cjk_caret = t.ctx.caret_screen_rect.?;
        try eq(empty_caret[1], cjk_caret[1]);
        try eq(empty_caret[3], cjk_caret[3]);
    }
}

test "editor inline tokens render compact blue icon+label with atomic caret, backspace undo, double-click, and IME" {
    const t = try Tester.init(a, 520, 120, false);
    defer t.deinit();
    const theme = @import("theme.zig");
    const blue = theme.hex(0x235AD1);
    const marker = "【会话 · 将客户端侧改为 Rust · 28f46b9b4d8f76a2a4950f2c】";
    const TokenView = struct {
        editor: core.editor_core.EditorCore,
        measured_lines: usize = 0,
        fn extract(c: *C, source: []const u8) ![]const w.InlineToken {
            const at = std.mem.indexOf(u8, source, marker) orelse return &.{};
            const list = try c.temp().alloc(w.InlineToken, 1);
            list[0] = .{
                .start = at,
                .end = at + marker.len,
                .label = "将客户端侧改为 Rust",
                .icon = .message_circle,
                .color = @import("theme.zig").hex(0x235AD1),
                .payload = "28f46b9b4d8f76a2a4950f2c",
            };
            return list;
        }
        fn paint(c: *C, r: Rect) !void {
            const s = state(@This(), c);
            const opts = w.EditorOptions{
                .borderless = true,
                .font = .{ .px = 14 },
                .auto_grow_lines = 4,
                .inline_tokens = extract,
            };
            s.measured_lines = w.measureEditor(c, &s.editor, opts, r.w - 16).lines;
            _ = try w.textArea(c, 102, r, &s.editor, opts);
        }
    };
    var v = TokenView{ .editor = try .init(a, .{}) };
    defer v.editor.deinit();
    const raw = "继续 " ++ marker ++ " 问题";
    try v.editor.setText(raw);
    v.editor.setSelection("继续 ".len + marker.len, "继续 ".len + marker.len);
    t.setView(TokenView.paint, &v);
    try t.frame();

    // Compact display fits cleanly on 1 line and emits both blue text glyphs and the speech-bubble icon.
    try eq(@as(usize, 1), v.measured_lines);
    var blue_items: usize = 0;
    for (t.ctx.scene.items.items) |it| {
        if (@abs(it.i.color[0] - blue[0]) < 0.03 and @abs(it.i.color[2] - blue[2]) < 0.03 and it.i.color[3] > 0.5) {
            blue_items += 1;
        }
    }
    try expect(blue_items >= 10); // speech-bubble icon + "将客户端侧改为 Rust" glyphs

    // Focus the editor cleanly at the end of the token.
    _ = t.ctx.layout.setFocus(102);
    v.editor.setSelection("继续 ".len + marker.len, "继续 ".len + marker.len);
    try t.frame();
    const after_caret = t.ctx.caret_screen_rect.?;

    // Single Left arrow jumps over the entire marker atomically.
    try t.keyDown(.left, .{});
    try t.frame();
    try eq("继续 ".len, v.editor.caret);
    const before_caret = t.ctx.caret_screen_rect.?;
    try expect(after_caret[0] > before_caret[0] + 80);

    // Single Right arrow jumps back over the entire marker atomically.
    try t.keyDown(.right, .{});
    try t.frame();
    try eq("继续 ".len + marker.len, v.editor.caret);

    // Shift+Left selects the entire marker in one step.
    try t.keyDown(.left, .{ .shift = true });
    try t.frame();
    try eq("继续 ".len, v.editor.selectionRange().start);
    try eq("继续 ".len + marker.len, v.editor.selectionRange().end);

    // Collapse to end, then single Backspace deletes the entire marker, and Cmd/Ctrl+Z restores it.
    v.editor.setSelection("继续 ".len + marker.len, "继续 ".len + marker.len);
    try t.keyDown(.backspace, .{});
    try t.frame();
    try std.testing.expectEqualStrings("继续  问题", v.editor.text());
    try t.keyDown(.z, .{ .ctrl = true });
    try t.frame();
    try std.testing.expectEqualStrings(raw, v.editor.text());

    // Double-click in the middle of the rendered token selects the entire marker.
    const mid_x = (before_caret[0] + after_caret[0]) * 0.5 / t.ctx.scale;
    const mid_y = (before_caret[1] + before_caret[3] * 0.5) / t.ctx.scale;
    try t.click(mid_x, mid_y);
    try t.frame();
    try t.advance(50);
    try t.click(mid_x, mid_y);
    try t.frame();
    try eq("继续 ".len, v.editor.selectionRange().start);
    try eq("继续 ".len + marker.len, v.editor.selectionRange().end);

    // IME preedit directly before the token keeps the token intact and visible.
    v.editor.setSelection("继续 ".len, "继续 ".len);
    try t.imeUpdate("kan", 3);
    try t.frame();
    try expect(t.ctx.preedit_underlines >= 1);
    try t.imeCommit("看");
    try t.frame();
    try std.testing.expectEqualStrings("继续 看" ++ marker ++ " 问题", v.editor.text());
}
