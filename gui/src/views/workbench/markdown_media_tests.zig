const std = @import("std");
const b = @import("mod.zig");
const mermaid = @import("mermaid_view.zig");
const markdown = @import("markdown_view.zig");
const media = @import("image_lightbox.zig");
const T = std.testing;
const Tester = b.ui.tester.Tester;
const a = T.allocator;
const rect = b.rect;

const flow_source = "flowchart LR\nA[Build] -->|yes| B{Deploy}";
const sequence_source = "sequenceDiagram\nparticipant A as Client\nparticipant B as Server\nA->>B: Request\nB-->>A: Reply";

fn inkCount(t: *Tester, px: []const u8, r: b.R, ink: b.w.Color, tolerance: f32) usize {
    const bounds = r.intersect(t.ctx.viewport);
    var count: usize = 0;
    for (@as(usize, @intFromFloat(bounds.y))..@as(usize, @intFromFloat(bounds.bottom()))) |y| {
        for (@as(usize, @intFromFloat(bounds.x))..@as(usize, @intFromFloat(bounds.right()))) |x| {
            const p = px[(y * t.width + x) * 4 ..][0..4];
            for (0..3) |k| {
                if (@abs(b.num(p[2 - k]) - ink[k] * 255) > tolerance) break;
            } else count += 1;
        }
    }
    return count;
}
fn adapter(t: *Tester) !void {
    const stats = t.lastStats();
    const name = std.mem.sliceTo(&stats.adapter_name, 0);
    try T.expect(name.len > 0);
    try T.expect(stats.draw_calls > 0);
    std.debug.print("  {s}, {d} Vulkan draws\n", .{ name, stats.draw_calls });
}
fn diagramFrame(c: *b.C, _: b.R) !void {
    const flow = rect(16, 12, 440, 0);
    const seq = rect(16, 192, 440, 0);
    for ([_][]const u8{ flow_source, sequence_source }, [_]b.R{ flow, seq }) |src, r| {
        const measured = (try mermaid.paint(c, src, r, false)).?;
        try T.expectEqual(measured, (try mermaid.paint(c, src, r, true)).?);
    }
    const before = c.scene.items.items.len;
    for ([_][]const u8{ "pie\n42", "flowchart LR\nA[Start", "graph TB\nA -->", "sequenceDiagram\nA-->>B:", "graph TD\nsubgraph X\nA(B)", "flowchart TD\nA -.->|pending" }) |bad| {
        try T.expect((try mermaid.paint(c, bad, flow, true)) == null);
    }
    try T.expectEqual(before, c.scene.items.items.len);
    for ([_][]const u8{ "LR", "RL", "TD", "TB", "BT" }) |dir| {
        const src = try std.fmt.allocPrint(c.temp(), "graph {s}; subgraph Core; A[\"Label (Info)\"] -- next --> B(Soft); B --- C([Done]); end; C -.-> D((Loop)); D ==> E{{Ready}}; E --> A", .{dir});
        try T.expect((try mermaid.paint(c, src, rect(0, 0, 140, 0), false)).? > 0);
    }
}
test "Mermaid flow and sequence paint nodes, message shafts and directional arrows on Vulkan" {
    const t = try Tester.init(a, 480, 400, true);
    defer t.deinit();
    t.ctx.palette = b.ui.theme.palette(.graphite, true);
    t.setView(diagramFrame, null);
    try t.frame();
    try adapter(t);
    const px = try t.readbackBGRA(a);
    defer a.free(px);
    const p = t.ctx.palette;
    try T.expect(inkCount(t, px, rect(35, 24, 400, 120), p.surface_raised, 1) > 1000);
    try T.expect(inkCount(t, px, rect(35, 24, 400, 120), p.wait_accent, 10) > 20);
    try T.expect(inkCount(t, px, rect(35, 24, 400, 120), p.icon_muted, 36) > 6);
    try T.expect(inkCount(t, px, rect(35, 196, 400, 56), p.surface_raised, 1) > 1000);
    try T.expect(inkCount(t, px, rect(60, 273, 350, 8), p.icon_muted, 36) > 45);
    try T.expect(inkCount(t, px, rect(60, 327, 350, 8), p.icon_muted, 36) > 20);
}

