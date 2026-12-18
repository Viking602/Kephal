const std = @import("std");
const md = @import("markdown.zig");
const syntax = @import("syntax.zig");
const diff = @import("diff.zig");
const icons = @import("icons.zig");
const vt = @import("terminal_vt.zig");
const t = std.testing;

test "daemon image update and UTF-8 frame update retain their wire boundaries" {
    const c = vt.TerminalStreamCodec;
    const image_update = "{\"version\":1,\"request_id\":\"sub\",\"result\":{\"image\":{\"Pane\":1,\"ID\":7,\"Width\":1,\"Height\":1,\"Offset\":0,\"Total\":3,\"Data\":\"YWJj\"}}}";
    const frame_update = "{\"version\":1,\"request_id\":\"sub\",\"result\":{\"frame\":{\"Sequence\":2,\"Panes\":[{\"ID\":1,\"Title\":\"终端\",\"ImageIDs\":[7]}]}}}";
    var buffer: [image_update.len + frame_update.len + 8]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try c.writeFrame(&writer, image_update);
    try c.writeFrame(&writer, frame_update);
    const image = (try c.decode(&buffer)).?;
    var a = try c.parseResponse(t.allocator, image.payload, "sub");
    defer a.deinit();
    try t.expectEqual(@as(i64, 7), a.value.result.?.object.get("image").?.object.get("ID").?.integer);
    try t.expect(try c.decode(buffer[image.consumed .. buffer.len - 1]) == null);
    const frame = (try c.decode(buffer[image.consumed..])).?;
    var b = try c.parseResponse(t.allocator, frame.payload, "sub");
    defer b.deinit();
    const pane = b.value.result.?.object.get("frame").?.object.get("Panes").?.array.items[0];
    try t.expectEqualStrings("终端", pane.object.get("Title").?.string);
    try t.expectEqual(buffer.len, image.consumed + frame.consumed);
}

test "one streamed chat block provides the language and bytes for a code viewport" {
    var doc = md.Document.init(t.allocator);
    defer doc.deinit();
    try doc.feed("# Example\n\n```zig\nconst wide = ");
    try t.expectEqual(md.BlockKind.heading, doc.blocks[0].kind);
    try t.expect(!doc.blocks[1].closed);
    try doc.feed("\"中文\";\n```\n");
    const code = doc.blocks[1];
    try t.expect(code.closed);
    const lang = syntax.normalizeLanguage(doc.text(code.language));
    try t.expectEqual(syntax.Language.zig, lang);
    const line = std.mem.trimEnd(u8, doc.text(code.raw_code), "\r\n");
    var state: syntax.LineState = .{};
    const tokens = try syntax.tokenizeLine(t.allocator, lang, line, &state);
    defer t.allocator.free(tokens);
    try t.expectEqual(syntax.TokenKind.keyword, tokens[0].kind);
    for (tokens) |token| {
        if (token.kind == .string) {
            try t.expectEqualStrings("\"中文\"", line[token.start..][0..token.len]);
            return;
        }
    }
    return error.MissingString;
}

test "unified and split rows share text, numbers, hunk ranges and disjoint intraline changes" {
    const raw = "diff --git a/lib.zig b/lib.zig\n--- a/lib.zig\n+++ b/lib.zig\n" ++
        "@@ -10,4 +20,3 @@ pub fn example\n common\n-const old = x + 10;\n-removed\n+const new = x + 20;\n tail\n" ++
        "@@ -24,0 +35,1 @@\n+fresh\n\\ No newline at end of file\n" ++
        "diff --git a/readme b/readme\n--- a/readme\n+++ b/readme\n@@ -1 +1 @@\n-a\n+b\n";
    var p = try diff.parseUnifiedDiff(t.allocator, raw);
    defer p.deinit();
    try t.expectEqual(@as(usize, 2), p.files.len);
    try t.expectEqualStrings("lib.zig", p.files[0].old_path);
    try t.expectEqual(diff.Span{ .start = 0, .len = 8 }, p.files[0].unified);
    try t.expectEqual(diff.Span{ .start = 0, .len = 7 }, p.files[0].split);
    try t.expectEqual(diff.Span{ .start = 8, .len = 3 }, p.files[1].unified);
    try t.expectEqual(diff.Span{ .start = 7, .len = 2 }, p.files[1].split);
    const header = p.unified_rows[0].header.?;
    try t.expectEqualStrings("pub fn example", header.section);
    try t.expectEqual(diff.LineRange{ .start = 10, .count = 4 }, header.old);
    try t.expectEqual(diff.LineRange{ .start = 20, .count = 3 }, header.new);
    try t.expectEqual(diff.SplitRow{ .left = 0, .right = 0 }, p.split_rows[0]);
    try t.expectEqual(diff.SplitRow{ .left = 2, .right = 4 }, p.split_rows[2]);
    try t.expectEqual(diff.SplitRow{ .left = 3, .right = null }, p.split_rows[3]);
    try t.expectEqual(diff.SplitRow{ .left = null, .right = 7 }, p.split_rows[6]);
    const old = p.unified_rows[2];
    const new = p.unified_rows[4];
    try t.expectEqual(diff.RowKind.del, old.kind);
    try t.expectEqual(diff.RowKind.add, new.kind);
    try t.expectEqual(@as(?usize, 11), old.old_line);
    try t.expectEqual(@as(?usize, 21), new.new_line);
    try t.expectEqual(@as(?usize, null), old.new_line);
    try t.expectEqual(@as(?usize, 13), p.unified_rows[5].old_line);
    try t.expectEqual(@as(?usize, 22), p.unified_rows[5].new_line);
    try t.expectEqualSlices(diff.Span, &.{ .{ .start = 6, .len = 3 }, .{ .start = 16, .len = 1 } }, old.changes);
    try t.expectEqualSlices(diff.Span, old.changes, new.changes);
    try t.expect(p.unified_rows[7].no_newline);
}

