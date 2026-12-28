//! Syntax-highlighted code preview card for `.read` tool inspections.
//! Follows Kephal's `design.md` code card tokens, concentric radius, tabular
//! line-number gutter, and bounded virtual scrolling.
const std = @import("std");
const b = @import("mod.zig");
const stream = @import("stream_pacer.zig");
const syntax = b.rich.syntax;
const A = std.mem.Allocator;
const rect = b.rect;

pub const ReadCardInfo = struct {
    path: []const u8 = "",
    start_line: usize = 0,
    end_line: usize = 0,
    exit_code: ?i64 = null,
    live: bool = false,
};

pub const CodeLine = struct {
    number: usize,
    text: []const u8,
};

pub const ParsedCode = struct {
    lines: []const CodeLine,
    copy_text: []const u8,
    first_line: usize,
    last_line: usize,
    max_line_num: usize,
    truncated: bool,
};

pub const CachedRow = struct {
    num_line: b.ui.text.ShapedLine,
    code_line: ?b.ui.text.ShapedLine = null,
    is_single: bool = false,
};

pub const CachedCard = struct {
    sig: u64,
    deferred: bool = false,
    touched: u64,
    arena: std.heap.ArenaAllocator,
    parsed: ParsedCode,
    states: []const syntax.LineState,
    row_heights: []const f32,
    shaped_rows: []?CachedRow,
    total_rows_h: f32,
    gutter_w: f32,
    code_offset: f32,
    code_w: f32,
    char_w: f32,
    needs_scroll: bool,
    body_h: f32,
    footer_h: f32,
    total_h: f32,

    pub fn deinit(self: *CachedCard) void {
        for (self.shaped_rows) |*slot| {
            if (slot.*) |*row| {
                row.num_line.deinit();
                if (row.code_line) |*cl| cl.deinit();
                slot.* = null;
            }
        }
        self.arena.deinit();
    }
};

pub const Cache = struct {
    entries: std.AutoHashMapUnmanaged(u64, CachedCard) = .empty,

    /// A deferred inspection owns its parsed code and shaped rows only
    /// while mounted. Closing a step or folding its parent skips its paint.
    pub fn releaseHidden(self: *Cache, serial: u64) void {
        var it = self.entries.iterator();
        while (it.next()) |kv| {
            if (kv.value_ptr.deferred and kv.value_ptr.touched != serial) {
                kv.value_ptr.deinit();
                self.entries.removeByPtr(kv.key_ptr);
            }
        }
    }

    pub fn clear(self: *Cache) void {
        var it = self.entries.valueIterator();
        while (it.next()) |v| v.deinit();
        self.entries.clearRetainingCapacity();
    }

    pub fn deinit(self: *Cache, a: A) void {
        self.clear();
        self.entries.deinit(a);
    }
};

const PrefixKind = enum {
    claude_arrow, // "   10→code"
    tab_num, // "    10\tcode"
    pipe_num, // "00001| code"
    colon_num, // "10: code"
};

const PrefixMatch = struct {
    number: usize,
    rest: []const u8,
    zero_padded_5: bool = false,
};

fn matchPrefix(line: []const u8, kind: PrefixKind) ?PrefixMatch {
    var i: usize = 0;
    while (i < line.len and line[i] == ' ') i += 1;
    const digit_start = i;
    while (i < line.len and std.ascii.isDigit(line[i])) i += 1;
    const digit_len = i - digit_start;
    if (digit_len == 0 or digit_len > 7) return null;
    const num = std.fmt.parseInt(usize, line[digit_start..i], 10) catch return null;
    if (num == 0) return null;
    const rest = line[i..];
    return switch (kind) {
        .claude_arrow => if (std.mem.startsWith(u8, rest, "\xe2\x86\x92"))
            .{ .number = num, .rest = rest[3..] }
        else
            null,
        .tab_num => if (rest.len > 0 and rest[0] == '\t')
            .{ .number = num, .rest = rest[1..] }
        else
            null,
        .pipe_num => if (rest.len > 0 and rest[0] == '|')
            .{
                .number = num,
                .rest = if (rest.len > 1 and rest[1] == ' ') rest[2..] else rest[1..],
                .zero_padded_5 = digit_len == 5 and line[digit_start] == '0',
            }
        else
            null,
        .colon_num => if (std.mem.startsWith(u8, rest, ": "))
            .{ .number = num, .rest = rest[2..] }
        else if (rest.len == 1 and rest[0] == ':')
            .{ .number = num, .rest = "" }
        else
            null,
    };
}

fn isLeadingReadBanner(line: []const u8) bool {
    const t = std.mem.trim(u8, line, " \t");
    if (t.len < 15) return false;
    if (!std.ascii.startsWithIgnoreCase(t, "showing lines ")) return false;
    var i: usize = "showing lines ".len;
    const d0 = i;
    while (i < t.len and std.ascii.isDigit(t[i])) i += 1;
    if (i == d0 or i >= t.len or t[i] != '-') return false;
    i += 1;
    const d1 = i;
    while (i < t.len and std.ascii.isDigit(t[i])) i += 1;
    return i > d1;
}

fn isTrailingReadFooter(line: []const u8) enum { none, end_of_file, truncated } {
    const t = std.mem.trim(u8, line, " \t");
    if (t.len == 0) return .none;
    if (std.mem.eql(u8, t, "\xe2\x80\xa6") or std.mem.eql(u8, t, "...")) return .truncated;
    if (std.ascii.startsWithIgnoreCase(t, "(end of file")) return .end_of_file;
    if (std.ascii.startsWithIgnoreCase(t, "(file has more lines") or
        std.ascii.startsWithIgnoreCase(t, "(truncated") or
        std.ascii.startsWithIgnoreCase(t, "[truncated") or
        std.ascii.startsWithIgnoreCase(t, "... ("))
    {
        return .truncated;
    }
    return .none;
}

fn detectPrefixKind(raw_lines: []const []const u8, had_banner: bool) ?PrefixKind {
    var non_empty: usize = 0;
    for (raw_lines) |l| {
        if (l.len > 0) non_empty += 1;
    }
    if (non_empty == 0) return null;
    for ([_]PrefixKind{ .claude_arrow, .tab_num, .pipe_num, .colon_num }) |kind| {
        var matched: usize = 0;
        var prev_num: usize = 0;
        var all_consecutive = true;
        var has_zero_padded = false;
        var ok = true;
        for (raw_lines) |l| {
            if (l.len == 0) continue;
            const m = matchPrefix(l, kind) orelse {
                ok = false;
                break;
            };
            if (matched > 0) {
                if (m.number <= prev_num) {
                    ok = false;
                    break;
                }
                if (m.number != prev_num + 1) all_consecutive = false;
            }
            if (m.zero_padded_5) has_zero_padded = true;
            prev_num = m.number;
            matched += 1;
        }
        if (!ok or matched == 0) continue;
        // Require stronger evidence for generic punctuation delimiters so real
        // code/JSON/YAML lines are never stripped by mistake.
        if (kind == .colon_num and ((!had_banner and matched < 2) or !all_consecutive)) continue;
        if (kind == .pipe_num and matched < 2 and !has_zero_padded) continue;
        return kind;
    }
    return null;
}