fn region(t: *Tester, id: u64) !b.R {
    for (t.ctx.layout.regions.items) |h| if (h.id == id) return h.rect.intersect(h.clip);
    return error.MissingControl;
}
fn click(t: *Tester, id: u64) !void {
    const r = try region(t, id);
    const x = r.x + r.w / 2;
    const y = r.y + r.h / 2;
    try T.expectEqual(id, t.hitIdAt(x, y).?);
    try t.click(x, y);
    try t.frame();
}
fn cropHash(t: *Tester, r: b.R) !u64 {
    const pixels = try t.readbackBGRA(a);
    defer a.free(pixels);
    var h = std.hash.Wyhash.init(0);
    for (@as(usize, @intFromFloat(r.y))..@as(usize, @intFromFloat(r.bottom()))) |y| {
        const row = pixels[4 * y * t.width ..];
        h.update(row[@as(usize, @intFromFloat(r.x)) * 4 .. @as(usize, @intFromFloat(r.right())) * 4]);
    }
    return h.final();
}
const md_key = b.id("media.markdown.test");
const Link = "file:///C:/project/main.go#L10-L20";
const markdown_src =
    "> [!NOTE]\n> A note\n\n> [!WARNING]\n> A warning\n\n> [!CAUTION]\n> Check this first.\n\n" ++
    "See [main.go](" ++ Link ++ ") first.\n\n| File | State |\n| :--- | ---: |\n| [main.go](src/main.go#L2) | Ready |\n| image.png | Available |\n\n" ++
    "\x60\x60\x60go\nfunc main() {}\n\x60\x60\x60\n\n\x60\x60\x60mermaid\n" ++ flow_source ++ "\n\x60\x60\x60";
const MarkdownFixture = struct {
    work: b.WorkbenchState,
    store: b.Store,
    doc: b.rich.markdown.Document,
    state: markdown.MarkdownState = .{ .wake_at = wake },
    actions: []const b.WorkbenchAction = &.{},
    height: f32 = 0,
    scheduled: usize = 0,
    deadline: f64 = 0,
    width: f32 = 510,
    fn wake(c: *b.C, deadline: f64) void {
        const self: *MarkdownFixture = @ptrCast(@alignCast(c.user_data.?));
        self.scheduled += 1;
        self.deadline = deadline;
    }
    fn draw(c: *b.C, _: b.R) !void {
        const self: *MarkdownFixture = @ptrCast(@alignCast(c.user_data.?));
        var frame = b.Frame{ .c = c, .s = &self.work, .store = &self.store, .snap = .{} };
        const area = rect(12, 8, self.width, 0);
        const measure = try markdown.paintWithState(&frame, md_key, &self.doc, rect(137.375, -251.125, area.w, 0), false, &self.state);
        try T.expectEqual(@as(usize, 0), frame.actions.items.len);
        self.height = try markdown.paintWithState(&frame, md_key, &self.doc, area, true, &self.state);
        try T.expectEqual(measure, self.height);
        self.actions = frame.actions.items;
    }
    fn block(self: *MarkdownFixture, kind: b.rich.markdown.BlockKind, last: bool) u64 {
        var idx: usize = 0;
        for (self.doc.blocks, 0..) |v, i| if (v.kind == kind) {
            idx = i;
            if (!last) break;
        };
        return b.w.childId(md_key, idx);
    }
};