test "Git metadata-only changes, quoted byte paths and binary additions" {
    const raw = "diff --git \"a/old space\" \"b/\\346\\226\\260\"\r\n" ++
        "similarity index 100%\r\nrename from old space\r\nrename to \"\\346\\226\\260\"\r\n" ++
        "old mode 100644\r\nnew mode 100755\r\n" ++
        "diff --git a/new.png b/new.png\r\nnew file mode 100644\r\nBinary files /dev/null and b/new.png differ\r\n" ++
        "diff --git a/dead b/dead\r\ndeleted file mode 100755\r\n--- a/dead\r\n+++ /dev/null\r\n@@ -1 +0,0 @@\r\n-gone\r\n" ++
        "diff --git a/from b/to\r\ncopy from from\r\ncopy to to\r\nGIT binary patch\r\n";
    var p = try diff.parseUnifiedDiff(t.allocator, raw);
    defer p.deinit();
    try t.expectEqual(@as(usize, 4), p.files.len);
    try t.expectEqual(diff.FileKind.renamed, p.files[0].kind);
    try t.expectEqualStrings("old space", p.files[0].old_path);
    try t.expectEqualStrings("新", p.files[0].new_path);
    try t.expectEqualStrings("100755", p.files[0].new_mode);
    try t.expectEqual(@as(?u8, 100), p.files[0].similarity);
    try t.expectEqual(diff.FileKind.added, p.files[1].kind);
    try t.expect(p.files[1].binary);
    try t.expectEqual(diff.FileKind.deleted, p.files[2].kind);
    try t.expectEqualStrings("/dev/null", p.files[2].new_path);
    try t.expectEqualStrings("gone", p.unified_rows[1].text);
    try t.expectEqual(diff.FileKind.copied, p.files[3].kind);
    try t.expect(p.files[3].binary);
}

test "native Git payload preserves CR bytes and spaces in a mode-only path" {
    const raw = "diff --git a/one b/two b/one b/two\nold mode 100644\nnew mode 100755\n" ++
        "diff --git a/a b/a\nindex f41ac..de045 100644\n--- a/a\n+++ b/a\n@@ -1 +1 @@\n-x\n+x\r\n";
    var p = try diff.parseUnifiedDiff(t.allocator, raw);
    defer p.deinit();
    try t.expectEqualStrings("one b/two", p.files[0].old_path);
    try t.expectEqualStrings("one b/two", p.files[0].new_path);
    try t.expectEqualStrings("f41ac", p.files[1].old_oid);
    try t.expectEqualStrings("de045", p.files[1].new_oid);
    try t.expectEqualStrings("100644", p.files[1].old_mode);
    try t.expectEqualStrings("x\r", p.unified_rows[2].text);
    try t.expectEqualSlices(diff.Span, &.{.{ .start = 1, .len = 1 }}, p.unified_rows[2].changes);
}

fn parsePatchWith(a: std.mem.Allocator) !void {
    const bytes = "diff --git \"a/old name\" \"b/new name\"\n@@ -1,2 +1,2 @@\n-abc x def\n-q\n+z x hij\n+r\n";
    var patch = try diff.parseUnifiedDiff(a, bytes);
    defer patch.deinit();
    try t.expectEqual(@as(usize, 3), patch.split_rows.len);
}

test "diff parse releases temporary alignments on every allocation failure" {
    try t.checkAllAllocationFailures(t.allocator, parsePatchWith, .{});
}

test "bare multi-file patches distinguish header-looking hunk text" {
    const raw = "--- one\tdate\n+++ two\tdate\n@@ -1,2 +1,2 @@\n--- removed\n+++ added\n context\n" ++
        "--- three\n+++ four\n@@ -0,0 +3,2 @@\n+first\n+second";
    var p = try diff.parseUnifiedDiff(t.allocator, raw);
    defer p.deinit();
    try t.expectEqual(@as(usize, 2), p.files.len);
    try t.expectEqualStrings("one", p.files[0].old_path);
    try t.expectEqualStrings("four", p.files[1].new_path);
    try t.expectEqualStrings("-- removed", p.unified_rows[1].text);
    try t.expectEqualStrings("++ added", p.unified_rows[2].text);
    try t.expectEqual(@as(?usize, 4), p.unified_rows[6].new_line);
    try t.expectError(error.InvalidHunk, diff.parseUnifiedDiff(t.allocator, "@@ -overflow +0 @@"));
}

test "intraline UTF-8 spans preserve codepoints, unchanged islands and empty sides" {
    var c = try diff.intraLineDiff(t.allocator, "the 猫 abcdef", "the 狗 abcXdef");
    defer c.deinit(t.allocator);
    try t.expectEqualSlices(diff.Span, &.{.{ .start = 4, .len = 3 }}, c.old);
    try t.expectEqualSlices(diff.Span, &.{ .{ .start = 4, .len = 3 }, .{ .start = 11, .len = 1 } }, c.new);
    var equal = try diff.intraLineDiff(t.allocator, "a.a.a", "a.a.a");
    defer equal.deinit(t.allocator);
    try t.expectEqual(@as(usize, 0), equal.old.len + equal.new.len);
    var inserted = try diff.intraLineDiff(t.allocator, "", "hello");
    defer inserted.deinit(t.allocator);
    try t.expectEqual(@as(usize, 0), inserted.old.len);
    try t.expectEqualSlices(diff.Span, &.{.{ .start = 0, .len = 5 }}, inserted.new);
    var word = try diff.intraLineDiff(t.allocator, "oldSizeA", "newSizeBC");
    defer word.deinit(t.allocator);
    try t.expectEqualSlices(diff.Span, &.{ .{ .start = 0, .len = 3 }, .{ .start = 7, .len = 1 } }, word.old);
    try t.expectEqualSlices(diff.Span, &.{ .{ .start = 0, .len = 3 }, .{ .start = 7, .len = 2 } }, word.new);
    var accented = try diff.intraLineDiff(t.allocator, "café", "cafè");
    defer accented.deinit(t.allocator);
    try t.expectEqualSlices(diff.Span, &.{.{ .start = 3, .len = 2 }}, accented.old);
}