/// Splits read output into numbered code lines, stripping consistent runtime
/// line-number prefixes (Claude `→`/`\t`, OpenCode `00001|`, AGY `N: `) when
/// present so syntax highlighting and Copy work on pure source code.
pub fn parseLines(a: A, raw_in: []const u8, default_start: usize, truncated_in: bool) !ParsedCode {
    var truncated = truncated_in;
    var text = raw_in;
    if (text.len > 0 and text[text.len - 1] == '\n') {
        text = text[0 .. text.len - 1];
        if (text.len > 0 and text[text.len - 1] == '\r') text = text[0 .. text.len - 1];
    }
    if (text.len == 0) {
        return .{
            .lines = &.{},
            .copy_text = "",
            .first_line = default_start,
            .last_line = default_start,
            .max_line_num = @max(1, default_start),
            .truncated = truncated,
        };
    }

    var raw_list: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        try raw_list.append(a, std.mem.trimEnd(u8, line, "\r"));
    }

    // Strip a leading runtime banner (e.g. AGY `Showing lines 5730-5780 of 6528`)
    // before detecting numbered prefixes so it neither blocks detection nor shifts
    // gutter line numbers by +1.
    var start_idx: usize = 0;
    var had_banner = false;
    if (raw_list.items.len >= 2 and isLeadingReadBanner(raw_list.items[0])) {
        if (std.ascii.findIgnoreCase(raw_list.items[0], "truncat") != null) truncated = true;
        start_idx = 1;
        had_banner = true;
        if (start_idx + 1 < raw_list.items.len and raw_list.items[start_idx].len == 0 and
            detectPrefixKind(raw_list.items[start_idx + 1 ..], true) != null)
        {
            start_idx += 1;
        }
    }

    // Strip trailing runtime truncation / end-of-file markers emitted after code lines.
    var end_idx: usize = raw_list.items.len;
    while (end_idx > start_idx + 1) {
        const tail = raw_list.items[end_idx - 1];
        if (tail.len == 0 and end_idx - 2 > start_idx and isTrailingReadFooter(raw_list.items[end_idx - 2]) != .none) {
            end_idx -= 1;
            continue;
        }
        switch (isTrailingReadFooter(tail)) {
            .none => break,
            .end_of_file => {
                if (detectPrefixKind(raw_list.items[start_idx .. end_idx - 1], had_banner) == null) break;
                end_idx -= 1;
            },
            .truncated => {
                if (!std.mem.eql(u8, std.mem.trim(u8, tail, " \t"), "\xe2\x80\xa6") and
                    detectPrefixKind(raw_list.items[start_idx .. end_idx - 1], had_banner) == null) break;
                end_idx -= 1;
                truncated = true;
            },
        }
    }
    // Trim blank spacer lines left directly before a stripped runtime footer.
    while (end_idx < raw_list.items.len and end_idx > start_idx + 1 and raw_list.items[end_idx - 1].len == 0) {
        end_idx -= 1;
    }

    const raw_slice = raw_list.items[start_idx..end_idx];
    const prefix_kind = detectPrefixKind(raw_slice, had_banner);
    const out = try a.alloc(CodeLine, raw_slice.len);
    const base_start = @max(@as(usize, 1), default_start);
    var last_num: usize = base_start;
    var max_num: usize = base_start;

    if (prefix_kind) |kind| {
        var clean_parts: std.ArrayList([]const u8) = .empty;
        for (raw_slice, 0..) |l, i| {
            if (matchPrefix(l, kind)) |m| {
                out[i] = .{ .number = m.number, .text = m.rest };
                last_num = m.number;
            } else {
                const n = if (i == 0) base_start else last_num +| 1;
                out[i] = .{ .number = n, .text = l };
                last_num = n;
            }
            if (out[i].number > max_num) max_num = out[i].number;
            try clean_parts.append(a, out[i].text);
        }
        const copy_clean = try std.mem.join(a, "\n", clean_parts.items);
        return .{
            .lines = out,
            .copy_text = copy_clean,
            .first_line = out[0].number,
            .last_line = out[out.len - 1].number,
            .max_line_num = max_num,
            .truncated = truncated,
        };
    }

    for (raw_slice, 0..) |l, i| {
        const n = base_start +| i;
        out[i] = .{ .number = n, .text = l };
        if (n > max_num) max_num = n;
    }
    const copy_plain = if (start_idx == 0 and end_idx == raw_list.items.len)
        text
    else
        try std.mem.join(a, "\n", raw_slice);
    return .{
        .lines = out,
        .copy_text = copy_plain,
        .first_line = out[0].number,
        .last_line = out[out.len - 1].number,
        .max_line_num = max_num,
        .truncated = truncated,
    };
}

/// True when `path` points to a raster image extension that should be rendered
/// as a visual preview rather than a line-numbered source code card.
pub fn isRasterImagePath(path: []const u8) bool {
    const clean = stripRangeSuffix(path);
    const end = std.mem.indexOfAny(u8, clean, "?#") orelse clean.len;
    const ext = std.fs.path.extension(clean[0..end]);
    for ([_][]const u8{ ".png", ".jpg", ".jpeg", ".webp", ".gif", ".bmp", ".ico" }) |s| {
        if (std.ascii.eqlIgnoreCase(ext, s)) return true;
    }
    return false;
}

/// True when a `.read` tool step read an image (either a raster image file or
/// a binary image notice such as AGY's `Showing binary file of type image/...`).
pub fn isImageRead(path: []const u8, raw_output: []const u8) bool {
    if (isRasterImagePath(path)) return true;
    const trimmed = std.mem.trim(u8, raw_output, " \t\r\n");
    if (std.ascii.startsWithIgnoreCase(trimmed, "showing binary file of type image/")) return true;
    return false;
}

fn imageFormatLabel(a: A, path: []const u8) ![]const u8 {
    const clean = stripRangeSuffix(path);
    const end = std.mem.indexOfAny(u8, clean, "?#") orelse clean.len;
    const ext = std.fs.path.extension(clean[0..end]);
    if (ext.len <= 1 or ext.len > 6) return "";
    const out = try a.alloc(u8, ext.len - 1);
    for (ext[1..], out) |ch, *dst| dst.* = std.ascii.toUpper(ch);
    return out;
}