test "Markdown cards, file controls, localized copy deadline, and Mermaid modes preserve exact measured heights" {
    var f = MarkdownFixture{ .work = try b.WorkbenchState.init(a), .store = try b.Store.init(a, "test"), .doc = try b.rich.markdown.parse(a, markdown_src) };
    defer f.doc.deinit();
    defer f.work.deinit();
    defer f.store.deinit();
    defer f.state.deinit(a);
    const t = try Tester.init(a, 550, 850, true);
    defer t.deinit();
    t.ctx.palette = b.ui.theme.palette(.graphite, true);
    t.setView(MarkdownFixture.draw, &f);
    f.work.language = .en;
    try t.frame();
    try adapter(t);
    const pixels = try t.readbackBGRA(a);
    defer a.free(pixels);
    const pal = t.ctx.palette;
    for ([_]b.w.Color{ pal.info, pal.wait_accent, pal.fail_accent }) |ink|
        try T.expect(inkCount(t, pixels, rect(12, 8, 5, 225), ink, 5) > 75);
    const header_y: f32 = table_y: {
        for (t.ctx.scene.items.items) |it| if (std.meta.eql(it.i.color, pal.surface_raised) and it.i.rect[2] == f.width and it.i.rect[3] == 32) break :table_y it.i.rect[1];
        return error.TableHeaderMissing;
    };
    try T.expect(inkCount(t, pixels, rect(20, header_y, 490, 30), pal.surface_raised, 1) > 10000);
    try T.expect((try cropHash(t, rect(20, header_y + 34, 490, 24))) != (try cropHash(t, rect(20, header_y + 66, 490, 24))));
    for (f.doc.spans, 0..) |span, i| {
        const url = span.url orelse continue;
        const dest = f.doc.text(url);
        const key = f.block(if (b.same(dest, Link)) .paragraph else .table, false);
        const id = b.w.childId(b.w.childId(key, i), 0);
        const pill = try region(t, id);
        try T.expect(pill.w >= 50 and pill.w < 100);
        try T.expect(b.num(inkCount(t, pixels, rect(pill.x + 4, pill.y + 2, 14, pill.h - 4), pal.surface_raised, 1)) < 14 * (pill.h - 4) - 8);
        try click(t, id);
        try T.expectEqual(@as(usize, 1), f.actions.len);
        try T.expectEqualStrings(dest, f.actions[0].open_link);
    }
    const code = f.block(.code_block, false);
    const copy_id = b.w.childId(code, b.id("copy"));
    const cp = try region(t, copy_id);
    try t.moveMouse(cp.x + cp.w / 2, cp.y + cp.h / 2);
    try t.frame();
    const normal = try cropHash(t, cp);
    try click(t, copy_id);
    try T.expectEqualStrings("func main() {}\n", f.actions[0].copy_text);
    const copied = try cropHash(t, cp);
    try T.expect(normal != copied);
    try T.expectEqual(1, f.scheduled);
    try T.expectEqual(1.6, f.deadline);
    try t.advance(1599);
    try T.expectEqual(copied, try cropHash(t, cp));
    try T.expect(!t.frameRequested());
    try t.advance(2);
    try T.expectEqual(normal, try cropHash(t, cp));
    try T.expect(!t.frameRequested() and f.scheduled == 1);
    const diagram = f.block(.code_block, true);
    const diagram_height = f.height;
    try click(t, b.w.childId(diagram, b.id("source")));
    try T.expect(f.state.source_blocks.contains(diagram) and f.height != diagram_height);
    try click(t, b.w.childId(diagram, b.id("diagram")));
    try T.expect(!f.state.source_blocks.contains(diagram));
    try T.expectEqual(diagram_height, f.height);
    f.work.language = .zh_CN;
    try t.frame();
    try T.expect(normal != try cropHash(t, cp));
    for ([_]f32{ 260, 148, 384 }) |width| {
        f.width = width;
        try t.frame();
    }
    t.scale = 1.5;
    try t.frame();
}