test "every icon has finite normalized geometry and produces antialiased pixels" {
    try t.expectEqual(@as(usize, 7), @sizeOf(icons.Command));
    for (std.enums.values(icons.IconId)) |id| {
        const cmds = icons.geometry(id);
        try t.expect(cmds.len > 0);
        for (cmds) |cmd| switch (cmd) {
            .stroke_width => |w| try t.expect(w > 0 and w <= 96),
            .rect => |p| try t.expect(p[0] + p[2] <= 96 and p[1] + p[3] <= 96 and p[2] > 0 and p[3] > 0),
            .circle => |p| try t.expect(p[2] > 0 and p[0] >= p[2] and p[1] >= p[2] and p[0] + p[2] <= 96 and p[1] + p[2] <= 96),
            inline else => |p| for (p) |v| {
                try t.expect(v <= 96);
            },
        };
        const segments = try icons.tessellate(t.allocator, id, 0.125);
        defer t.allocator.free(segments);
        try t.expect(segments.len > 0);
        for (segments) |s| {
            for ([_]f32{ s.a.x, s.a.y, s.b.x, s.b.y }) |v| try t.expect(std.math.isFinite(v) and v >= 0 and v <= 24);
        }
        const mask = try icons.rasterize(t.allocator, id, 24);
        defer t.allocator.free(mask);
        try t.expectEqual(@as(usize, 576), mask.len);
        var partial = false;
        for (mask) |a| {
            if (a > 0 and a < 255) partial = true;
        }
        // OpenCode is a rectilinear mark with every edge on a native pixel.
        if (id == .opencode) {
            try t.expectEqual(@as(u8, 255), std.mem.max(u8, mask));
            const fractional = try icons.rasterize(t.allocator, id, 25);
            defer t.allocator.free(fractional);
            for (fractional) |a| if (a > 0 and a < 255) {
                partial = true;
                break;
            };
        }
        try t.expect(partial);
    }
}

test "icon lookup, gradients of coverage and curve subdivision" {
    try t.expectEqual(icons.IconId.file_tsx, icons.fileIconForPath("src/App.TSX"));
    try t.expectEqual(icons.IconId.file_docker, icons.fileIconForPath("build\\Dockerfile.dev"));
    try t.expectEqual(icons.IconId.file_rust, icons.fileIconForPath("Cargo.toml"));
    try t.expectEqual(icons.IconId.file, icons.fileIconForPath("unknown"));
    try t.expectEqual(@as(?icons.IconId, .claude), icons.brandIcon("Anthropic"));
    try t.expectEqual(@as(?icons.IconId, null), icons.brandIcon("missing"));
    const rough = try icons.tessellate(t.allocator, .moon, 1);
    defer t.allocator.free(rough);
    const fine = try icons.tessellate(t.allocator, .moon, 0.02);
    defer t.allocator.free(fine);
    try t.expect(fine.len > rough.len);
    try t.expectError(error.InvalidTolerance, icons.tessellate(t.allocator, .moon, 0));
    try t.expectError(error.InvalidSize, icons.rasterize(t.allocator, .moon, 0));
    const s: icons.Segment = .{ .a = .{ .x = 0, .y = 2 }, .b = .{ .x = 4, .y = 2 }, .stroke_width = 2 };
    try t.expectEqual(@as(f32, 1), s.coverage(.{ .x = 1, .y = 2 }, 1));
    try t.expectEqual(@as(f32, 0.5), s.coverage(.{ .x = 1, .y = 3 }, 1));
    try t.expectEqual(@as(f32, 0), s.coverage(.{ .x = 6, .y = 2 }, 1));
}
const kubai = @import("kubai.zig");
const svg = @import("svg.zig");
const logos = @import("ai_logo.zig");
const mark = @import("kephal_brand.zig");
const files = @import("file_icons.zig");
const white: svg.Color = .{ 255, 255, 255, 255 };

test "all Kubai line icons render at their native 24 px" {
    try t.expectEqual(154, @backingInt(kubai.KubaiId.zoom_out) + 1);
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    for (std.enums.values(kubai.KubaiId)) |id| {
        if (@backingInt(id) <= @backingInt(kubai.KubaiId.zoom_out)) hash.update(kubai.svgData(id));
        const mask = try svg.rasterizeAlphaMask(t.allocator, kubai.svgData(id), 24, 24);
        defer t.allocator.free(mask);
        const icon = std.meta.stringToEnum(icons.IconId, @tagName(id)).?;
        const ui_mask = try icons.rasterize(t.allocator, icon, 24);
        defer t.allocator.free(ui_mask);
        try t.expectEqualSlices(u8, mask, ui_mask);
        if (std.mem.max(u8, mask) == 0) {
            std.debug.print("Empty Kubai icon {s}\n", .{@tagName(id)});
            return error.EmptyIcon;
        }
    }
    // SHA-256 of all 154 original SVG literals in their declaration order.
    try t.expectEqualSlices(u8, &.{ 0x24, 0xc8, 0xdb, 0x2e, 0x73, 0xe7, 0x7f, 0x1, 0x37, 0x1f, 0x33, 0x3f, 0xf8, 0x54, 0xa3, 0x38, 0xdf, 0x5b, 0x93, 0x37, 0x34, 0x3d, 0xdb, 0x77, 0x4f, 0xf7, 0x6c, 0xc7, 0xe2, 0x55, 0x43, 0x87 }, &hash.finalResult());
    try t.expectEqual(kubai.KubaiId.folder_kanban, kubai.byName("kanban").?);
    try t.expectEqual(kubai.KubaiId.app_window, kubai.byName("AppWindow").?);
    try t.expectEqual(kubai.KubaiId.arrow_up_circle, kubai.byName("circle-arrow-up").?);
}