/// Paints an inline image preview with click-to-lightbox zoom and folder reveal
/// for `.read` tool steps that inspected an image file.
pub fn paintReadImage(
    f: *b.Frame,
    key: u64,
    r: b.R,
    resolved_path: []const u8,
    display_name: []const u8,
    live: bool,
) !f32 {
    const c = f.c;
    const a = c.temp();
    const img_key = b.keyId(key, "read.img");
    const tex = if (f.s.images) |*cache| try cache.get(c, resolved_path, .full) else null;

    if (tex) |t| {
        const ow = @max(@as(f32, 1), b.num(t.original_width));
        const oh = @max(@as(f32, 1), b.num(t.original_height));
        const compact = ow <= 260 and oh <= 44;
        const max_w: f32 = @min(r.w, if (compact) @as(f32, 260) else 480);
        const max_h: f32 = if (compact) 44 else 320;
        const scale = @min(@as(f32, 1), @min(max_w / ow, max_h / oh));
        const img_w = @max(@as(f32, 24), ow * scale);
        const img_h = @max(@as(f32, 24), oh * scale);
        const radius: f32 = if (compact) 6 else 10;
        const img_box = rect(r.x, r.y, img_w, img_h);

        const lb = &f.s.lightbox;
        if (lb.open and lb.origin_key == img_key) {
            lb.origin_rect = img_box;
        } else if (lb.closing_active and lb.closing_origin_key == img_key and lb.closing_origin_rect != null) {
            lb.closing_origin_rect = img_box;
        }

        const hit = try c.control(img_key, img_box, true);
        if (hit.clicked) {
            const title = b.fallback(display_name, std.fs.path.basename(resolved_path));
            lb.openImageFrom(resolved_path, title, img_box, radius, img_key, t.size_bytes);
            lb.setOpenInput(c.focus_visible);
            c.requestFrame();
        }

        if (!lb.isOriginHidden(img_key, c.scheduler.reduce_motion)) {
            const press = try c.tween(b.keyId(img_key, "press"), if (hit.pressed and !c.scheduler.reduce_motion) 1 else 0, 0.14, .easeOut);
            const box = img_box.inset(.symmetric(img_box.w * 0.02 * press, img_box.h * 0.02 * press));
            const bg = if (!c.palette.dark and c.palette.preset == .spring_missive)
                b.ui.theme.withAlpha(c.palette.panel_opaque, 0.92)
            else
                c.palette.surface_raised;
            try c.box(box, radius, bg);
            const rev = try b.image_lightbox.stepImageReveal(c, img_key, t);
            if (rev.scale > 1.0005) {
                try c.scene.pushClip(c.pixels(box), radius * c.scale);
                defer c.scene.popClip() catch unreachable;
                const img_first = c.scene.items.items.len;
                const img_clip = c.scene.clips.items.len;
                try c.scene.image(c.pixels(box), 0, t.handle, .{ 0, 0, 1, 1 }, t.handle);
                b.image_lightbox.applyImageReveal(c, img_first, img_clip, box, rev, true);
            } else {
                const img_first = c.scene.items.items.len;
                const img_clip = c.scene.clips.items.len;
                try c.scene.image(c.pixels(box), radius * c.scale, t.handle, .{ 0, 0, 1, 1 }, t.handle);
                b.image_lightbox.applyImageReveal(c, img_first, img_clip, box, rev, false);
            }
            const rim = if (hit.hovered or (hit.focused and c.focus_visible)) c.palette.accent else c.palette.border_subtle;
            try c.border(box, radius, @splat(0), rim, 1);
            if (hit.hovered and box.w >= 34 and box.h >= 34) {
                const zoom = rect(box.right() - 34, box.y + 8, 26, 26);
                try c.box(zoom, 7, b.ui.theme.rgba(15, 23, 42, 0.72));
                try c.icon(.maximize_2, zoom.inset(.all(6.5)), b.ui.theme.hex(0xffffff));
            }
        }

        // Compact footer with natural dimensions + reveal-in-folder action.
        const footer_h: f32 = 22;
        const footer_w = @min(r.w, @max(img_box.w, 200));
        const footer = rect(r.x, img_box.bottom() + 4, footer_w, footer_h);
        var left_right = footer.right();
        if (resolved_path.len > 0) {
            const caption = f.s.tr("Show in folder", "打开目录");
            const btn_w = 28 + try b.textWidth(c, caption, 11.5, .medium);
            const icon_only = footer.w < btn_w + 84;
            const action = rect(footer.right() - (if (icon_only) @as(f32, 22) else btn_w), footer.y, if (icon_only) 22 else btn_w, footer_h);
            const rev_hit = try c.control(b.keyId(key, "read.reveal"), action, true);
            if (rev_hit.clicked) try f.emit(.{ .reveal_link = resolved_path });
            if (rev_hit.hovered or (rev_hit.focused and c.focus_visible)) try c.box(action, 6, c.palette.surface_hover);
            const ink = if (rev_hit.hovered or rev_hit.focused) c.palette.accent else c.palette.text_muted;
            try c.icon(.folder_open, rect(action.x + 5, action.y + 5, 12, 12), ink);
            if (!icon_only) try c.labelWeight(rect(action.x + 21, footer.y, action.w - 23, footer_h), caption, 11.5, .medium, ink, false);
            if (icon_only and rev_hit.hovered) try b.w.tooltip(c, action, caption);
            left_right = action.x - 6;
        }
        const fmt_tag = try imageFormatLabel(a, b.fallback(display_name, resolved_path));
        const meta = if (fmt_tag.len > 0)
            try std.fmt.allocPrint(a, "{d} × {d} · {s}", .{ t.original_width, t.original_height, fmt_tag })
        else
            try std.fmt.allocPrint(a, "{d} × {d}", .{ t.original_width, t.original_height });
        if (left_right > footer.x + 12) {
            try drawTnumCentered(c, rect(footer.x + 2, footer.y, left_right - footer.x - 2, footer_h), meta, 11.5, .regular, false, c.palette.text_subtle, false);
        }
        return img_box.h + 4 + footer_h;
    }

    // Loading or unavailable fallback chip (never renders a 1-line binary text code block).
    const loading = live or (f.s.images != null and f.s.images.?.isInFlight(resolved_path, .full));
    if (loading) try b.image_lightbox.markImageLoading(c, img_key);
    const chip_h: f32 = 34;
    const chip_w = @min(r.w, 360);
    const chip = rect(r.x, r.y, chip_w, chip_h);
    const light_spring = !c.palette.dark and c.palette.preset == .spring_missive;
    const chip_bg = if (light_spring) b.ui.theme.withAlpha(c.palette.panel_opaque, 0.92) else c.palette.surface;
    try c.border(chip, 9, chip_bg, c.palette.border_subtle, 1);
    if (loading) try b.image_lightbox.paintLoadingSheen(c, chip, 9, true);
    const icon_r = rect(chip.x + 10, chip.y + (chip_h - 14) / 2, 14, 14);
    if (display_name.len > 0) try c.fileIcon(display_name, icon_r) else try c.icon(.image, icon_r, c.palette.icon_muted);

    var right = chip.right() - 8;
    if (!loading and resolved_path.len > 0) {
        const caption = f.s.tr("Show in folder", "打开目录");
        const rev_r = rect(right - 22, chip.y + (chip_h - 22) / 2, 22, 22);
        const rev_hit = try c.control(b.keyId(key, "read.reveal"), rev_r, true);
        if (rev_hit.clicked) try f.emit(.{ .reveal_link = resolved_path });
        if (rev_hit.hovered or (rev_hit.focused and c.focus_visible)) try c.box(rev_r, 6, c.palette.surface_hover);
        try c.icon(.folder_open, rect(rev_r.x + 5, rev_r.y + 5, 12, 12), if (rev_hit.hovered) c.palette.accent else c.palette.icon_muted);
        if (rev_hit.hovered) try b.w.tooltip(c, rev_r, caption);
        right = rev_r.x - 6;
    }
    const label_x = icon_r.right() + 8;
    const status_msg = if (loading)
        f.s.tr("Loading image…", "正在加载图片…")
    else if (display_name.len > 0)
        try std.fmt.allocPrint(a, "{s} · {s}", .{ display_name, f.s.tr("Image unavailable", "无法加载图片") })
    else
        f.s.tr("Image unavailable", "无法加载图片");
    if (right > label_x + 8) {
        try c.label(rect(label_x, chip.y, right - label_x, chip_h), status_msg, 12, c.palette.text_muted, false);
    }
    return chip_h;
}