fn pngChunk(w: *std.Io.Writer, kind: *const [4]u8, data: []const u8) !void {
    try w.writeInt(u32, @intCast(data.len), .big);
    try w.writeAll(kind);
    try w.writeAll(data);
    var crc = std.hash.Crc32.init();
    crc.update(kind);
    crc.update(data);
    try w.writeInt(u32, crc.final(), .big);
}
fn attachmentPng(out: []u8) ![]const u8 {
    // Indexed 2304 x 160, red and blue halves. One stored DEFLATE block.
    var pixels: [289 * 160]u8 = undefined;
    for (0..160) |y| {
        const row = pixels[y * 289 ..][0..289];
        @memset(row[0..145], 0);
        @memset(row[145..], 255);
    }
    var data: [pixels.len + 11]u8 = undefined;
    var z = std.Io.Writer.fixed(&data);
    try z.writeAll(&.{ 0x78, 0x01, 0x01 });
    try z.writeInt(u16, pixels.len, .little);
    try z.writeInt(u16, ~@as(u16, pixels.len), .little);
    try z.writeAll(&pixels);
    try z.writeInt(u32, std.hash.Adler32.hash(&pixels), .big);
    var w = std.Io.Writer.fixed(out);
    try w.writeAll("\x89PNG\r\n\x1a\n");
    try pngChunk(&w, "IHDR", &.{ 0, 0, 9, 0, 0, 0, 0, 160, 1, 3, 0, 0, 0 });
    try pngChunk(&w, "PLTE", &.{ 255, 0, 0, 0, 0, 255 });
    try pngChunk(&w, "IDAT", z.buffered());
    try pngChunk(&w, "IEND", &.{});
    return w.buffered();
}
const MediaFixture = struct {
    cache: media.ImageCache,
    lb: media.LightboxState = .{},
    path: []const u8,
    fn draw(c: *b.C, viewport: b.R) !void {
        const self: *MediaFixture = @ptrCast(@alignCast(c.user_data.?));
        if (try media.paintThumbnail(c, &self.cache, b.id("photo"), rect(16, 24, 130, 92), self.path, "Photo")) self.lb.openImage(self.path, "Photo");
        try T.expect(!try media.paintThumbnail(c, &self.cache, b.id("missing"), rect(164, 24, 84, 92), "missing.png", "Missing"));
        try media.paintLightbox(c, &self.cache, &self.lb, viewport);
    }
};