test "theme-adaptive Strategy C app icons produce distinct macOS Dock and taskbar rasters" {
    const cases = [_]struct { accent: mark.Rgb, bg: mark.Rgb, bg2: mark.Rgb, dark: bool }{
        .{ .accent = .{ 0x4A, 0xC2, 0xB2 }, .bg = .{ 0x12, 0x16, 0x26 }, .bg2 = .{ 0x16, 0x1D, 0x32 }, .dark = true },
        .{ .accent = .{ 0x24, 0x8F, 0x83 }, .bg = .{ 0xF5, 0xF1, 0xE8 }, .bg2 = .{ 0xEC, 0xE6, 0xD9 }, .dark = false },
        .{ .accent = .{ 0x8B, 0x5C, 0xF6 }, .bg = .{ 0x11, 0x0E, 0x24 }, .bg2 = .{ 0x0C, 0x14, 0x26 }, .dark = true },
        .{ .accent = .{ 0x6D, 0x28, 0xD9 }, .bg = .{ 0xF5, 0xF3, 0xFF }, .bg2 = .{ 0xED, 0xE9, 0xFE }, .dark = false },
    };
    var hashes: [cases.len]u64 = undefined;
    for (cases, 0..) |c, i| {
        const dock = try mark.rasterizeAppIcon(t.allocator, 64, c.accent, c.bg, c.bg2, c.dark, true);
        defer t.allocator.free(dock);
        try t.expectEqual(@as(usize, 64 * 64 * 4), dock.len);
        // Center of squircle must be opaque; outermost top corner outside HIG safe-zone must stay transparent.
        try t.expect(dock[(32 * 64 + 32) * 4 + 3] == 255);
        try t.expect(dock[3] == 0);
        hashes[i] = std.hash.Wyhash.hash(0, dock);
        for (hashes[0..i]) |prev| try t.expect(hashes[i] != prev);

        const win_icon = try mark.rasterizeAppIcon(t.allocator, 64, c.accent, c.bg, c.bg2, c.dark, false);
        defer t.allocator.free(win_icon);
        try t.expectEqual(@as(usize, 64 * 64 * 4), win_icon.len);
        try t.expect(win_icon[(32 * 64 + 32) * 4 + 3] == 255);
        try t.expect(std.hash.Wyhash.hash(0, win_icon) != hashes[i]);
    }
}
test "seven archive variants, custom runtime fallbacks and brand color policy" {
    try t.expectEqual(@as(usize, 2711), logos.entry_count);
    const ids = [_][]const u8{ "openai", "gemini", "ace", "anspire", "alibaba", "ai21", "ai21" };
    for (std.enums.values(logos.Variant), ids) |variant, id| {
        const data = try logos.read(t.allocator, id, variant);
        defer t.allocator.free(data);
        try t.expect(std.mem.startsWith(u8, data, "<svg"));
    }
    try t.expectError(error.BrandNotFound, logos.resolveBrandSvg(t.allocator, "no-such-logo", true));
    var names = std.mem.tokenizeScalar(u8, "claude openai gemini antigravity deepseek qwen kimi zhipu minimax grok ollama openrouter mistral google anthropic nvidia azure bedrock vertexai volcengine doubao meta cohere perplexity together fireworks vllm newapi lmstudio groq cerebras siliconcloud github chrome git pi dim magpie opencode", ' ');
    while (names.next()) |name| {
        const brand = try logos.rasterizeBrand(t.allocator, name, true, 24, .{ 81, 51, 145, 255 });
        defer t.allocator.free(brand.rgba);
        try t.expectEqual(@as(usize, 24 * 24 * 4), brand.rgba.len);
        var marked = false;
        for (0..24 * 24) |i| {
            const c = brand.rgba[i * 4 ..][0..4];
            if (c[3] != 0) marked = true;
            try t.expect(@max(c[0], c[1], c[2]) <= c[3]);
        }
        if (!marked) {
            std.debug.print("Empty brand {s}\n", .{name});
            return error.EmptyIcon;
        }
        for ([_][]const u8{ "openai", "kimi", "pi", "dim", "magpie", "opencode" }) |mono| if (std.mem.eql(u8, name, mono)) try t.expect(!brand.colored);
    }
}
fn pixel(buf: []const u8, width: usize, x: usize, y: usize) svg.Color {
    return buf[(y * width + x) * 4 ..][0..4].*;
}
test "official brand pigments survive gradient compositing, blur and luminance masking" {
    const Sample = struct { x: usize, y: usize, rgba: svg.Color };
    const palettes = [2][4]Sample{
        .{ .{ .x = 20, .y = 4, .rgba = .{ 230, 80, 60, 244 } }, .{ .x = 9, .y = 9, .rgba = .{ 114, 182, 111, 247 } }, .{ .x = 12, .y = 4, .rgba = .{ 179, 173, 62, 244 } }, .{ .x = 24, .y = 24, .rgba = .{ 57, 134, 249, 250 } } },
        .{ .{ .x = 15, .y = 3, .rgba = .{ 249, 69, 67, 255 } }, .{ .x = 15, .y = 28, .rgba = .{ 8, 185, 98, 255 } }, .{ .x = 7, .y = 18, .rgba = .{ 182, 183, 43, 255 } }, .{ .x = 21, .y = 11, .rgba = .{ 49, 134, 255, 255 } } },
    };
    for ([_][]const u8{ "antigravity", "gemini" }, palettes) |name, samples| {
        const brand = try logos.rasterizeBrand(t.allocator, name, true, 32, white);
        defer t.allocator.free(brand.rgba);
        try t.expect(brand.colored);
        for (samples) |sample| try t.expectEqual(sample.rgba, pixel(brand.rgba, 32, sample.x, sample.y));
        try t.expectEqual(@as(u8, 0), pixel(brand.rgba, 32, 0, 0)[3]);
        if (std.mem.eql(u8, name, "antigravity")) try t.expectEqual(@as(u8, 0), pixel(brand.rgba, 32, 16, 27)[3]);
    }
    const claude = try logos.rasterizeBrand(t.allocator, "claude", true, 32, white);
    defer t.allocator.free(claude.rgba);
    var solid_pixels: usize = 0;
    for (0..1024) |i| if (std.mem.eql(u8, claude.rgba[i * 4 ..][0..4], &.{ 0xd9, 0x77, 0x57, 255 })) {
        solid_pixels += 1;
    };
    try t.expectEqual(@as(usize, 270), solid_pixels);
}
test "Kephal v6 small ribbon, creation star, large radial glow and contain fit" {
    const accent: mark.Rgb = .{ 0x7c, 0x5c, 0xf0 };
    const tokens = mark.deriveMarkTokens(accent, .{ 255, 255, 255 }, false);
    const img = try mark.rasterizeMarkColor(t.allocator, 48, 24, accent, false);
    defer t.allocator.free(img);
    const star = pixel(img, 48, 25, 12);
    const left = pixel(img, 48, 3, 14);
    const right = pixel(img, 48, 44, 7);
    try t.expectEqual(svg.Color{ 69, 42, 189, 255 }, star);
    try t.expectEqual(svg.Color{ 92, 81, 221, 255 }, left);
    try t.expectEqual(svg.Color{ 153, 104, 240, 255 }, right);
    try t.expectEqualSlices(u8, &tokens.star, star[0..3]);
    try t.expect(star[3] == 255 and left[3] > 200 and right[3] > 200);
    try t.expect(!std.mem.eql(u8, left[0..3], right[0..3]));
    const mono = try mark.rasterizeMarkMono(t.allocator, 48, 48);
    defer t.allocator.free(mono);
    try t.expect(std.mem.allEqual(u8, mono[0 .. 12 * 48], 0));
    try t.expect(std.mem.allEqual(u8, mono[36 * 48 ..], 0));
    const large = try mark.rasterizeMarkColor(t.allocator, 96, 48, accent, true);
    defer t.allocator.free(large);
    const glow = pixel(large, 96, 50, 13);
    try t.expectEqual(svg.Color{ 25, 19, 49, 52 }, glow);
    try t.expect(glow[3] > 0 and glow[3] < 128);
}
test "Kephal notification icon adapts across all chromatic and Graphite themes without triggering Windows 11 inversion" {
    const cases = [_]struct { accent: mark.Rgb, expect_neutral: bool }{
        .{ .accent = .{ 0x25, 0xA9, 0x99 }, .expect_neutral = false }, // FireFly (spring-missive)
        .{ .accent = .{ 0x7C, 0x3A, 0xED }, .expect_neutral = false }, // Nebula Glass
        .{ .accent = .{ 0x23, 0x26, 0x2D }, .expect_neutral = true }, // Graphite light
        .{ .accent = .{ 0xE6, 0xE9, 0xEF }, .expect_neutral = true }, // Graphite dark
        .{ .accent = .{ 0x9A, 0x2E, 0x4B }, .expect_neutral = false }, // Velvet Eclipse
        .{ .accent = .{ 0x6E, 0x60, 0xAE }, .expect_neutral = false }, // Glacier Violet
        .{ .accent = .{ 0xB8, 0x3E, 0x91 }, .expect_neutral = false }, // Wonder Horizon
        .{ .accent = .{ 0x2B, 0x8B, 0x84 }, .expect_neutral = false }, // Aurora Slate
    };
    for (cases) |c| {
        const rgba = try mark.rasterizeNotificationIcon(t.allocator, 64, c.accent);
        defer t.allocator.free(rgba);
        // Corners must be fully transparent (no white squircle box).
        try t.expectEqual(@as(u8, 0), pixel(rgba, 64, 0, 0)[3]);
        try t.expectEqual(@as(u8, 0), pixel(rgba, 64, 63, 0)[3]);
        try t.expectEqual(@as(u8, 0), pixel(rgba, 64, 0, 63)[3]);
        try t.expectEqual(@as(u8, 0), pixel(rgba, 64, 63, 63)[3]);
        var opaque_count: usize = 0;
        var lum_sum: f64 = 0;
        var chroma_sum: f64 = 0;
        for (0..64 * 64) |idx| {
            const p = rgba[idx * 4 ..][0..4];
            if (p[3] < 200) continue;
            opaque_count += 1;
            const r = @as(f64, @floatFromInt(p[0])) / @as(f64, @floatFromInt(p[3]));
            const g = @as(f64, @floatFromInt(p[1])) / @as(f64, @floatFromInt(p[3]));
            const b = @as(f64, @floatFromInt(p[2])) / @as(f64, @floatFromInt(p[3]));
            lum_sum += 0.2126 * r + 0.7152 * g + 0.0722 * b;
            chroma_sum += @max(r, @max(g, b)) - @min(r, @min(g, b));
        }
        try t.expect(opaque_count > 300);
        const avg_lum = lum_sum / @as(f64, @floatFromInt(opaque_count));
        const avg_chroma = chroma_sum / @as(f64, @floatFromInt(opaque_count));
        try t.expect(avg_lum > 0.16 and avg_lum < 0.70);
        if (c.expect_neutral) {
            try t.expect(avg_chroma < 0.15);
        } else {
            try t.expect(avg_chroma > 0.15);
        }
    }
}
test "links, attachments and tree rows resolve the same Kubai symbol from the filename" {
    for ([_]struct { []const u8, icons.IconId }{
        .{ "D:\\dist\\Kephal-Setup-windows-amd64-dc1ceb1.exe", .package },
        .{ "file:///C:/My%20Files/INSTALLER.EXE?dl=1#download", .package },
        .{ "软件安装包.exe", .package },
        .{ "Updates\\Kephal.MSIX", .package },
        .{ "setup-tools/kephal.exe", .app_window },
        .{ "\\\\?\\D:\\C#\\app.dll", .puzzle },
        .{ "archive.tar.gz", .file_archive },
        .{ "test.bin", .binary },
        .{ "audio.ogg", .audio_waveform },
        .{ "demo.webm", .file_video },
        .{ "body.woff2", .file_type },
        .{ "app.lnk", .file_symlink },
        .{ "archive.zip/", .folder },
        .{ "src\\", .folder },
        .{ "run.ps1", .square_terminal },
        .{ "foo.yml", .sliders },
        .{ "cargo.lock", .lock },
        .{ ".env.local", .key_round },
        .{ "secret.env", .key_round },
        .{ ".gitignore", .git_branch },
        .{ "fix.patch", .file_diff },
        .{ "data.json", .braces },
        .{ "index.html", .code },
        .{ "app.lua", .file_code },
        .{ "db.sqlite", .database },
        .{ "notes.txt", .file_text },
        .{ "vector.svg", .pen_tool },
        .{ "photo.avif", .image },
        .{ "Budget.XLSX", .sheet },
        .{ "slides.pptx", .presentation },
        .{ "book.pdf", .book_text },
        .{ "random.unknown", .file },
    }) |sample| {
        const kind = files.iconForPath(sample[0]);
        const symbol = files.lineIcon(kind).?;
        try t.expectEqualStrings(@tagName(sample[1]), @tagName(symbol));
        try t.expectEqual(sample[1], icons.fileIconForPath(sample[0]));
        try t.expectEqualStrings(kubai.svgData(symbol), files.svgForFileIcon(kind));
    }
    try t.expectEqual(icons.IconId.file_zig, icons.fileIconForPath("build.zig.zon"));
    try t.expectEqual(icons.IconId.file_docker, icons.fileIconForPath("docker-compose.yaml"));
    try t.expectEqual(icons.IconId.file_python, icons.fileIconForPath("scripts/setup.py"));
}