/// Strips a trailing ` L2910-L2974` or ` L2910` range suffix from a display target.
pub fn stripRangeSuffix(target: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, target, " \t\r\n");
    const space = std.mem.lastIndexOfScalar(u8, trimmed, ' ') orelse return trimmed;
    const tail = trimmed[space + 1 ..];
    if (tail.len >= 2 and tail[0] == 'L' and std.ascii.isDigit(tail[1])) {
        return std.mem.trimEnd(u8, trimmed[0..space], " \t");
    }
    return trimmed;
}

pub fn languageLabel(lang: syntax.Language, path: []const u8) []const u8 {
    return switch (lang) {
        .zig => "zig",
        .go => "go",
        .gomod => "go.mod",
        .typescript => "ts",
        .javascript => "js",
        .tsx => "tsx",
        .jsx => "jsx",
        .vue => "vue",
        .svelte => "svelte",
        .python => "py",
        .rust => "rs",
        .c => "c",
        .cpp => "cpp",
        .objc => "objc",
        .csharp => "cs",
        .fsharp => "fs",
        .java => "java",
        .kotlin => "kt",
        .scala => "scala",
        .groovy => "groovy",
        .swift => "swift",
        .dart => "dart",
        .ruby => "rb",
        .php => "php",
        .lua => "lua",
        .perl => "pl",
        .r => "r",
        .elixir => "ex",
        .erlang => "erl",
        .haskell => "hs",
        .ocaml => "ml",
        .clojure => "clj",
        .nix => "nix",
        .solidity => "sol",
        .shader => "shader",
        .assembly => "asm",
        .graphql => "gql",
        .prisma => "prisma",
        .proto => "proto",
        .hcl => "hcl",
        .cmake => "cmake",
        .makefile => "make",
        .dockerfile => "docker",
        .json => "json",
        .yaml => "yaml",
        .toml => "toml",
        .ini => "ini",
        .sql => "sql",
        .sh => "sh",
        .powershell => "ps1",
        .batch => "bat",
        .vim => "vim",
        .html => "html",
        .css => "css",
        .scss => "scss",
        .latex => "tex",
        .mermaid => "mmd",
        .csv => "csv",
        .log => "log",
        .diff => "diff",
        .markdown => "md",
        .plain => blk: {
            const name = stripRangeSuffix(path);
            const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse break :blk "";
            const ext = name[dot + 1 ..];
            if (ext.len == 0 or ext.len > 8) break :blk "";
            for (ext) |ch| if (!std.ascii.isAlphanumeric(ch)) break :blk "";
            break :blk ext;
        },
    };
}

fn expandTabs(a: A, line: []const u8) ![]const u8 {
    const tab_count = std.mem.count(u8, line, "\t");
    if (tab_count == 0) return line;
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(a, line.len + tab_count * 3);
    var col: usize = 0;
    for (line) |ch| {
        if (ch == '\t') {
            const spaces = 4 - (col % 4);
            for (0..spaces) |_| try out.append(a, ' ');
            col += spaces;
        } else {
            try out.append(a, ch);
            col += 1;
        }
    }
    return out.items;
}

fn buildMergedSpans(
    a: A,
    c: *b.C,
    lang: syntax.Language,
    line: []const u8,
    state: *syntax.LineState,
    spec: b.ui.text.FontSpec,
) ![]b.ui.text.InlineSpan {
    const tokens = try syntax.tokenizeLine(a, lang, line, state);
    if (tokens.len == 0) return &.{};
    var spans: std.ArrayList(b.ui.text.InlineSpan) = .empty;
    try spans.ensureTotalCapacity(a, tokens.len);
    for (tokens) |tok| {
        if (tok.len == 0) continue;
        const color = c.palette.codeInk(tok.kind);
        if (spans.items.len > 0) {
            const prev = &spans.items[spans.items.len - 1];
            const prev_end = @intFromPtr(prev.text.ptr) - @intFromPtr(line.ptr) + prev.text.len;
            if (prev_end == tok.start and std.meta.eql(prev.color, color)) {
                prev.text = line[prev_end - prev.text.len .. tok.start + tok.len];
                continue;
            }
        }
        try spans.append(a, .{
            .text = line[tok.start..][0..tok.len],
            .spec = spec,
            .color = color,
        });
    }
    return spans.items;
}

fn isPureAscii(s: []const u8) bool {
    for (s) |ch| if (ch >= 0x80) return false;
    return true;
}

fn scaleAlpha(col: b.w.Color, factor: f32) b.w.Color {
    return b.ui.theme.withAlpha(col, col[3] * factor);
}

fn countDigits(n: usize) usize {
    var v = n;
    var d: usize = 1;
    while (v >= 10) : (v /= 10) d += 1;
    return d;
}