test "local PNG uploads both resolutions, modal zoom, pan and dismissal release the Vulkan textures" {
    var tmp = T.tmpDir(.{});
    defer tmp.cleanup();
    var bytes: [47000]u8 = undefined;
    try tmp.dir.writeFile(T.io, .{ .sub_path = "colors.png", .data = try attachmentPng(&bytes) });
    const path = try tmp.dir.realPathFileAlloc(T.io, "colors.png", a);
    defer a.free(path);
    const t = try Tester.init(a, 640, 430, true);
    defer t.deinit();
    const renderer = t.ctx.renderer.?;
    var f = MediaFixture{ .cache = media.ImageCache.init(a, T.io), .path = path };
    defer f.cache.deinit(renderer) catch unreachable;
    t.setView(MediaFixture.draw, &f);
    try t.frame();
    try adapter(t);
    const thumb = (try f.cache.get(t.ctx, path, .thumbnail)).?;
    try T.expectEqual(256, thumb.width);
    const px = try t.readbackBGRA(a);
    defer a.free(px);
    const red = b.w.Color{ 1, 0, 0, 1 };
    const blue = b.w.Color{ 0, 0, 1, 1 };
    try T.expect(inkCount(t, px, rect(17, 30, 60, 75), red, 8) > 3000);
    try T.expect(inkCount(t, px, rect(88, 30, 52, 75), blue, 8) > 3000);
    const normal = try cropHash(t, rect(50, 45, 54, 50));
    try t.moveMouse(81, 70);
    try t.frame();
    try T.expect(normal != try cropHash(t, rect(50, 45, 54, 50)));
    try click(t, b.id("photo"));
    try T.expect(f.lb.open and t.ctx.layout.focus_trap == b.id("lightbox"));
    try t.advance(260);
    const full = (try f.cache.get(t.ctx, path, .full)).?;
    try T.expectEqual(2304, full.original_width);
    try T.expectEqual(2048, full.width);
    try T.expect(full.handle != thumb.handle);
    try T.expectEqual(thumb.handle, (try f.cache.get(t.ctx, path, .thumbnail)).?.handle);
    const modal_pixels = try t.readbackBGRA(a);
    defer a.free(modal_pixels);
    try T.expect(inkCount(t, modal_pixels, rect(150, 190, 120, 30), red, 4) > 2800);
    try T.expectEqual(@as(u32, 0), t.lastStats().blur_passes);
    try click(t, b.id("lightbox.plus"));
    try T.expectApproxEqAbs(@as(f32, 1.35), f.lb.zoom, 0.001);
    try click(t, b.id("lightbox.minus"));
    try T.expectApproxEqAbs(@as(f32, 1), f.lb.zoom, 0.001);
    try t.wheel(320, 206, -120);
    try t.frame();
    try T.expect(f.lb.zoom > 1);
    try t.mouseDown(320, 206);
    try t.moveMouse(357, 206);
    try t.frame();
    try t.mouseUp(357, 206);
    try t.frame();
    try T.expectEqual(@as(f32, 37), f.lb.pan_x);
    try click(t, b.id("lightbox.reset"));
    try T.expect(f.lb.zoom == 1 and f.lb.pan_x == 0);
    try t.keyDown(.escape, .{});
    try t.frame();
    try T.expect(!f.lb.open and t.ctx.layout.focus_trap == null);
    try click(t, b.id("photo"));
    try t.click(6, 170);
    try t.frame();
    try T.expect(!f.lb.open and t.ctx.layout.focus_trap == null);
    try click(t, b.id("photo"));
    try click(t, b.id("lightbox.close"));
    try T.expect(!f.lb.open and t.ctx.layout.focus_trap == null);
    // The first frame after a long idle starts at the source, then grows to the fitted image.
    const origin = rect(16, 24, 130, 92);
    f.lb.openImageFrom(path, "Photo", origin, 10, b.id("photo"), 0);
    try t.advance(1000);
    const image_id = b.id("lightbox.image");
    const start_frame = try region(t, image_id);
    try T.expectApproxEqAbs(origin.w, start_frame.w, 0.01);
    try T.expectApproxEqAbs(origin.y + origin.h / 2, start_frame.y + start_frame.h / 2, 0.01);
    try t.advance(160);
    const halfway = try region(t, image_id);
    try T.expect(halfway.x + halfway.w / 2 > 81 and halfway.x + halfway.w / 2 < 320);
    try t.advance(160);
    try T.expectApproxEqAbs(@as(f32, 576), (try region(t, image_id)).w, 0.01);
    f.lb.close();
    try t.frame();
    try t.advance(130);
    for (t.ctx.scene.items.items) |item| {
        if (item.image == full.handle) {
            try T.expect(item.i.rect[2] > origin.w and item.i.rect[2] < 576);
            break;
        }
    } else return error.MissingClosingImage;
    try t.advance(130);

    // Reduced motion keeps the fitted geometry throughout its 150 ms opacity fade.
    t.ctx.scheduler.reduce_motion = true;
    f.lb.openImageFrom(path, "Photo", origin, 10, b.id("photo"), 0);
    try t.frame();
    try T.expectApproxEqAbs(@as(f32, 576), (try region(t, image_id)).w, 0.01);
    try t.advance(75);
    try T.expectApproxEqAbs(@as(f32, 32), (try region(t, image_id)).x, 0.01);
    try f.cache.deinit(renderer);
    try T.expect(!renderer.resources.textures.contains(thumb.handle) and !renderer.resources.textures.contains(full.handle));
}

fn showMarkdown(t: *Tester, f: *MarkdownFixture, src: []const u8) !u64 {
    const next = try b.rich.markdown.parse(a, src);
    f.doc.deinit();
    f.doc = next;
    try t.frame();
    return cropHash(t, t.ctx.viewport);
}