test "language marks stay centered at 1x and 2x, with a square two-tone Python logo" {
    for (std.enums.values(files.FileIconId)) |id| {
        if (files.lineIcon(id) != null) continue;
        for ([_]u16{ 16, 32 }) |size| for ([_]bool{ false, true }) |dark| {
            const pixels = try svg.rasterizeRgba(t.allocator, files.svgForFileIcon(id), size, size, white, dark);
            defer t.allocator.free(pixels);
            var left: usize = size;
            var right: usize = size;
            var top: usize = size;
            var bottom: usize = size;
            for (0..size) |y| for (0..size) |x| {
                if (pixels[4 * (y * size + x) + 3] < 64) continue;
                left = @min(left, x);
                right = @min(right, size - 1 - x);
                top = @min(top, y);
                bottom = @min(bottom, size - 1 - y);
            };
            const margin = @min(left, right, top, bottom);
            try t.expect(margin > 0 and margin <= size / 8);
            try t.expect(@max(left, right) - @min(left, right) <= 1);
            try t.expect(@max(top, bottom) - @min(top, bottom) <= 1);
            if (id == .file_python) {
                try t.expectEqual(left + right, top + bottom);
                const blue = 4 * (size * 3 / 8 * size + size / 2);
                const gold = 4 * (size * 5 / 8 * size + size / 2);
                try t.expect(pixels[blue + 2] > pixels[blue] and pixels[gold] > pixels[gold + 2]);
            }
        };
    }
}