const RowPainter = struct {
    lines: []const CodeLine,
    states: []const syntax.LineState,
    row_heights: []const f32,
    shaped_rows: []?CachedRow,
    lang: syntax.Language,
    gutter_w: f32,
    code_offset: f32,
    code_w: f32,
    base_row_h: f32,
    char_w: f32,
    code_spec: b.ui.text.FontSpec,
    num_spec: b.ui.text.FontSpec,

    fn paintVirtualRow(c: *b.C, i: usize, r: b.R) !void {
        const self: *const RowPainter = @ptrCast(@alignCast(c.user_data.?));
        try self.draw(c, i, r);
    }

    fn draw(self: *const RowPainter, c: *b.C, i: usize, rr: b.R) !void {
        if (rr.intersect(c.layer.clip).isEmpty()) return;
        const line = self.lines[i];
        const a = c.temp();
        const num_ink = b.ui.theme.withAlpha(c.palette.text_subtle, c.palette.text_subtle[3] * 0.80);
        const code_x = rr.x + self.code_offset;

        if (self.shaped_rows[i]) |cached| {
            const num_need_clip = cached.num_line.width > (self.gutter_w - 11) * c.scale;
            if (cached.is_single) {
                if (cached.code_line) |shaped| {
                    const baseline = (rr.y + self.base_row_h / 2) * c.scale + (shaped.ascent - shaped.descent) / 2;
                    if (num_need_clip) try c.scene.pushClip(c.pixels(rect(rr.x + 2, rr.y, @max(0, self.gutter_w - 6), rr.h)), 0);
                    try cached.num_line.emit(c.scene, (rr.x + self.gutter_w - 9) * c.scale - cached.num_line.width, baseline, num_ink);
                    if (num_need_clip) try c.scene.popClip();
                    const code_need_clip = shaped.width > (self.code_w + 2) * c.scale;
                    if (code_need_clip) try c.scene.pushClip(c.pixels(rect(code_x - 1, rr.y, self.code_w + 4, rr.h)), 0);
                    try shaped.emit(c.scene, code_x * c.scale, baseline, c.palette.text);
                    if (code_need_clip) try c.scene.popClip();
                    return;
                } else {
                    const num_baseline = (rr.y + self.base_row_h / 2) * c.scale + (cached.num_line.ascent - cached.num_line.descent) / 2;
                    if (num_need_clip) try c.scene.pushClip(c.pixels(rect(rr.x + 2, rr.y, @max(0, self.gutter_w - 6), rr.h)), 0);
                    try cached.num_line.emit(c.scene, (rr.x + self.gutter_w - 9) * c.scale - cached.num_line.width, num_baseline, num_ink);
                    if (num_need_clip) try c.scene.popClip();
                    return;
                }
            }
        }

        const num_str = try std.fmt.allocPrint(a, "{d}", .{line.number});
        var num_shaped = try c.text.shapeSingleLine(num_str, self.num_spec);
        var num_owned = true;
        defer if (num_owned) num_shaped.deinit();

        const num_need_clip = num_shaped.width > (self.gutter_w - 11) * c.scale;
        if (line.text.len == 0) {
            const num_baseline = (rr.y + self.base_row_h / 2) * c.scale + (num_shaped.ascent - num_shaped.descent) / 2;
            if (num_need_clip) try c.scene.pushClip(c.pixels(rect(rr.x + 2, rr.y, @max(0, self.gutter_w - 6), rr.h)), 0);
            try num_shaped.emit(c.scene, (rr.x + self.gutter_w - 9) * c.scale - num_shaped.width, num_baseline, num_ink);
            if (num_need_clip) try c.scene.popClip();
            self.shaped_rows[i] = .{ .num_line = num_shaped, .code_line = null, .is_single = true };
            num_owned = false;
            return;
        }
        const expanded = try expandTabs(a, line.text);
        var st = self.states[i];
        const spans = try buildMergedSpans(a, c, self.lang, expanded, &st, self.code_spec);
        if (spans.len == 0) {
            const num_baseline = (rr.y + self.base_row_h / 2) * c.scale + (num_shaped.ascent - num_shaped.descent) / 2;
            if (num_need_clip) try c.scene.pushClip(c.pixels(rect(rr.x + 2, rr.y, @max(0, self.gutter_w - 6), rr.h)), 0);
            try num_shaped.emit(c.scene, (rr.x + self.gutter_w - 9) * c.scale - num_shaped.width, num_baseline, num_ink);
            if (num_need_clip) try c.scene.popClip();
            self.shaped_rows[i] = .{ .num_line = num_shaped, .code_line = null, .is_single = true };
            num_owned = false;
            return;
        }

        const fits_single = isPureAscii(expanded) and @as(f32, @floatFromInt(expanded.len)) * self.char_w <= self.code_w - 1.5;
        if (fits_single) {
            var shaped = try c.text.shapeInline(spans);
            var code_owned = true;
            defer if (code_owned) shaped.deinit();
            const baseline = (rr.y + self.base_row_h / 2) * c.scale + (shaped.ascent - shaped.descent) / 2;
            if (num_need_clip) try c.scene.pushClip(c.pixels(rect(rr.x + 2, rr.y, @max(0, self.gutter_w - 6), rr.h)), 0);
            try num_shaped.emit(c.scene, (rr.x + self.gutter_w - 9) * c.scale - num_shaped.width, baseline, num_ink);
            if (num_need_clip) try c.scene.popClip();
            const code_need_clip = shaped.width > (self.code_w + 2) * c.scale;
            if (code_need_clip) try c.scene.pushClip(c.pixels(rect(code_x - 1, rr.y, self.code_w + 4, rr.h)), 0);
            try shaped.emit(c.scene, code_x * c.scale, baseline, c.palette.text);
            if (code_need_clip) try c.scene.popClip();
            self.shaped_rows[i] = .{ .num_line = num_shaped, .code_line = shaped, .is_single = true };
            num_owned = false;
            code_owned = false;
            return;
        }

        var layout = try c.text.layoutInlineLines(a, spans, self.code_spec, @max(24, self.code_w) * c.scale, .word);
        defer layout.deinit();
        const text_h = layout.metrics.height / c.scale;
        const top_y = rr.y + @max(0, (rr.h - text_h) / 2);
        const first_baseline = top_y * c.scale + layout.metrics.ascent;
        if (num_need_clip) try c.scene.pushClip(c.pixels(rect(rr.x + 2, rr.y, @max(0, self.gutter_w - 6), rr.h)), 0);
        try num_shaped.emit(c.scene, (rr.x + self.gutter_w - 9) * c.scale - num_shaped.width, first_baseline, num_ink);
        if (num_need_clip) try c.scene.popClip();
        const code_need_clip = layout.metrics.width > (self.code_w + 2) * c.scale or text_h > rr.h + 1;
        if (code_need_clip) try c.scene.pushClip(c.pixels(rect(code_x - 1, rr.y, self.code_w + 4, rr.h)), 0);
        try layout.emitGlyphs(c.scene, code_x * c.scale, top_y * c.scale, c.palette.text);
        if (code_need_clip) try c.scene.popClip();
    }
};