test "file citation directives become clickable GFM links, streaming hides unfinished destinations and split UTF-8" {
    var f = MarkdownFixture{ .work = try b.WorkbenchState.init(a), .store = try b.Store.init(a, "stream"), .doc = b.rich.markdown.Document.init(a) };
    defer f.doc.deinit();
    defer f.work.deinit();
    defer f.store.deinit();
    defer f.state.deinit(a);
    const t = try Tester.init(a, 550, 280, true);
    defer t.deinit();
    t.setView(MarkdownFixture.draw, &f);
    const protected = "\n\n\x60:codex-file-citation{path=\"/tmp/literal.go\"}\x60\n\n\x60\x60\x60txt\n:codex-file-citation{path=\"/tmp/literal.go\"}\n\x60\x60\x60";
    const human = "见 [main.go:10-20](file:///C:/My%20Project/main.go#L10-L20)";
    const citation = "见 ::codex-file-citation{path=\"C:\\My Project\\main.go\"\n start_line=\"10\" end_line=\"20\"}";
    const canonical = try showMarkdown(t, &f, human ++ protected);
    try T.expectEqual(canonical, try showMarkdown(t, &f, citation ++ protected));
    // The destination is owned through dispatch, including after a second paint pass.
    try t.click(66, 18);
    try t.frame();
    try T.expectEqualStrings("file:///C:/My%20Project/main.go#L10-L20", f.actions[0].open_link);
    try t.moveMouse(535, 260);
    f.state.streaming_key = md_key;
    const prefix = try showMarkdown(t, &f, "Streaming ");
    for ([_][]const u8{ "Streaming [ma", "Streaming [main.go](", "Streaming [main.go](file:///C:/project/mai", "Streaming :cod", "Streaming :codex-file-citation{path=\"/incomplete", "Streaming \xe5\xbd" }) |partial|
        try T.expectEqual(prefix, try showMarkdown(t, &f, partial));
    try T.expect(prefix != try showMarkdown(t, &f, "Streaming [main.go](src/main.go)"));
    const unfinished_mermaid = "\x60\x60\x60mermaid\nflowchart LR\nA[";
    _ = try showMarkdown(t, &f, unfinished_mermaid);
    const src_rect = rect(24, 48, 480, 37);
    const fallback_body = try cropHash(t, src_rect);
    const source_height = f.height;
    const mermaid_key = f.block(.code_block, true);
    try click(t, b.w.childId(mermaid_key, b.id("source")));
    try T.expectEqual(source_height, f.height);
    try T.expectEqual(fallback_body, try cropHash(t, src_rect));
    const fallback_pixels = try t.readbackBGRA(a);
    defer a.free(fallback_pixels);
    try T.expect(inkCount(t, fallback_pixels, src_rect, t.ctx.palette.accent2, 24) > 5);
    try click(t, b.w.childId(mermaid_key, b.id("diagram")));
    const finished = try showMarkdown(t, &f, "Streaming ");
    f.state.streaming_key = null;
    try T.expect(finished != try showMarkdown(t, &f, "Streaming [ordinary unfinished prose"));
    try T.expectEqual(try showMarkdown(t, &f, "[data.xlsx · Sheet A](file:///tmp/data.xlsx)"), try showMarkdown(t, &f, ":::codex-file-citation{path=\"/tmp/data.xlsx\" sheet=\"Sheet A\"}\n:::\n"));
}

test "native one-shot copy timer wakes an idle host for one settle repaint" {
    const os = @import("builtin").os.tag;
    if (os != .windows and os != .macos) return error.SkipZigTest;
    var f = MarkdownFixture{ .work = try b.WorkbenchState.init(a), .store = try b.Store.init(a, "copy"), .doc = try b.rich.markdown.parse(a, "\x60\x60\x60go\npackage main\n\x60\x60\x60") };
    defer f.doc.deinit();
    defer f.work.deinit();
    defer f.store.deinit();
    defer f.state.deinit(a);
    f.state.wake_at = null;
    const t = try Tester.init(a, 550, 150, true);
    defer t.deinit();
    var window: b.ui.platform.Window = undefined;
    try window.open(&f, unusedWindowEvent, true);
    defer window.close();
    t.ctx.window = &window;
    defer t.ctx.window = null;
    t.setView(MarkdownFixture.draw, &f);
    try t.frame();
    const copy_id = b.w.childId(f.block(.code_block, false), b.id("copy"));
    try click(t, copy_id);
    try T.expect(!t.frameRequested());
    const submissions = t.ctx.renderer.?.submission_id;
    try T.io.sleep(.fromMilliseconds(1650), .awake);
    window.pump();
    if (window.takeTimerFired()) t.ctx.requestFrame();
    try T.expect(t.frameRequested() and submissions == t.ctx.renderer.?.submission_id);
    try t.advance(1650);
    try T.expect(!t.frameRequested() and t.ctx.renderer.?.submission_id == submissions + 1);
    window.pump();
    try T.expect(!window.takeTimerFired());
}