test "file artwork uses its exact light and dark CSS tokens" {
    for (std.enums.values(files.FileIconId)) |id| {
        const img = try svg.rasterizeRgba(t.allocator, files.svgForFileIcon(id), 24, 24, white, false);
        defer t.allocator.free(img);
        try t.expect(std.mem.max(u8, img) > 0);
    }
    for ([_]icons.IconId{ .file_go, .file_ts }, [2]svg.Color{ .{ 0x82, 0xc5, 0xd5, 255 }, .{ 0x63, 0x88, 0xb2, 255 } }) |id, dark_ink| {
        const light_ink: svg.Color = if (id == .file_go) .{ 0x20, 0x74, 0x86, 255 } else .{ 0x36, 0x63, 0x8e, 255 };
        const light = try icons.rasterizeRgba(t.allocator, id, 24, 24, white, false);
        defer t.allocator.free(light);
        const dark = try icons.rasterizeRgba(t.allocator, id, 24, 24, white, true);
        defer t.allocator.free(dark);
        try t.expect(!std.mem.eql(u8, light, dark));
        for ([2][]const u8{ light, dark }, [2]svg.Color{ light_ink, dark_ink }) |bytes, ink| {
            for (0..576) |i| {
                if (std.mem.eql(u8, bytes[4 * i ..][0..4], &ink)) break;
            } else return error.ExpectedFilePigment;
        }
    }
    try t.expectEqual(files.FileIconId.file_tsx, files.iconForPath("  src\\Main.TSX  "));
    try t.expectEqual(files.FileIconId.file_zig, files.iconForPath("test.zig"));
    try t.expectEqual(icons.IconId.file_zig, icons.fileIconForPath("test.zig"));
}
test "provider alias boundaries and nested model provider precedence" {
    const pairs = .{
        .{ " PROV:OpenAI-private ", "openai" }, .{ "claude code", "claude" }, .{ "ANTHROPIC-compatible", "claude" },    .{ "custom-responses", "openai" }, .{ "OpenAIish", "openaiish" },   .{ "AGY", "antigravity" },       .{ "dimagent", "dim" },
        .{ "google-vertex", "vertexai" },       .{ "xai-prod", "grok" },      .{ "siliconflow-proxy", "siliconcloud" }, .{ "GLM4", "zhipu" },              .{ "moonshot-v1", "kimi" },      .{ "dashscope-cn", "qwen" },     .{ "ark-cn", "volcengine" },
        .{ "one-api-2", "newapi" },             .{ "vertex-x", "vertexai" },  .{ "open code", "opencode" },             .{ "magpie-gateway", "magpie" },   .{ "claude-xyz", "claude-xyz" }, .{ "minimaxish", "minimaxish" },
    };
    inline for (pairs) |p| try t.expectEqualStrings(p[1], logos.aiBrandSlug(p[0]));
    const models = .{
        .{ "openai/gpt-orchestrator", "antigravity" }, .{ "vendor/anthropic/Haiku", "claude" }, .{ "PROV/openai/random", "openai" },   .{ "google-vertex/foo", "vertexai" },
        .{ "vendor/o3-mini", "openai" },               .{ "opus", "claude" },                   .{ "fable", "claude" },                .{ "sonnet-unknown", "claude" },
        .{ "proxy/deepseek-v3", "deepseek" },          .{ "qwen-coder", "qwen" },               .{ "xai/other", "grok" },              .{ "devstral-2", "mistral" },
        .{ "kimi-coding/other", "kimi" },              .{ "minimax/other", "minimax" },         .{ "zai/other", "zhipu" },             .{ "volcengine/other", "volcengine" },
        .{ "meta-llama/other", "meta" },               .{ "command-r", "cohere" },              .{ "magpie-gateway/other", "magpie" }, .{ "opencode/other", "opencode" },
        .{ "unknown", "pi" },
    };
    inline for (models) |p| try t.expectEqualStrings(p[1], logos.modelBrandSlug("pi", p[0]));
    try t.expectEqual(@as(u24, 0x0e211b), logos.agentSpec("codex", true).tile);
    try t.expectEqual(@as(u24, 0x276a58), logos.agentSpec("codex", false).logo_mono);
    try t.expect(logos.agentSpec("AGY", false).rainbow_rim);
    try t.expect(!logos.agentSpec("custom", true).rainbow_rim);
}