/// Paints a `design.md`-compliant syntax-highlighted code card for a `.read`
/// tool step and returns its total height in logical DIP.
pub fn paintReadCode(
    f: *b.Frame,
    key: u64,
    r: b.R,
    info: ReadCardInfo,
    raw_text: []const u8,
    truncated_in: bool,
    reveal: ?*const stream.StreamReveal,
) !f32 {
    const c = f.c;
    const a = c.temp();
    const light_spring = !c.palette.dark and c.palette.preset == .spring_missive;
    const header_h: f32 = if (light_spring) 30 else 32;
    const radius: f32 = if (light_spring) 11 else 10;
    const base_row_h: f32 = 20;
    const body_pad_y: f32 = 6;
    const max_body_h: f32 = 320;

    const clean_path = stripRangeSuffix(info.path);
    const lang = syntax.normalizeLanguage(clean_path);
    const code_spec = b.ui.text.FontSpec{ .px = 12.5 * c.scale, .mono = true };
    const num_spec = b.ui.text.FontSpec{ .px = 11.5 * c.scale, .mono = true, .tnum = true, .liga = false };

    const width_q: i32 = @intFromFloat(@round(r.w * 4));
    const scale_q: i32 = @intFromFloat(@round(c.scale * 16));
    var sig_h = std.hash.Wyhash.init(0x52eadca4);
    sig_h.update(raw_text);
    const meta_sig = extern struct {
        start_line: usize,
        width_q: i32,
        scale_q: i32,
        lang: u32,
        flags: u32,
    }{
        .start_line = info.start_line,
        .width_q = width_q,
        .scale_q = scale_q,
        .lang = @backingInt(lang),
        .flags = (@as(u32, @intFromBool(truncated_in)) << 0) |
            (@as(u32, @intFromBool(light_spring)) << 1) |
            (@as(u32, @intFromBool(c.palette.dark)) << 2) |
            (@as(u32, @backingInt(c.palette.preset)) << 3),
    };
    sig_h.update(std.mem.asBytes(&meta_sig));
    const card_sig = sig_h.final();

    var cached_ptr: ?*CachedCard = null;
    if (f.s.timeline.read_cards.entries.getPtr(key)) |existing| {
        if (existing.sig == card_sig) {
            existing.touched = c.serial;
            cached_ptr = existing;
        }
    }

    if (cached_ptr == null) {
        const cache = &f.s.timeline.read_cards.entries;
        const max_cached_cards: usize = 32;
        while (cache.count() >= max_cached_cards and !cache.contains(key)) {
            var oldest_k: ?u64 = null;
            var oldest_t: u64 = std.math.maxInt(u64);
            var it = cache.iterator();
            while (it.next()) |kv| {
                if (kv.value_ptr.touched != c.serial and kv.value_ptr.touched < oldest_t) {
                    oldest_t = kv.value_ptr.touched;
                    oldest_k = kv.key_ptr.*;
                }
            }
            const victim = oldest_k orelse break;
            if (cache.fetchRemove(victim)) |gone| {
                var old_card = gone.value;
                old_card.deinit();
            }
        }
        var card_arena = std.heap.ArenaAllocator.init(f.s.allocator);
        errdefer card_arena.deinit();
        const ca = card_arena.allocator();
        const raw_owned = try ca.dupe(u8, raw_text);
        const parsed = try parseLines(ca, raw_owned, info.start_line, truncated_in);
        const footer_h: f32 = if (parsed.truncated and parsed.lines.len > 0) 24 else 0;

        if (parsed.lines.len == 0) {
            const body_h: f32 = 34;
            const total_h = 1 + header_h + 1 + body_h + 1;
            const slot = try cache.getOrPut(f.s.allocator, key);
            if (slot.found_existing) slot.value_ptr.deinit();
            slot.value_ptr.* = .{
                .sig = card_sig,
                .touched = c.serial,
                .arena = card_arena,
                .parsed = parsed,
                .states = &.{},
                .row_heights = &.{},
                .shaped_rows = &.{},
                .total_rows_h = 0,
                .gutter_w = 0,
                .code_offset = 0,
                .code_w = 0,
                .char_w = 0,
                .needs_scroll = false,
                .body_h = body_h,
                .footer_h = 0,
                .total_h = total_h,
            };
            cached_ptr = slot.value_ptr;
        } else {
            // Dynamic tabular gutter width so 4- or 5-digit line ranges (e.g. L2910-L2974) never clip.
            var sample_buf: [8]u8 = @splat('8');
            const digits = @min(sample_buf.len, countDigits(parsed.max_line_num));
            const digit_metrics = try c.text.measure(sample_buf[0..digits], num_spec, 0);
            const gutter_w: f32 = @max(36, @ceil(digit_metrics.width / c.scale) + 18);
            const code_offset: f32 = gutter_w + 11;
            const inner_w = @max(40, r.w - 2);
            const char_metrics = try c.text.measure("M", code_spec, 0);
            const char_w: f32 = @max(5.5, char_metrics.width / c.scale);

            // Pre-compute incremental syntax carry state before each line so virtual
            // scrolling jumps straight to any row with exact multi-line comment/string state.
            const states = try ca.alloc(syntax.LineState, parsed.lines.len);
            const row_heights = try ca.alloc(f32, parsed.lines.len);
            var carry: syntax.LineState = .{};
            // Any file with >= 16 lines already exceeds max_body_h at base_row_h; reserve
            // the scrollbar gutter on Pass 1 so we skip the redundant second layout pass.
            const guaranteed_scroll = @as(f32, @floatFromInt(parsed.lines.len)) * base_row_h + body_pad_y * 2 > max_body_h;
            var code_w: f32 = @max(32, inner_w - code_offset - @as(f32, if (guaranteed_scroll) 14 else 10));

            var total_rows_h: f32 = 0;
            for (parsed.lines, 0..) |line, i| {
                states[i] = carry;
                const expanded = try expandTabs(a, line.text);
                _ = try syntax.tokenizeLine(a, lang, expanded, &carry);
                if (expanded.len == 0 or (isPureAscii(expanded) and @as(f32, @floatFromInt(expanded.len)) * char_w <= code_w - 1.5)) {
                    row_heights[i] = base_row_h;
                } else {
                    var st_copy = states[i];
                    const spans = try buildMergedSpans(a, c, lang, expanded, &st_copy, code_spec);
                    var layout = try c.text.layoutInlineLines(a, spans, code_spec, @max(24, code_w) * c.scale, .word);
                    defer layout.deinit();
                    row_heights[i] = @max(base_row_h, @ceil(layout.metrics.height / c.scale) + 2);
                }
                total_rows_h += row_heights[i];
            }

            const needs_scroll = guaranteed_scroll or (total_rows_h + body_pad_y * 2 > max_body_h);
            if (needs_scroll and !guaranteed_scroll) {
                // Reserve `design.md` §5.3 scrollbarGutter (12 DIP) so the floating thumb never overlaps code.
                code_w = @max(32, inner_w - code_offset - 14);
                total_rows_h = 0;
                for (parsed.lines, 0..) |line, i| {
                    const expanded = try expandTabs(a, line.text);
                    if (expanded.len == 0 or (isPureAscii(expanded) and @as(f32, @floatFromInt(expanded.len)) * char_w <= code_w - 1.5)) {
                        row_heights[i] = base_row_h;
                    } else {
                        var st_copy = states[i];
                        const spans = try buildMergedSpans(a, c, lang, expanded, &st_copy, code_spec);
                        var layout = try c.text.layoutInlineLines(a, spans, code_spec, @max(24, code_w) * c.scale, .word);
                        defer layout.deinit();
                        row_heights[i] = @max(base_row_h, @ceil(layout.metrics.height / c.scale) + 2);
                    }
                    total_rows_h += row_heights[i];
                }
            }

            const body_h: f32 = if (needs_scroll) max_body_h else total_rows_h + body_pad_y * 2;
            const total_h: f32 = 1 + header_h + 1 + body_h + footer_h + 1;
            const shaped_rows = try ca.alloc(?CachedRow, parsed.lines.len);
            @memset(shaped_rows, null);
            const slot = try cache.getOrPut(f.s.allocator, key);
            if (slot.found_existing) slot.value_ptr.deinit();
            slot.value_ptr.* = .{
                .sig = card_sig,
                .touched = c.serial,
                .arena = card_arena,
                .parsed = parsed,
                .states = states,
                .row_heights = row_heights,
                .shaped_rows = shaped_rows,
                .total_rows_h = total_rows_h,
                .gutter_w = gutter_w,
                .code_offset = code_offset,
                .code_w = code_w,
                .char_w = char_w,
                .needs_scroll = needs_scroll,
                .body_h = body_h,
                .footer_h = footer_h,
                .total_h = total_h,
            };
            cached_ptr = slot.value_ptr;
        }
    }

    const card = cached_ptr.?;
    const parsed = card.parsed;
    const total_h = card.total_h;
    const frame = rect(r.x, r.y, r.w, total_h);
    if (frame.intersect(c.layer.clip).isEmpty()) return total_h;

    // Empty / live waiting state.
    if (parsed.lines.len == 0) {
        try paintCardChrome(f, key, frame, header_h, radius, light_spring, clean_path, lang, info, parsed);
        try c.scene.pushClip(c.pixels(frame.inset(.all(1))), (radius - 1) * c.scale);
        defer c.scene.popClip() catch unreachable;
        const body_y = frame.y + 1 + header_h + 1;
        if (info.live and f.s.stream_config.wait_figure) {
            try stream.paintWaitFigure(c, rect(frame.x + 12, body_y + 8, 18, 18), true);
        } else {
            const msg = if (info.live) f.s.tr("Reading…", "正在读取…") else f.s.tr("No output", "无输出");
            try c.labelStyled(rect(frame.x + 12, body_y, @max(0, frame.w - 24), card.body_h), msg, .{ .px = 12, .color = c.palette.text_subtle });
        }
        return total_h;
    }

    const gutter_w = card.gutter_w;
    const code_offset = card.code_offset;
    const code_w = card.code_w;
    const char_w = card.char_w;
    const states = card.states;
    const row_heights = card.row_heights;
    const needs_scroll = card.needs_scroll;
    const body_h = card.body_h;
    const footer_h = card.footer_h;

    try paintCardChrome(f, key, frame, header_h, radius, light_spring, clean_path, lang, info, parsed);

    // Concentric inner clip (`radius - 1`) per `design.md` §5.1.
    const inner = frame.inset(.all(1));
    try c.scene.pushClip(c.pixels(inner), (radius - 1) * c.scale);
    defer c.scene.popClip() catch unreachable;

    const body_rect = rect(inner.x, inner.y + header_h + 1, inner.w, body_h);
    // Subtle gutter tint + vertical hairline separating line numbers from code.
    const gutter_bg = if (light_spring)
        b.ui.theme.withAlpha(c.palette.bg2, 0.55)
    else
        scaleAlpha(c.palette.surface, if (c.palette.dark) 0.65 else 0.55);
    const gutter_rim = scaleAlpha(c.palette.code_border, if (c.palette.dark) 0.85 else 0.72);
    try c.box(rect(body_rect.x, body_rect.y, gutter_w, body_rect.h), 0, gutter_bg);
    try c.box(rect(body_rect.x + gutter_w, body_rect.y, 1, body_rect.h), 0, gutter_rim);

    var painter = RowPainter{
        .lines = parsed.lines,
        .states = states,
        .row_heights = row_heights,
        .shaped_rows = card.shaped_rows,
        .lang = lang,
        .gutter_w = gutter_w,
        .code_offset = code_offset,
        .code_w = code_w,
        .base_row_h = base_row_h,
        .char_w = char_w,
        .code_spec = code_spec,
        .num_spec = num_spec,
    };

    const viewport = rect(body_rect.x, body_rect.y + body_pad_y, body_rect.w, @max(0, body_rect.h - body_pad_y * 2));
    if (needs_scroll) {
        const scroll_key = b.keyId(key, "read.scroll");
        const slot = try f.s.timeline.diff_lists.getOrPut(f.s.allocator, scroll_key);
        if (!slot.found_existing) {
            slot.value_ptr.* = .init(f.s.allocator);
            slot.value_ptr.setEstimatedHeight(base_row_h);
        }
        try slot.value_ptr.setItemCount(parsed.lines.len);
        for (row_heights, 0..) |rh, i| slot.value_ptr.updateItemHeight(i, rh);
        const prev_user = c.user_data;
        c.user_data = &painter;
        defer c.user_data = prev_user;
        try b.w.virtualListView(c, scroll_key, viewport, slot.value_ptr, parsed.lines.len, RowPainter.paintVirtualRow);
    } else {
        var y = viewport.y;
        const first_glyph = c.scene.items.items.len;
        for (parsed.lines, 0..) |_, i| {
            const rh = row_heights[i];
            try painter.draw(c, i, rect(viewport.x, y, viewport.w, rh));
            y += rh;
        }
        if (reveal) |track| {
            // Preserve streaming fade-in during live tool output while keeping syntax colors.
            var flat = try c.text.layoutLines(a, parsed.copy_text, code_spec, @max(24, code_w) * c.scale, .word, false);
            defer flat.deinit();
            try stream.applyLayoutReveal(c, &flat, first_glyph, track, f.s.stream_config.resolveEffect(.code), code_spec, 12.5);
        }
    }

    if (footer_h > 0) {
        const footer_y = body_rect.bottom();
        try c.box(rect(inner.x, footer_y, inner.w, 1), 0, c.palette.border_subtle);
        try c.box(rect(inner.x, footer_y + 1, inner.w, footer_h - 1), 0, scaleAlpha(c.palette.surface, 0.72));
        const msg = if (f.s.language == .en)
            try std.fmt.allocPrint(a, "Showing first {d} lines · truncated", .{parsed.lines.len})
        else
            try std.fmt.allocPrint(a, "已展示前 {d} 行 · 后续内容已截断", .{parsed.lines.len});
        try drawTnumCentered(c, rect(inner.x + 12, footer_y + 1, @max(0, inner.w - 24), footer_h - 1), msg, 11, .regular, false, c.palette.text_subtle, false);
    }

    return total_h;
}