test "ImageCache enforces VRAM LRU cap and transparently reloads evicted textures" {
    var tmp = T.tmpDir(.{});
    defer tmp.cleanup();
    var bytes: [47000]u8 = undefined;
    const png = try attachmentPng(&bytes);
    try tmp.dir.writeFile(T.io, .{ .sub_path = "a.png", .data = png });
    try tmp.dir.writeFile(T.io, .{ .sub_path = "b.png", .data = png });
    const path_a = try tmp.dir.realPathFileAlloc(T.io, "a.png", a);
    defer a.free(path_a);
    const path_b = try tmp.dir.realPathFileAlloc(T.io, "b.png", a);
    defer a.free(path_b);

    const t = try Tester.init(a, 320, 240, true);
    defer t.deinit();
    const renderer = t.ctx.renderer.?;
    var cache = media.ImageCache.init(a, T.io);
    defer cache.deinit(renderer) catch unreachable;
    t.ctx.serial = 1;
    const tex_a = (try cache.get(t.ctx, path_a, .thumbnail)).?;
    // Set budget to exactly one thumbnail so loading a second image forces LRU eviction of the first.
    cache.max_gpu_bytes = @as(usize, tex_a.width) * tex_a.height * 4;
    try T.expectEqual(cache.max_gpu_bytes, cache.gpu_bytes);
    try T.expect(renderer.resources.textures.contains(tex_a.handle));

    t.ctx.serial = 2;
    const tex_b = (try cache.get(t.ctx, path_b, .thumbnail)).?;
    try T.expect(cache.gpu_bytes <= cache.max_gpu_bytes);
    try T.expect(renderer.resources.textures.contains(tex_b.handle));
    try T.expect(!renderer.resources.textures.contains(tex_a.handle));

    // Requesting path_a again transparently re-uploads it and evicts path_b.
    t.ctx.serial = 3;
    const tex_a2 = (try cache.get(t.ctx, path_a, .thumbnail)).?;
    try T.expect(tex_a2.handle != tex_a.handle);
    try T.expect(renderer.resources.textures.contains(tex_a2.handle));
    try T.expect(!renderer.resources.textures.contains(tex_b.handle));
}

fn portraitPng(out: []u8) ![]const u8 {
    // Indexed 120 x 160 (3:4 portrait): top half red, bottom half blue.
    var pixels: [16 * 160]u8 = undefined;
    for (0..160) |y| {
        const row = pixels[y * 16 ..][0..16];
        row[0] = 0; // PNG filter type None
        @memset(row[1..], if (y < 80) @as(u8, 0) else @as(u8, 255));
    }
    var data: [pixels.len + 11]u8 = undefined;
    var z = std.Io.Writer.fixed(&data);
    try z.writeAll(&.{ 0x78, 0x01, 0x01 });
    try z.writeInt(u16, pixels.len, .little);
    try z.writeInt(u16, ~@as(u16, pixels.len), .little);
    try z.writeAll(&pixels);
    try z.writeInt(u32, std.hash.Adler32.hash(&pixels), .big);
    var w = std.Io.Writer.fixed(out);
    try w.writeAll("\x89PNG\r\n\x1a\n");
    try pngChunk(&w, "IHDR", &.{ 0, 0, 0, 120, 0, 0, 0, 160, 1, 3, 0, 0, 0 });
    try pngChunk(&w, "PLTE", &.{ 255, 0, 0, 0, 0, 255 });
    try pngChunk(&w, "IDAT", z.buffered());
    try pngChunk(&w, "IEND", &.{});
    return w.buffered();
}