test "each official archive entry decompresses and draws visible ink" {
    const full = std.c.getenv("KEPHAL_FULL_ASSET_TEST") != null;
    for (0..logos.entry_count) |idx| {
        // Always verify every archive entry decompresses cleanly into valid SVG.
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        const data = try logos.readEntry(arena.allocator(), idx);
        try t.expect(std.mem.indexOf(u8, data, "<svg") != null);
        // Rasterize a deterministic ~85-icon stride across the archive by default
        // (keeps `make test-gui` under a few seconds); set KEPHAL_FULL_ASSET_TEST=1
        // to rasterize all 2,711 entries.
        if (!full and (idx % 32) != 0) continue;
        const rgba = svg.rasterizeRgba(t.allocator, data, 24, 24, white, false) catch |err| {
            std.debug.print("SVG failed for {s}: {s}\n", .{ logos.entryName(idx), @errorName(err) });
            return err;
        };
        defer t.allocator.free(rgba);
        if (std.mem.max(u8, rgba) == 0) {
            std.debug.print("Empty archive entry {s}\n", .{logos.entryName(idx)});
            return error.EmptyIcon;
        }
    }
}
fn testSvg(comptime contents: []const u8) ![]u8 {
    return svg.rasterizeRgba(t.allocator, "<svg viewBox='0 0 32 32'>" ++ contents ++ "</svg>", 32, 32, white, false);
}
test "path grammar has equivalent explicit and compact relative spellings" {
    const explicit = try testSvg("<path fill='none' stroke='white' d='M2 2 L5 2 H7 V5 C8 5 8 6 9 6 C10 6 10 7 11 7 Q12 8 13 8 Q14 8 15 9 A4 3 25 0 1 20 14 L21 15 Z'/>");
    defer t.allocator.free(explicit);
    const compact = try testSvg("<path fill='none' stroke='white' d='m2 2 3 0h2v3c1 0 1 1 2 1s1 1 2 1q1 1 2 1t2 1a4 3 25 015 5l1e0 1z'/>");
    defer t.allocator.free(compact);
    try t.expectEqualSlices(u8, explicit, compact);
    const exponent = try testSvg("<path d='M10.5 10.5l.503.503 5-1e-4 -1 5z'/>");
    defer t.allocator.free(exponent);
    try t.expect(pixel(exponent, 32, 14, 12)[3] > 128);
    try t.expectError(error.InvalidPath, testSvg("<path d='M0 0a4 3 0 2 1 4 4'/>"));
}
test "inline paint wins, transforms chain and opacity composites the isolated group once" {
    const image = try testSvg("<g transform='translate(4 2) scale(2)' opacity='.5' fill='red'><g style='fill:rgba(0,255,0,1)'><rect width='6' height='6'/><rect x='2' width='6' height='6' fill='red' style='fill:#00ff00ff'/></g></g>");
    defer t.allocator.free(image);
    try t.expectEqual(svg.Color{ 0, 128, 0, 128 }, pixel(image, 32, 5, 4));
    try t.expectEqual(svg.Color{ 0, 128, 0, 128 }, pixel(image, 32, 10, 4));
    try t.expectEqual(@as(u8, 0), pixel(image, 32, 21, 4)[3]);
    const skew = try testSvg("<path transform='skewX(45) skewY(0)' d='M1 2h4v4H1z'/>");
    defer t.allocator.free(skew);
    const matrix = try testSvg("<path transform='matrix(1 0 1 1 0 0)' d='M1 2h4v4H1z'/>");
    defer t.allocator.free(matrix);
    try t.expectEqualSlices(u8, matrix, skew);
}
test "clip silhouettes, evenodd holes and luminance masks" {
    const img = try testSvg("<defs><clipPath id='c'><rect x='2' y='2' width='28' height='28' rx='4' fill='none'/></clipPath><mask id='m'><rect width='32' height='32' fill='#808080'/></mask></defs><g clip-path='url(#c)' mask='url(#m)' fill-rule='evenodd' fill='white'><path d='M0 0h32v32H0z M8 8h16v16H8z'/></g>");
    defer t.allocator.free(img);
    try t.expectEqual(@as(u8, 0), pixel(img, 32, 2, 2)[3]);
    try t.expectEqual(@as(u8, 128), pixel(img, 32, 4, 10)[3]);
    try t.expectEqual(@as(u8, 0), pixel(img, 32, 16, 16)[3]);
    const mask = try testSvg("<mask id='m' maskContentUnits='objectBoundingBox'><rect width='.5' height='1' fill='white'/></mask><rect x='8' y='8' width='16' height='16' mask='url(#m)'/>");
    defer t.allocator.free(mask);
    try t.expectEqual(@as(u8, 255), pixel(mask, 32, 10, 15)[3]);
    try t.expectEqual(@as(u8, 0), pixel(mask, 32, 21, 15)[3]);
}
test "Gaussian blur spreads beyond source geometry and respects the filter region" {
    const img = try testSvg("<defs><filter id='blur' filterUnits='userSpaceOnUse' x='-20' y='0' width='27' height='32'><feGaussianBlur stdDeviation='2'/></filter></defs><g filter='url(#blur)'><rect x='-6' y='2' width='10' height='28' fill='white'/></g>");
    defer t.allocator.free(img);
    const inside = pixel(img, 32, 1, 16)[3];
    const outside = pixel(img, 32, 5, 16)[3];
    try t.expect(inside > 180 and inside < 255);
    try t.expect(outside > 10 and outside < 100);
    try t.expectEqual(@as(u8, 0), pixel(img, 32, 7, 16)[3]);
}
test "stroke caps, corner joins and dashed lines have distinct coverage" {
    const cap = "<path d='M6 6h12' fill='none' stroke='currentColor' stroke-width='6' stroke-linecap='";
    const butt = try testSvg(cap ++ "butt'/>");
    defer t.allocator.free(butt);
    const round = try testSvg(cap ++ "round'/>");
    defer t.allocator.free(round);
    const square = try testSvg(cap ++ "square'/>");
    defer t.allocator.free(square);
    try t.expectEqual(@as(u8, 0), pixel(butt, 32, 3, 3)[3]);
    try t.expectEqual(@as(u8, 255), pixel(square, 32, 3, 3)[3]);
    try t.expect(pixel(round, 32, 3, 3)[3] < 100);
    try t.expect(pixel(round, 32, 3, 5)[3] > 180);
    const corner = "<path d='M4 12h8v12' fill='none' stroke='white' stroke-width='8' stroke-linejoin='";
    const miter = try testSvg(corner ++ "miter'/>");
    defer t.allocator.free(miter);
    const bevel = try testSvg(corner ++ "bevel'/>");
    defer t.allocator.free(bevel);
    try t.expectEqual(@as(u8, 255), pixel(miter, 32, 15, 8)[3]);
    try t.expectEqual(@as(u8, 0), pixel(bevel, 32, 15, 8)[3]);
    const dashed = try testSvg("<line x2='32' y1='8' y2='8' stroke='white' stroke-width='4' stroke-dasharray='4 3'/>");
    defer t.allocator.free(dashed);
    try t.expectEqual(@as(u8, 0), pixel(dashed, 32, 5, 8)[3]);
    try t.expectEqual(@as(u8, 255), pixel(dashed, 32, 8, 8)[3]);
}
test "gradient spread, nonuniform gradientTransform and off-center radial focus" {
    const grad = "<linearGradient id='g' gradientUnits='userSpaceOnUse' x2='4' gradientTransform='translate(1 0) scale(2)' spreadMethod='";
    const ends = "'><stop stop-color='#f00'/><stop offset='100%' stop-color='#00f'/></linearGradient><rect width='32' height='32' fill='url(#g)'/>";
    const repeat = try testSvg(grad ++ "repeat" ++ ends);
    defer t.allocator.free(repeat);
    try t.expectEqual(pixel(repeat, 32, 2, 12), pixel(repeat, 32, 10, 12));
    const reflect = try testSvg(grad ++ "reflect" ++ ends);
    defer t.allocator.free(reflect);
    try t.expectEqual(pixel(reflect, 32, 2, 12), pixel(reflect, 32, 15, 12));
    const radial = try testSvg("<radialGradient id='g' cx='.5' cy='.5' r='.5' fx='.25'><stop stop-color='#fff'/><stop offset='1' stop-color='#000'/></radialGradient><rect width='32' height='32' fill='url(#g)'/>");
    defer t.allocator.free(radial);
    try t.expect(pixel(radial, 32, 8, 16)[0] > 240);
    try t.expect(pixel(radial, 32, 25, 16)[0] < 120);
}
test "brand matching follows Unicode simple lowercase and space trimming" {
    defer logos.releaseThreadStorage();
    try t.expectEqualStrings("openai", logos.aiBrandSlug("　PROV: codex "));
    try t.expectEqualStrings("kimi", logos.aiBrandSlug("KIMI"));
    const custom = logos.aiBrandSlug("ÉCOLE");
    _ = logos.aiBrandSlug("Second-Custom-Provider");
    try t.expectEqualStrings("école", custom);
    try t.expectEqualStrings("claude", logos.modelBrandSlug("", "　FABLE　"));
}
fn renderIsolatedIcon(a: std.mem.Allocator) !void {
    const data = "<svg viewBox='0 0 8 8'><defs><clipPath id='clip'><circle cx='4' cy='4' r='4'/></clipPath><filter id='soft'><feGaussianBlur stdDeviation='.4'/></filter></defs><g clip-path='url(#clip)' opacity='.7'><path filter='url(#soft)' d='M0 0h8v8H0z' fill='#fa3'/></g></svg>";
    const mask = try svg.rasterizeAlphaMask(a, data, 8, 8);
    defer a.free(mask);
    try t.expect(mask[4 * 8 + 4] > 0);
}
test "all offscreen filter, subpath and mask allocations unwind on failure" {
    try t.checkAllAllocationFailures(t.allocator, renderIsolatedIcon, .{});
}
test "partial-color brands apply the caller's currentColor alongside official pigments" {
    const light = try logos.rasterizeBrand(t.allocator, "aws", true, 32, .{ 16, 32, 48, 255 });
    defer t.allocator.free(light.rgba);
    const dark = try logos.rasterizeBrand(t.allocator, "aws", true, 32, white);
    defer t.allocator.free(dark.rgba);
    try t.expect(light.colored and dark.colored);
    var themed = false;
    var invariant = false;
    for (0..1024) |i| {
        const src = light.rgba[4 * i ..][0..4];
        const other = dark.rgba[4 * i ..][0..4];
        if (src[3] == 255 and std.mem.eql(u8, src, &.{ 16, 32, 48, 255 }) and std.mem.eql(u8, other, &white)) themed = true;
        if (src[3] == 255 and src[0] > src[2] and std.mem.eql(u8, src, other)) invariant = true;
    }
    try t.expect(themed and invariant);
}