fn drawTnumCentered(c: *b.C, r: b.R, text: []const u8, px: f32, weight: b.w.FontWeight, mono: bool, ink: b.w.Color, center: bool) !void {
    var line = try c.text.shapeSingleLine(text, .{ .px = px * c.scale, .weight = weight, .mono = mono, .tnum = true });
    defer line.deinit();
    const x = if (center) r.x + @max(0, (r.w - line.width / c.scale) / 2) else r.x;
    const baseline = (r.y + r.h / 2) * c.scale + (line.ascent - line.descent) / 2;
    const need_clip = line.width > r.w * c.scale;
    if (need_clip) try c.scene.pushClip(c.pixels(r), 0);
    try line.emit(c.scene, x * c.scale, baseline, ink);
    if (need_clip) try c.scene.popClip();
}

fn paintCardChrome(
    f: *b.Frame,
    key: u64,
    frame: b.R,
    header_h: f32,
    radius: f32,
    light_spring: bool,
    clean_path: []const u8,
    lang: syntax.Language,
    info: ReadCardInfo,
    parsed: ParsedCode,
) !void {
    const c = f.c;
    const a = c.temp();
    if (light_spring) {
        const q = c.pixels(frame);
        try c.scene.shadow(
            .{ q[0], q[1] + 3 * c.scale, q[2], q[3] },
            radius * c.scale,
            b.ui.theme.rgba(36, 42, 53, 0.04),
            5 * c.scale,
            q,
            false,
        );
    }
    const card_bg = if (light_spring)
        b.ui.theme.withAlpha(c.palette.panel_opaque, 0.92)
    else
        c.palette.code_bg;
    try c.border(frame, radius, card_bg, c.palette.code_border, 1);

    const inner = frame.inset(.all(1));
    try c.scene.pushClip(c.pixels(inner), (radius - 1) * c.scale);
    defer c.scene.popClip() catch unreachable;

    const header = rect(inner.x, inner.y, inner.w, header_h);
    if (light_spring) {
        const qh = c.pixels(header);
        try c.scene.linearOklab(qh, 0, .{ qh[0], qh[1], qh[0] + qh[2], qh[1] }, &.{
            .{ .at = 0, .color = b.ui.theme.hex(0xF8F6F0) },
            .{ .at = 1, .color = b.ui.theme.hex(0xF1FAF8) },
        });
    } else {
        try c.box(header, 0, c.palette.surface);
    }
    try c.box(rect(header.x, header.bottom(), header.w, 1), 0, if (light_spring) b.ui.theme.hex(0xECE8DD) else c.palette.code_border);

    // Right-to-left controls so nothing collides with the filename.
    var right = header.right() - 8;
    if (parsed.copy_text.len > 0) {
        const copy_id = b.keyId(key, "read.copy");
        const copy_r = rect(right - 22, header.y + (header.h - 22) / 2, 22, 22);
        const hit = try c.control(copy_id, copy_r, true);
        if (hit.clicked) try f.emit(.{ .copy_text = parsed.copy_text });
        const copied = try b.markdown_view.copyFeedback(c, &f.s.timeline.markdown, copy_id, hit.clicked);
        if (hit.hovered or (hit.focused and c.focus_visible)) {
            try c.box(copy_r, 6, if (light_spring) b.ui.theme.hex(0xEEEBE0) else c.palette.surface_hover);
        }
        const ink = if (copied) c.palette.ok_text else c.palette.text_muted;
        try c.icon(if (copied) .check else .copy, rect(copy_r.x + 5, copy_r.y + 5, 12, 12), ink);
        if (hit.hovered) {
            try b.w.tooltip(c, copy_r, if (copied) f.s.tr("Copied", "已复制") else f.s.tr("Copy", "复制"));
        }
        right = copy_r.x - 6;
    }

    // Surface non-zero exit codes as a crisp danger pill; never show "Exit 0" on file reads.
    if (info.exit_code) |code| if (code != 0) {
        const err_label = try std.fmt.allocPrint(a, "{s} {d}", .{ f.s.tr("Exit", "退出码"), code });
        const ew = @ceil((try c.text.measure(err_label, .{ .px = 11 * c.scale, .mono = true, .tnum = true, .weight = .medium }, 0)).width / c.scale) + 12;
        if (right - header.x > ew + 80) {
            const pill = rect(right - ew, header.y + (header.h - 18) / 2, ew, 18);
            try c.border(pill, 6, c.palette.danger_surface, b.ui.theme.withAlpha(c.palette.fail_accent, 0.30), 1);
            try drawTnumCentered(c, pill, err_label, 11, .medium, true, c.palette.fail_accent, true);
            right = pill.x - 6;
        }
    };

    const lang_tag = languageLabel(lang, clean_path);
    if (lang_tag.len > 0 and right - header.x > 160) {
        const lw = @ceil((try c.text.measure(lang_tag, .{ .px = 11 * c.scale, .mono = true, .weight = .medium }, 0)).width / c.scale) + 6;
        const lang_r = rect(right - lw, header.y, lw, header.h);
        try c.labelStyled(lang_r, lang_tag, .{ .px = 11, .mono = true, .weight = .medium, .color = c.palette.text_subtle, .align_x = .center });
        right = lang_r.x - 4;
    }

    // Left: language file icon + filename + line range chip.
    const icon_r = rect(header.x + 10, header.y + (header.h - 14) / 2, 14, 14);
    if (clean_path.len > 0) {
        try c.fileIcon(clean_path, icon_r);
    } else {
        try c.icon(.file_text, icon_r, c.palette.icon_muted);
    }

    const range_text: []const u8 = if (parsed.lines.len == 0) "" else blk: {
        const has_explicit_range = info.start_line > 0 or info.end_line > 0 or parsed.first_line > 1;
        if (has_explicit_range) {
            const last = if (parsed.truncated and info.end_line > parsed.last_line) info.end_line else parsed.last_line;
            break :blk if (last > parsed.first_line)
                try std.fmt.allocPrint(a, "L{d}-L{d}", .{ parsed.first_line, last })
            else
                try std.fmt.allocPrint(a, "L{d}", .{parsed.first_line});
        }
        break :blk if (f.s.language == .en)
            try std.fmt.allocPrint(a, "{d} line{s}", .{ parsed.lines.len, if (parsed.lines.len == 1) "" else "s" })
        else
            try std.fmt.allocPrint(a, "{d} 行", .{parsed.lines.len});
    };

    var range_w: f32 = 0;
    if (range_text.len > 0) {
        range_w = @ceil((try c.text.measure(range_text, .{ .px = 10.5 * c.scale, .mono = true, .tnum = true, .weight = .medium }, 0)).width / c.scale) + 12;
    }

    const name = b.fallback(clean_path, f.s.tr("File", "文件"));
    const name_x = icon_r.right() + 7;
    const avail_left = @max(0, right - name_x);
    const show_range = range_w > 0 and avail_left >= range_w + 64;
    const name_max_w = if (show_range) @max(0, avail_left - range_w - 8) else avail_left;
    const name_measured = 2 + try b.textWidth(c, name, 12, b.weight(520));
    const name_w = @min(name_max_w, name_measured);

    try c.labelStyled(rect(name_x, header.y, name_w, header.h), name, .{
        .px = 12,
        .weight = b.weight(520),
        .color = c.palette.text_muted,
    });

    if (show_range) {
        const pill = rect(name_x + name_w + 7, header.y + (header.h - 18) / 2, range_w, 18);
        try c.border(pill, 6, c.palette.inline_code_bg, c.palette.inline_code_border, 0.75);
        try drawTnumCentered(c, pill, range_text, 10.5, .medium, true, c.palette.inline_code_fg, true);
    }
}