test "lightbox closing morph into a cover-cropped square thumbnail has zero blank frames and pixel-identical handoff" {
    var tmp = T.tmpDir(.{});
    defer tmp.cleanup();
    var png_buf: [4096]u8 = undefined;
    try tmp.dir.writeFile(T.io, .{ .sub_path = "portrait.png", .data = try portraitPng(&png_buf) });
    const path = try tmp.dir.realPathFileAlloc(T.io, "portrait.png", a);
    defer a.free(path);

    const t = try Tester.init(a, 640, 480, true);
    defer t.deinit();
    const renderer = t.ctx.renderer.?;
    var work = try b.WorkbenchState.init(a);
    defer work.deinit();
    var store = try b.Store.init(a, "lightbox-handoff");
    defer store.deinit();
    work.images = media.ImageCache.init(a, T.io);
    defer work.deinitImages(renderer);

    const tile = rect(40, 40, 104, 104);
    const thumb_key = b.id("portrait.thumb");
    const Host = struct {
        work: *b.WorkbenchState,
        store: *b.Store,
        path: []const u8,
        tile: b.R,
        key: u64,
        fn paint(c: *b.C, viewport: b.R) !void {
            const self: *@This() = @ptrCast(@alignCast(c.user_data.?));
            var frame = b.Frame{ .c = c, .s = self.work, .store = self.store, .snap = .{} };
            if (try media.sourceThumbnail(&frame, self.key, self.tile, self.path, "Portrait", true)) {
                self.work.lightbox.openImageFrom(self.path, "Portrait", self.tile, 10, self.key, 0);
                self.work.lightbox.origin_contain_extreme = true;
            }
            try media.paintLightbox(c, &self.work.images.?, &self.work.lightbox, viewport);
        }
    };
    var host = Host{ .work = &work, .store = &store, .path = path, .tile = tile, .key = thumb_key };
    t.setView(Host.paint, &host);
    try t.frame();
    try t.frame();

    // Baseline resting cover-cropped square thumbnail pixels (no hover).
    const baseline = try cropHash(t, tile);

    // Open lightbox and advance to fully open.
    work.lightbox.openImageFrom(path, "Portrait", tile, 10, thumb_key, 0);
    work.lightbox.origin_contain_extreme = true;
    try t.frame();
    try t.advance(340);
    try T.expect(work.lightbox.open);

    // Dismiss and step through the closing morph; the box must stay >= 104px wide and smoothly re-crop.
    work.lightbox.close();
    try t.frame();
    try t.advance(130);
    try T.expect(work.lightbox.closing_active);
    var saw_cropped_mid = false;
    for (t.ctx.scene.items.items) |it| {
        if (it.image != 0) {
            try T.expect(it.i.rect[2] >= tile.w - 0.5);
            try T.expect(it.i.uv[1] > 0.0 and it.i.uv[3] < 1.0);
            saw_cropped_mid = true;
            break;
        }
    }
    try T.expect(saw_cropped_mid);

    // Final closing frame N: `sourceThumbnail` skipped painting, yet `paintLightbox` must paint
    // the exact resting thumbnail before clearing state — zero 1-frame blank hole!
    try t.advance(140);
    try T.expect(!work.lightbox.closing_active);
    const final_close_frame = try cropHash(t, tile);
    try T.expectEqual(baseline, final_close_frame);

    // Handoff frame N+1: `sourceThumbnail` paints again and must match frame N pixel-for-pixel.
    try t.frame();
    try T.expectEqual(baseline, try cropHash(t, tile));
}
fn unusedWindowEvent(_: *anyopaque, _: b.ui.platform.Event) void {}
