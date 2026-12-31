//! A patch viewport and the per-turn file list. File rows keep expansion by path.
const std = @import("std");
const b = @import("mod.zig");
const t = @import("tool_classify.zig");
const d = b.rich.diff;
const A = std.mem.Allocator;
const rect = b.rect;

pub const FileChange = struct { path: []const u8, added: usize = 0, removed: usize = 0, status: []const u8 = "", diff: []const u8 = "" };

const Row = struct { kind: d.RowKind, text: []const u8, number: usize = 0, changed: [2]usize = .{ 0, 0 } };
const Lines = struct {
    iter: std.mem.SplitIterator(u8, .scalar),
    in_hunk: bool = false,
    has_rows: bool = false,
    old: usize = 1,
    new: usize = 1,
    fn init(raw: []const u8) Lines {
        return .{ .iter = std.mem.splitScalar(u8, std.mem.trimEnd(u8, raw, "\r\n"), '\n') };
    }
    fn next(self: *Lines) ?Row {
        while (self.iter.next()) |line| {
            const s = std.mem.trimEnd(u8, line, "\r");
            if (s.len == 0) continue;
            if (std.mem.startsWith(u8, s, "diff --git ")) {
                self.in_hunk = false;
                continue;
            }
            if (std.mem.startsWith(u8, s, "@@")) {
                self.in_hunk = true;
                var fields = std.mem.tokenizeScalar(u8, s[2..], ' ');
                self.old = hunkStart(fields.next(), '-') orelse 1;
                self.new = hunkStart(fields.next(), '+') orelse 1;
                if (!self.has_rows) continue;
                return .{ .kind = .hunk, .text = "···" };
            }
            if (!self.in_hunk and (std.mem.startsWith(u8, s, "+++ ") or std.mem.startsWith(u8, s, "--- "))) continue;
            const kind: d.RowKind = switch (s[0]) {
                '+' => .add,
                '-' => .del,
                ' ' => .context,
                else => continue,
            };
            const n = if (kind == .del) self.old else self.new;
            if (kind != .add) self.old +|= 1;
            if (kind != .del) self.new +|= 1;
            self.has_rows = true;
            return .{ .kind = kind, .text = s[1..], .number = n };
        }
        return null;
    }
};

fn diffHeight(raw: []const u8, max_lines: usize) f32 {
    var lines = Lines.init(raw);
    var height: f32 = 9;
    for (0..max_lines) |_| {
        const item = lines.next() orelse break;
        height += rowHeight(item);
        if (height >= 320) break;
    }
    return if (max_lines == 0) 0 else 32 + @min(320, height);
}

fn rowHeight(item: Row) f32 {
    return if (item.kind == .hunk) 20 else 22;
}

fn hunkStart(field: ?[]const u8, sign: u8) ?usize {
    const value = field orelse return null;
    if (value.len < 2 or value[0] != sign) return null;
    return std.fmt.parseInt(usize, value[1 .. std.mem.indexOfScalar(u8, value, ',') orelse value.len], 10) catch null;
}

fn continuation(bytes: []const u8, i: usize) bool {
    return i < bytes.len and bytes[i] & 0xc0 == 0x80;
}

fn markPair(old: *Row, new: *Row) void {
    const a = old.text;
    const z = new.text;
    const limit = @min(a.len, z.len);
    var start: usize = 0;
    while (start < limit and a[start] == z[start]) start += 1;
    while (start > 0 and (continuation(a, start) or continuation(z, start))) start -= 1;
    var suffix: usize = 0;
    while (suffix < limit - start and a[a.len - suffix - 1] == z[z.len - suffix - 1]) suffix += 1;
    while (suffix > 0 and continuation(a, a.len - suffix)) suffix -= 1;
    if (start == 0 and suffix == 0) return;
    old.changed = .{ start, a.len - suffix };
    new.changed = .{ start, z.len - suffix };
    // Greedy prefix matching can attach a repeated delimiter to the common
    // prefix. For a pure insertion/deletion prefer its leftmost spelling.
    if (old.changed[0] == old.changed[1]) alignLeft(z, &new.changed) else if (new.changed[0] == new.changed[1]) alignLeft(a, &old.changed);
}

fn alignLeft(text: []const u8, span: *[2]usize) void {
    while (span[0] > 0 and span[1] > span[0]) {
        var left = span[0] - 1;
        var right = span[1] - 1;
        while (left > 0 and continuation(text, left)) left -= 1;
        while (right > 0 and continuation(text, right)) right -= 1;
        if (!b.same(text[left..span[0]], text[right..span[1]])) break;
        span.* = .{ left, right };
    }
}

fn diffRows(a: A, raw: []const u8) ![]Row {
    var iter = Lines.init(raw);
    var rows: std.ArrayList(Row) = .empty;
    while (iter.next()) |row| try rows.append(a, row);
    var i: usize = 0;
    while (i < rows.items.len) {
        if (rows.items[i].kind != .del) {
            i += 1;
            continue;
        }
        const first = i;
        while (i < rows.items.len and rows.items[i].kind == .del) i += 1;
        const next = i;
        while (i < rows.items.len and rows.items[i].kind == .add) i += 1;
        for (0..@min(next - first, i - next)) |j| markPair(&rows.items[first + j], &rows.items[next + j]);
    }
    return rows.items;
}

pub fn paintInlineDiff(f: *b.Frame, key: u64, r: b.R, diff_text: []const u8, max_lines: usize) !f32 {
    return paintInlineDiffForPath(f, key, r, "", diff_text, max_lines);
}

pub fn paintInlineDiffForPath(f: *b.Frame, key: u64, r: b.R, path: []const u8, raw: []const u8, max_lines: usize) !f32 {
    const counts = delta(raw);
    return paintFile(f, key, r, .{ .path = path, .diff = raw, .added = counts.add, .removed = counts.del }, max_lines);
}

pub fn measureInlineDiffForPath(a: std.mem.Allocator, raw: []const u8, max_lines: usize) !f32 {
    if (max_lines == 0) return 0;
    const rows = try diffRows(a, raw);
    var shown_h: f32 = 0;
    for (rows, 0..) |item, i| {
        if (i < max_lines) shown_h += rowHeight(item) else break;
    }
    return 32 + @min(320, shown_h + 9);
}

pub fn paintFile(f: *b.Frame, key: u64, r: b.R, file: FileChange, max_lines: usize) !f32 {
    const c = f.c;
    const path = file.path;
    const rows = try diffRows(c.temp(), file.diff);
    if (max_lines == 0) return 0;
    var all_h: f32 = 0;
    var shown_h: f32 = 0;
    for (rows, 0..) |item, i| {
        all_h += rowHeight(item);
        if (i < max_lines) shown_h = all_h;
    }
    const h = 32 + @min(320, shown_h + 9);
    const frame = rect(r.x, r.y, r.w, h);
    const white = b.ui.theme.hex(0xFFFFFF);
    const bg = if (c.palette.dark) b.ui.theme.mix(c.palette.panel_opaque, white, 0.025) else white;
    const rim = if (c.palette.dark) b.ui.theme.withAlpha(c.palette.border, 0.75) else c.palette.border_subtle;
    try c.border(frame, 10, bg, rim, 1);
    try c.scene.pushClip(c.pixels(frame.inset(.all(1))), 9 * c.scale);
    defer c.scene.popClip() catch unreachable;
    try c.box(rect(frame.x + 1, frame.y + 1, frame.w - 2, 30), 0, if (c.palette.dark) b.ui.theme.mix(c.palette.panel_opaque, white, 0.05) else b.ui.theme.hex(0xF7F7F8));
    try c.divider(rect(frame.x + 1, frame.y + 31, frame.w - 2, 1));
    var right = frame.right() - 10;
    if (file.diff.len != 0) {
        const copy = rect(right - 22, r.y + 5, 22, 22);
        const hit = try b.w.iconButton(c, b.keyId(key, "file.copy"), copy, .copy, .{ .tooltip = f.s.tr("Copy", "复制") });
        if (hit.clicked) try f.emit(.{ .copy_text = file.diff });
        right = copy.x - 8;
    }
    var labels: [2]b.ui.text.ShapedLine = undefined;
    var count: usize = 0;
    var delta_w: f32 = 0;
    var inks: [2]b.w.Color = undefined;
    for ([_]usize{ file.added, file.removed }, [_]u8{ '+', '-' }, [_]b.w.Color{ c.palette.diff_add, c.palette.diff_del }) |v, sign, ink| {
        if (v == 0) continue;
        labels[count] = try c.text.shapeSingleLine(try std.fmt.allocPrint(c.temp(), "{c}{d}", .{ sign, v }), .{ .px = 11.5 * c.scale, .weight = .medium, .mono = true, .tnum = true });
        if (count > 0) delta_w += 5;
        delta_w += labels[count].width / c.scale;
        inks[count] = ink;
        count += 1;
    }
    defer for (labels[0..count]) |*line| line.deinit();
    const name = b.fallback(path, f.s.tr("Diff", "差异"));
    const left = frame.x + 12;
    const filename_w = @max(0, @min(right - left - delta_w - 8, try b.textWidth(c, name, 12, b.weight(460))));
    try c.labelStyled(rect(left, r.y, filename_w, 32), name, .{ .px = 12, .weight = b.weight(460), .color = c.palette.text_muted });
    var x = left + filename_w + 8;
    for (labels[0..count], inks[0..count]) |line, ink| {
        try line.emit(c.scene, x * c.scale, (r.y + 16) * c.scale + (line.ascent - line.descent) / 2, ink);
        x += line.width / c.scale + 5;
    }
    const body = rect(r.x + 1, r.y + 36, r.w - 2, h - 41);
    var painter = DiffPainter{ .rows = rows, .lang = b.rich.syntax.normalizeLanguage(path) };
    if (all_h > body.h) {
        const scroll_key = b.keyId(key, "diff.scroll");
        const slot = try f.s.timeline.diff_lists.getOrPut(f.s.allocator, scroll_key);
        if (!slot.found_existing) {
            slot.value_ptr.* = .init(f.s.allocator);
            slot.value_ptr.setEstimatedHeight(22);
        }
        try slot.value_ptr.setItemCount(rows.len);
        for (rows, 0..) |item, i| slot.value_ptr.updateItemHeight(i, rowHeight(item));
        const caller = c.user_data;
        c.user_data = &painter;
        defer c.user_data = caller;
        try b.w.virtualListView(c, scroll_key, body, slot.value_ptr, rows.len, DiffPainter.paintRow);
    } else {
        var y = body.y;
        for (rows, 0..) |item, i| {
            const rh = rowHeight(item);
            try painter.draw(c, i, rect(body.x, y, body.w, rh));
            y += rh;
        }
    }
    return h;
}

const syntax = b.rich.syntax;
const DiffPainter = struct {
    rows: []const Row,
    lang: syntax.Language,
    old_state: syntax.LineState = .{},
    new_state: syntax.LineState = .{},
    next: usize = 0,

    fn paintRow(c: *b.C, i: usize, r: b.R) !void {
        const self: *DiffPainter = @ptrCast(@alignCast(c.user_data.?));
        try self.draw(c, i, r);
    }

    fn tokenize(self: *DiffPainter, c: *b.C, row: Row) ![]syntax.Token {
        if (row.kind == .context) _ = try syntax.tokenizeLine(c.temp(), self.lang, row.text, &self.old_state);
        return syntax.tokenizeLine(c.temp(), self.lang, row.text, if (row.kind == .del) &self.old_state else &self.new_state);
    }

    fn draw(self: *DiffPainter, c: *b.C, i: usize, rr: b.R) !void {
        if (self.next < i) {
            var start = i;
            while (start > 0 and self.rows[start - 1].kind != .hunk) start -= 1;
            for (self.rows[start..i]) |line| _ = try self.tokenize(c, line);
        }
        self.next = i + 1;
        const row = self.rows[i];
        const spec = b.ui.text.FontSpec{ .px = 12 * c.scale, .mono = true, .tnum = true, .liga = false };
        if (row.kind == .hunk) {
            self.new_state = .{};
            self.old_state = .{};
            try c.labelStyled(rr.inset(.{ .left = 12, .right = 14 }), row.text, .{ .px = 11, .mono = true, .color = c.palette.text_subtle });
            return;
        }
        const tokens = try self.tokenize(c, row);
        if (rr.intersect(c.layer.clip).isEmpty()) return;
        const add = row.kind == .add;
        const tint = b.ui.theme.hex(if (c.palette.dark) (if (add) @as(u24, 0x4ADE80) else 0xF87171) else (if (add) @as(u24, 0x22C55E) else 0xEF4444));
        const number_color = b.ui.theme.hex(if (c.palette.dark) (if (add) @as(u24, 0x86EFAC) else 0xFCA5A5) else (if (add) @as(u24, 0x15803D) else 0xB91C1C));
        const ink = if (c.palette.dark) tint else b.ui.theme.hex(if (add) 0x16A34A else 0xDC2626);
        if (row.kind != .context) {
            try c.box(rr, 0, b.ui.theme.withAlpha(tint, if (c.palette.dark) 0.12 else if (add) 0.105 else 0.095));
            try c.box(rect(rr.x, rr.y, 2.5, rr.h), 0, ink);
        }
        var numeral_spec = spec;
        numeral_spec.px = 11.5 * c.scale;
        var number = try c.text.shapeSingleLine(try std.fmt.allocPrint(c.temp(), "{d}", .{row.number}), numeral_spec);
        defer number.deinit();
        const baseline = (rr.y + rr.h / 2) * c.scale + (number.ascent - number.descent) / 2;
        const need_num_clip = number.width > 32 * c.scale;
        if (need_num_clip) try c.scene.pushClip(c.pixels(rect(rr.x + 2.5, rr.y, 42, rr.h)), 0);
        try number.emit(c.scene, (rr.x + 34.5) * c.scale - number.width, baseline, if (row.kind == .context) c.palette.text_subtle else number_color);
        if (need_num_clip) try c.scene.popClip();
        if (row.text.len == 0) return;
        const spans = try c.temp().alloc(b.ui.text.InlineSpan, tokens.len);
        for (tokens, spans) |token, *span| span.* = .{ .text = row.text[token.start..][0..token.len], .spec = spec, .color = b.markdown_view.tokenInk(c, token.kind) };
        var code = try c.text.shapeInline(spans);
        defer code.deinit();
        const x = rr.x + 46.5;
        if (row.changed[0] < row.changed[1]) {
            for (try code.selectionRects(c.temp(), row.changed[0], row.changed[1])) |box| {
                try c.box(rect(x + box[0] / c.scale, rr.y + 2, box[2] / c.scale, rr.h - 4), 3, b.ui.theme.withAlpha(tint, if (add) 0.26 else if (c.palette.dark) 0.28 else 0.24));
            }
        }
        try code.emit(c.scene, x * c.scale, (rr.y + rr.h / 2) * c.scale + (code.ascent - code.descent) / 2, c.palette.text);
    }
};

pub fn delta(raw: []const u8) struct { add: usize, del: usize } {
    var lines = Lines.init(raw);
    var add: usize = 0;
    var del: usize = 0;
    while (lines.next()) |line| switch (line.kind) {
        .add => add += 1,
        .del => del += 1,
        else => {},
    };
    return .{ .add = add, .del = del };
}

fn appendLines(a: A, out: *std.ArrayList(u8), mark: u8, lines: []const []const u8) !void {
    for (lines) |line| {
        try out.append(a, mark);
        try out.appendSlice(a, line);
        try out.append(a, '\n');
    }
}

fn appendEdit(a: A, out: *std.ArrayList(u8), v: std.json.Value) !void {
    const block = try t.EditBlock.parse(a, v);
    const old_end = block.before.len - block.suffix;
    const new_end = block.after.len - block.suffix;
    if (old_end == block.prefix and new_end == block.prefix) return;
    const start = block.prefix -| 2;
    const tail = @min(2, block.suffix);
    const line = @max(1, t.number(v, &.{"start_line"})) +| start;
    try out.print(a, "@@ -{d},{d} +{d},{d} @@\n", .{ line, old_end - start + tail, line, new_end - start + tail });
    try appendLines(a, out, ' ', block.before[start..block.prefix]);
    try appendLines(a, out, '-', block.before[block.prefix..old_end]);
    try appendLines(a, out, '+', block.after[block.prefix..new_end]);
    try appendLines(a, out, ' ', block.after[new_end..][0..tail]);
}

fn editPatch(a: A, v: std.json.Value) ![]const u8 {
    const diff = t.string(v, &.{ "diff", "patch", "patch_text", "unified_diff" });
    if (diff.len != 0) return diff;
    var out: std.ArrayList(u8) = .empty;
    const chunks = t.field(v, &.{ "edits", "replacementChunks" });
    if (chunks == .array) {
        for (chunks.array.items) |chunk| try appendEdit(a, &out, chunk);
    } else try appendEdit(a, &out, v);
    return out.items;
}

fn fromJson(a: A, v: std.json.Value, files: *std.ArrayList(FileChange)) !void {
    if (v == .string) {
        const path = t.trim(v.string);
        if (path.len > 0) try files.append(a, .{ .path = path });
        return;
    }
    const path = t.trim(t.string(v, t.path_fields));
    if (path.len == 0) return;
    const raw = try editPatch(a, v);
    const counts = delta(raw);
    try files.append(a, .{
        .path = path,
        .status = t.string(v, &.{ "status", "kind" }),
        .diff = raw,
        .added = if (t.field(v, &.{ "added", "additions" }) == .null) counts.add else t.number(v, &.{ "added", "additions" }),
        .removed = if (t.field(v, &.{ "removed", "deleted", "deletions" }) == .null) counts.del else t.number(v, &.{ "removed", "deleted", "deletions" }),
    });
}

fn unified(a: A, raw: []const u8, files: *std.ArrayList(FileChange)) !void {
    var patch = d.parseUnifiedDiff(a, raw) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return,
    };
    defer patch.deinit();
    for (patch.files) |file| {
        const path = if (file.kind == .deleted) file.old_path else b.fallback(file.new_path, file.old_path);
        if (path.len == 0) continue;
        var preview: std.ArrayList(u8) = .empty;
        var change = FileChange{ .path = try a.dupe(u8, path), .status = @tagName(file.kind) };
        for (patch.unified_rows[file.unified.start..][0..file.unified.len]) |row| {
            const mark = switch (row.kind) {
                .hunk => "",
                .context => " ",
                .add => "+",
                .del => "-",
            };
            switch (row.kind) {
                .add => change.added += 1,
                .del => change.removed += 1,
                else => {},
            }
            try preview.appendSlice(a, mark);
            try preview.appendSlice(a, row.text);
            try preview.append(a, '\n');
        }
        change.diff = preview.items;
        try files.append(a, change);
    }
}

fn pathRow(raw: []const u8) ?FileChange {
    var line = t.trim(raw);
    if (line.len == 0 or line[0] == '{' or line[0] == '[') return null;
    var status: []const u8 = "";
    if (line.len > 2 and std.mem.indexOfScalar(u8, "MADRCU?", line[0]) != null and std.ascii.isWhitespace(line[1])) {
        status = line[0..1];
        line = t.trim(line[2..]);
    } else if (std.mem.startsWith(u8, line, "- ")) line = t.trim(line[2..]);
    return if (line.len == 0) null else .{ .path = line, .status = status };
}

// apply_patch identifies files with "*** Update/Add/Delete File: path" lines.
fn namedPatch(a: A, raw: []const u8, files: *std.ArrayList(FileChange)) !void {
    var lines = std.mem.splitScalar(u8, raw, '\n');
    var change: ?FileChange = null;
    var start: usize = 0;
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "*** ")) continue;
        if (std.mem.startsWith(u8, line, "*** Move to: ")) {
            if (change) |*file| file.path = t.trim(line[13..]);
            continue;
        }
        const offset = @intFromPtr(line.ptr) - @intFromPtr(raw.ptr);
        if (change) |*file| {
            file.diff = std.mem.trimEnd(u8, raw[start..offset], "\r\n");
            const counts = delta(file.diff);
            file.added = counts.add;
            file.removed = counts.del;
            try files.append(a, file.*);
            change = null;
        }
        for ([_][]const u8{ "*** Update File: ", "*** Add File: ", "*** Delete File: " }, [_][]const u8{ "M", "A", "D" }) |marker, status| {
            if (std.mem.startsWith(u8, line, marker)) {
                change = .{ .path = t.trim(line[marker.len..]), .status = status };
                start = @min(raw.len, offset + line.len + 1);
                break;
            }
        }
    }
    if (change) |*file| {
        file.diff = raw[start..];
        const counts = delta(file.diff);
        file.added = counts.add;
        file.removed = counts.del;
        try files.append(a, file.*);
    }
}

/// Parses daemon files, git patches, name-status lists and Codex path + hunk blocks.
/// Strings/rows borrow the input and caller's arena.
pub fn parseTurnChanges(a: A, e: b.p.Entry) ![]const FileChange {
    const raw = t.trim(b.fallback(e.Text, e.OutputTail));
    return parseFiles(a, raw, try t.payload(a, raw), .summary);
}

fn parseFiles(a: A, raw: []const u8, doc: t.Payload, mode: enum { summary, step }) ![]const FileChange {
    var files: std.ArrayList(FileChange) = .empty;
    if (doc.root != .null) {
        const list = if (doc.args == .array) doc.args else t.field(doc.args, &.{ "files", "changes" });
        if (list == .array) {
            for (list.array.items) |item| try fromJson(a, item, &files);
        } else {
            const raw_patch = t.string(doc.args, &.{ "input", "patch", "diff" });
            if (std.mem.startsWith(u8, raw_patch, "*** ")) {
                try namedPatch(a, raw_patch, &files);
            } else if (t.string(doc.args, t.path_fields).len == 0 and std.mem.startsWith(u8, raw_patch, "diff --git ")) {
                try unified(a, raw_patch, &files);
            } else {
                try fromJson(a, doc.args, &files);
                if (files.items.len == 1 and files.items[0].diff.len == 0 and std.mem.startsWith(u8, doc.trailing, "@@")) {
                    files.items[0].diff = doc.trailing;
                    const counts = delta(doc.trailing);
                    files.items[0].added = counts.add;
                    files.items[0].removed = counts.del;
                }
            }
        }
    } else if (std.mem.startsWith(u8, raw, "*** ")) {
        try namedPatch(a, raw, &files);
    } else if (std.mem.startsWith(u8, raw, "diff --git ") or std.mem.startsWith(u8, raw, "--- ")) {
        try unified(a, raw, &files);
    } else if (doc.trailing.len > 0 and !std.mem.startsWith(u8, raw, "@@")) {
        // A step discards bare paths. Skip the CRLF copy and per-line path
        // allocations only for this format, after decoding the tool envelope.
        if (mode == .step and !hasPathHunk(raw)) return &.{};
        var blocks = std.mem.splitSequence(u8, try std.mem.replaceOwned(u8, a, raw, "\r\n", "\n"), "\n\n");
        while (blocks.next()) |block| {
            var lines = std.mem.splitScalar(u8, t.trim(block), '\n');
            const first = lines.next() orelse continue;
            var change = pathRow(first) orelse continue;
            const patch = lines.rest();
            if (startsUnifiedPatch(patch)) {
                const counts = delta(patch);
                change.diff = patch;
                change.added = counts.add;
                change.removed = counts.del;
                try files.append(a, change);
            } else {
                try files.append(a, change);
                while (lines.next()) |line| if (pathRow(line)) |file| try files.append(a, file);
            }
        }
    }
    return files.items;
}

fn startsUnifiedPatch(text: []const u8) bool {
    return std.mem.startsWith(u8, text, "@@") or std.mem.startsWith(u8, text, "diff --git ") or std.mem.startsWith(u8, text, "--- ");
}

fn hasPathHunk(raw: []const u8) bool {
    var lines = std.mem.splitScalar(u8, raw, '\n');
    _ = lines.next(); // a path precedes the hunk
    while (lines.next()) |line| if (startsUnifiedPatch(line)) return true;
    return false;
}

/// Preserve file boundaries and languages even when one tool edited several files.
pub fn stepFiles(a: A, e: b.p.Entry, fallback_path: []const u8) ![]const FileChange {
    for ([_][]const u8{ e.Text, e.OutputTail, e.OutputHead }) |source| {
        const raw = t.trim(source);
        if (raw.len == 0) continue;
        const doc = try t.payload(a, raw);
        const parts = try parseFiles(a, raw, doc, .step);
        var files: std.ArrayList(FileChange) = .empty;
        for (parts) |part| if (part.diff.len > 0) try files.append(a, part);
        if (files.items.len > 0) return files.items;
        // Plain stdout is already in trailing. Only JSON strings and
        // structured results can reveal another patch when decoded.
        const decoded = if (doc.root != .null or raw[0] == '"') try t.outputText(a, raw) else "";
        for ([_][]const u8{ t.string(doc.args, &.{ "diff", "patch", "patch_text", "unified_diff" }), doc.trailing, decoded }) |patch| {
            if (startsUnifiedPatch(patch) or std.mem.startsWith(u8, patch, "*** Begin Patch")) {
                try files.append(a, .{ .path = fallback_path, .diff = patch });
                return files.items;
            }
        }
    }
    return &.{};
}

fn pathEqual(lhs: []const u8, rhs: []const u8) bool {
    if (lhs.len != rhs.len) return false;
    for (lhs, rhs) |l, r| {
        if (l == r or ((l == '/' or l == '\\') and (r == '/' or r == '\\'))) continue;
        if (@import("builtin").os.tag == .windows and std.ascii.toLower(l) == std.ascii.toLower(r)) continue;
        return false;
    }
    return true;
}

fn relativePath(path: []const u8, worktree: []const u8) []const u8 {
    const root = std.mem.trimEnd(u8, worktree, "/\\");
    if (root.len > 0 and path.len > root.len and (path[root.len] == '/' or path[root.len] == '\\') and pathEqual(path[0..root.len], root)) return path[root.len + 1 ..];
    if (std.mem.startsWith(u8, path, "./") or std.mem.startsWith(u8, path, ".\\")) return path[2..];
    return path;
}

/// Daemon summaries often contain only counts. Attach available tool hunks
/// from this run, preserving the daemon's file order and authoritative totals.
pub fn parseTurnChangesWithHistory(a: A, e: b.p.Entry, history: []const b.p.Entry, worktree: []const u8) ![]const FileChange {
    const files = try parseTurnChanges(a, e);
    if (files.len == 0 or e.RunID.len == 0) return files;
    const missing = for (files) |file| {
        if (file.diff.len == 0) break true;
    } else false;
    if (!missing) return files;
    const merged = try a.dupe(FileChange, files);
    const patches = try a.alloc(std.ArrayList(u8), files.len);
    @memset(patches, .empty);
    for (history) |item| {
        if (!b.same(item.Kind, "tool") or !b.same(item.RunID, e.RunID) or (e.Seq > 0 and item.Seq > e.Seq)) continue;
        if (b.contains(item.Status, "fail") or b.contains(item.Status, "declin") or b.contains(item.Status, "error") or b.contains(item.Status, "interrupt")) continue;
        if ((try t.classifyIn(a, item)).category != .edit) continue;
        const parts = try parseTurnChanges(a, item);
        for (parts) |part| {
            if (part.diff.len == 0) continue;
            const path = relativePath(part.path, worktree);
            for (files, patches) |file, *out| {
                if (file.diff.len > 0 or !pathEqual(path, relativePath(file.path, worktree))) continue;
                if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') try out.append(a, '\n');
                try out.appendSlice(a, part.diff);
                break;
            }
        }
    }
    for (merged, patches) |*file, out| if (out.items.len > 0) {
        file.diff = out.items;
    };
    return merged;
}

pub fn deltas(c: *b.C, right: f32, y: f32, add: usize, del: usize) !f32 {
    var x = right;
    for ([_]usize{ del, add }, [_][]const u8{ "−", "+" }, [_]b.w.Color{ c.palette.diff_del, c.palette.diff_add }) |count, sign, ink| {
        if (count == 0) continue;
        const label = try std.fmt.allocPrint(c.temp(), "{s}{d}", .{ sign, count });
        var line = try c.text.shapeSingleLine(label, .{ .px = 11.5 * c.scale, .tnum = true, .mono = true, .weight = .medium });
        defer line.deinit();
        x -= line.width / c.scale;
        try line.emit(c.scene, x * c.scale, (y + 9) * c.scale + (line.ascent - line.descent) / 2, ink);
        x -= 6;
    }
    return x;
}

const Node = struct {
    name: []const u8 = "",
    sort_name: []const u8 = "",
    path: []const u8 = "",
    file: ?FileChange = null,
    children: std.ArrayList(*Node) = .empty,
    added: usize = 0,
    removed: usize = 0,

    id: u64 = 0,
    tile: b.R = .{},
    progress: f32 = 0,
    children_height: f32 = 0,

    fn less(_: void, a: *Node, z: *Node) bool {
        if ((a.file == null) != (z.file == null)) return a.file == null;
        return switch (std.mem.order(u8, a.sort_name, z.sort_name)) {
            .eq => std.mem.lessThan(u8, a.name, z.name),
            .lt => true,
            .gt => false,
        };
    }
};

fn finalize(a: A, nodes: []*Node) !void {
    for (nodes) |n| {
        while (n.children.items.len == 1 and n.children.items[0].file == null) {
            const child = n.children.items[0];
            n.name = try std.mem.join(a, "/", &.{ n.name, child.name });
            n.path = child.path;
            n.children = child.children;
        }
        n.sort_name = try @import("unicode").lower(a, n.name);
        if (n.children.items.len > 0) try finalize(a, n.children.items);
    }
    std.mem.sort(*Node, nodes, {}, Node.less);
}

fn buildChangeTree(a: A, files: []const FileChange, root_path: []const u8) !Node {
    var root = Node{};
    var dirs: std.StringHashMapUnmanaged(*Node) = .empty;
    for (files) |file| {
        const path = std.mem.trim(u8, try std.mem.replaceOwned(u8, a, relativePath(file.path, root_path), "\\", "/"), "/");
        var parts = std.mem.tokenizeScalar(u8, path, '/');
        var parent = &root;
        while (parts.next()) |part| {
            parent.added +|= file.added;
            parent.removed +|= file.removed;
            const prefix = path[0 .. @intFromPtr(part.ptr) - @intFromPtr(path.ptr) + part.len];
            const is_file = parts.peek() == null;
            if (!is_file) if (dirs.get(prefix)) |existing| {
                parent = existing;
                continue;
            };
            const node = try a.create(Node);
            node.* = .{ .name = part, .path = prefix };
            try parent.children.append(a, node);
            if (is_file) {
                node.file = file;
                node.added = file.added;
                node.removed = file.removed;
            } else try dirs.put(a, prefix, node);
            parent = node;
        }
    }
    try finalize(a, root.children.items);
    return root;
}

const preview_limit = 24;
const Toggles = std.AutoHashMapUnmanaged(u64, void);

fn directoryKeys(a: A, key: u64, nodes: []*Node, dirs: *std.ArrayList(u64)) !void {
    for (nodes) |n| {
        if (n.file) |file| {
            n.id = b.keyId(key, file.path);
        } else {
            n.id = b.keyId(b.keyId(key, "folder"), n.path);
            try dirs.append(a, n.id);
            try directoryKeys(a, key, n.children.items, dirs);
        }
    }
}

fn activated(c: *b.C, id: u64) bool {
    for (c.events.items) |e| if (e.target == id) switch (e.input) {
        .up => if (e.clicked) return true,
        .key => |k| if (k.code == .enter or k.code == .space) return true,
        else => {},
    };
    return false;
}

fn directoryProgress(c: *b.C, id: u64, open: bool) !f32 {
    const m = try c.memory(b.keyId(id, "reveal"));
    const target: f64 = if (open) 1 else 0;
    if (m.tween == null) m.tween = .init(target, target, 0, .softEase);
    const tween = &m.tween.?;
    if (tween.to != target) {
        tween.retargetProportional(target, 0.21, 0.05, .softEase);
        m.stamp = c.now;
    }
    if (c.instant_transition or c.scheduler.reduce_motion) {
        tween.snap();
    } else if (!c.paused()) {
        _ = tween.step(c.now - m.stamp);
        if (tween.active) c.animate();
    }
    m.stamp = c.now;
    return @floatCast(tween.value);
}

fn layoutTree(f: *b.Frame, r: b.R, depth: usize, nodes: []*Node, toggles: *Toggles) !f32 {
    var y = r.y;
    for (nodes) |n| {
        if (activated(f.c, n.id)) {
            if (n.file != null and n.file.?.diff.len == 0) {
                try f.emit(.{ .open_changes = n.file.?.path });
            } else if (!toggles.remove(n.id)) try toggles.put(f.s.allocator, n.id, {});
            f.c.requestFrame();
        }
        const x = r.x + @min(b.num(depth) * 16, r.w * 0.35);
        n.tile = rect(x, y, r.right() - x, if (n.file == null) 30 else 28);
        y = n.tile.bottom() + 1;
        const open = toggles.contains(n.id);
        if (n.file) |file| {
            if (open and file.diff.len > 0) n.children_height = diffHeight(file.diff, preview_limit);
        } else {
            n.progress = try directoryProgress(f.c, n.id, open);
            if (n.progress > 0) {
                n.children_height = n.progress * try layoutTree(f, rect(r.x, y, r.w, 0), depth + 1, n.children.items, toggles);
            }
        }
        y += n.children_height;
    }
    return y - r.y;
}

fn statusMark(status: []const u8) []const u8 {
    for ([_][]const u8{ "added", "deleted", "renamed", "copied", "untracked" }, [_][]const u8{ "A", "D", "R", "C", "?" }) |name, mark| if (std.ascii.eqlIgnoreCase(status, name)) return mark;
    return if (status.len == 1) status else "M";
}

const Badges = struct {
    lines: [2]?b.ui.text.ShapedLine = .{ null, null },
    width: f32 = 0,

    fn init(c: *b.C, added: usize, removed: usize, px: f32, weight: b.w.FontWeight) !Badges {
        var badges = Badges{};
        errdefer badges.deinit();
        for ([_]usize{ added, removed }, [_]u8{ '+', '-' }, 0..) |n, sign, i| {
            if (n == 0) continue;
            const label = try std.fmt.allocPrint(c.temp(), "{c}{d}", .{ sign, n });
            badges.lines[i] = try c.text.shapeSingleLine(label, .{ .px = px * c.scale, .mono = true, .tnum = true, .weight = weight });
            if (badges.width > 0) badges.width += 4;
            badges.width += 13 + badges.lines[i].?.width / c.scale;
        }
        return badges;
    }

    fn deinit(badges: *Badges) void {
        for (&badges.lines) |*line| if (line.*) |*l| l.deinit();
    }

    fn draw(badges: *const Badges, c: *b.C, left: f32, cy: f32) !void {
        var x = left;
        for (badges.lines, [_]b.w.Color{ c.palette.success, c.palette.danger }) |maybe, ink| {
            const line = maybe orelse continue;
            const tile = rect(x, cy - 10, 13 + line.width / c.scale, 20);
            try c.border(tile, 10, b.ui.theme.withAlpha(ink, if (c.palette.dark) 0.15 else 0.11), b.ui.theme.withAlpha(ink, if (c.palette.dark) 0.28 else 0.24), 1);
            try line.emit(c.scene, (x + 6.5) * c.scale, cy * c.scale + (line.ascent - line.descent) / 2, ink);
            x = tile.right() + 4;
        }
    }
};

fn drawTree(f: *b.Frame, nodes: []*Node) anyerror!void {
    const c = f.c;
    for (nodes) |n| {
        const tile = n.tile;
        if (!tile.intersect(c.layer.clip).isEmpty()) {
            const hit = try c.control(n.id, tile, true);
            if (hit.hovered or (hit.focused and c.focus_visible)) try c.box(tile, 6, c.palette.surface_hover);
            const cy = tile.y + tile.h / 2;
            var x = tile.x + 6;
            if (n.file == null) {
                try b.live_shimmer.paintChevron(c, rect(x, cy - 6, 12, 12), n.progress);
                x += 19;
            }
            const icon = rect(x, cy - 7, 14, 14);
            var badges = try Badges.init(c, n.added, n.removed, 12, b.weight(560));
            defer badges.deinit();
            var right = tile.right() - badges.width - 8;
            try badges.draw(c, right, cy);
            if (n.file) |file| {
                try c.fileIcon(file.path, icon);
                right -= 22;
                const mark = statusMark(file.status);
                const ink = if (b.same(mark, "A") or b.same(mark, "?")) c.palette.success else if (b.same(mark, "D")) c.palette.danger else c.palette.text_muted;
                try c.labelWeight(rect(right, tile.y, 18, tile.h), mark, 11, .medium, ink, true);
            } else try c.icon(if (n.progress > 0.5) .folder_open else .folder, icon, c.palette.icon_muted);
            try c.labelStyled(rect(icon.right() + 7, tile.y, right - icon.right() - 12, tile.h), n.name, .{ .px = 12.5, .mono = true, .color = c.palette.text });
        }
        if (n.children_height <= 0) continue;
        if (n.file) |file| {
            _ = try paintInlineDiffForPath(f, n.id, rect(tile.x + 12, tile.bottom(), tile.w - 18, 0), file.path, file.diff, preview_limit);
        } else if (n.progress >= 1) {
            try drawTree(f, n.children.items);
        } else {
            const original = c.layer.clip;
            c.layer.clip = original.intersect(rect(tile.x, tile.bottom() + 1, tile.w, n.children_height));
            defer c.layer.clip = original;
            if (c.layer.clip.isEmpty()) continue;
            try c.scene.pushClip(c.pixels(c.layer.clip), 0);
            defer c.scene.popClip() catch unreachable;
            const first = c.scene.items.items.len;
            try drawTree(f, n.children.items);
            c.scene.applyPoseAndOpacity(first, c.scene.clips.items.len, 0, 0, 1, 1, 0, 0, n.progress);
        }
    }
}

pub const Summary = struct {
    truncated: usize = 0,
    added: ?usize = null,
    removed: ?usize = null,
    pub fn parse(a: A, e: b.p.Entry) !Summary {
        const doc = try t.payload(a, t.trim(b.fallback(e.Text, e.OutputTail)));
        const v = doc.args;
        return .{ .truncated = t.number(v, &.{ "truncatedCount", "TruncatedCount" }), .added = if (t.field(v, &.{ "added", "Added" }) == .null) null else t.number(v, &.{ "added", "Added" }), .removed = if (t.field(v, &.{ "removed", "Removed" }) == .null) null else t.number(v, &.{ "removed", "Removed" }) };
    }
};
pub fn paintTurnChangesCard(f: *b.Frame, key: u64, r: b.R, files: []const FileChange, expanded: *bool, expanded_files: *Toggles) !f32 {
    return paintTurnSummary(f, key, r, files, .{}, expanded, expanded_files);
}
fn measureTreeHeight(c: *b.C, nodes: []*Node, toggles: *const Toggles) f32 {
    var h: f32 = 0;
    for (nodes) |n| {
        h += if (n.file == null) @as(f32, 31) else 29;
        const open = toggles.contains(n.id);
        if (n.file) |file| {
            if (open and file.diff.len > 0) h += diffHeight(file.diff, preview_limit);
        } else {
            const progress: f32 = if (c.state.get(b.keyId(n.id, "reveal"))) |mem|
                if (mem.tween) |tw| std.math.clamp(@as(f32, @floatCast(tw.value)), 0, 1) else if (open) 1 else 0
            else if (open) 1 else 0;
            if (progress > 0) {
                h += progress * measureTreeHeight(c, n.children.items, toggles);
            }
        }
    }
    return h;
}

pub fn measureTurnSummary(f: *b.Frame, key: u64, r: b.R, files: []const FileChange, summary: Summary, expanded_files: *const Toggles) !f32 {
    const file_count = files.len + summary.truncated;
    if (file_count == 0) return 0;
    const c = f.c;
    const tree = try buildChangeTree(c.temp(), files, b.fallback(f.thread.Worktree, f.project.Path));
    var dirs: std.ArrayList(u64) = .empty;
    try directoryKeys(c.temp(), key, tree.children.items, &dirs);
    const has_dirs = dirs.items.len > 0;
    const open_label = f.s.tr("Open diff", "打开差异");
    const view_w = 28 + try b.textWidth(c, open_label, 12, .medium);
    const label = try std.fmt.allocPrint(c.temp(), "{d} {s}", .{ file_count, f.s.tr(if (file_count == 1) "changed file" else "changed files", "个已更改的文件") });
    var title = try c.text.shapeSingleLine(label, .{ .px = 12.5 * c.scale, .weight = b.weight(580), .tnum = true });
    defer title.deinit();
    var badges = try Badges.init(c, summary.added orelse tree.added, summary.removed orelse tree.removed, 12, b.weight(580));
    defer badges.deinit();
    const head_w = r.w - 20;
    const left_w = title.width / c.scale + 8 + badges.width;
    const wrap = left_w + view_w + @as(f32, if (has_dirs) 38 else 8) > head_w;
    const body_offset: f32 = 7 + @as(f32, if (wrap) 26 else 0) + 24 + 6;
    return body_offset + measureTreeHeight(c, tree.children.items, expanded_files) + 6;
}

pub fn paintTurnSummary(f: *b.Frame, key: u64, r: b.R, files: []const FileChange, summary: Summary, expanded: *bool, expanded_files: *Toggles) !f32 {
    const file_count = files.len + summary.truncated;
    if (file_count == 0) return 0;
    const c = f.c;
    const tree = try buildChangeTree(c.temp(), files, b.fallback(f.thread.Worktree, f.project.Path));
    var dirs: std.ArrayList(u64) = .empty;
    try directoryKeys(c.temp(), key, tree.children.items, &dirs);
    const has_dirs = dirs.items.len > 0;
    const all_open = for (dirs.items) |id| {
        if (!expanded_files.contains(id)) break false;
    } else has_dirs;
    const open_label = f.s.tr("Open diff", "打开差异");
    const view_w = 28 + try b.textWidth(c, open_label, 12, .medium);
    const label = try std.fmt.allocPrint(c.temp(), "{d} {s}", .{ file_count, f.s.tr(if (file_count == 1) "changed file" else "changed files", "个已更改的文件") });
    var title = try c.text.shapeSingleLine(label, .{ .px = 12.5 * c.scale, .weight = b.weight(580), .tnum = true });
    defer title.deinit();
    var badges = try Badges.init(c, summary.added orelse tree.added, summary.removed orelse tree.removed, 12, b.weight(580));
    defer badges.deinit();
    const head = rect(r.x + 10, r.y + 7, r.w - 20, 24);
    const left_w = title.width / c.scale + 8 + badges.width;
    const wrap = left_w + view_w + @as(f32, if (has_dirs) 38 else 8) > head.w;
    const view = rect(head.right() - view_w, head.y + @as(f32, if (wrap) 26 else 0), view_w, 24);
    const toggle = rect(view.x - 30, view.y, 26, 24);
    if (has_dirs and (try c.control(key, toggle, true)).clicked) {
        for (dirs.items) |id| {
            if (all_open) _ = expanded_files.remove(id) else try expanded_files.put(f.s.allocator, id, {});
        }
        c.requestFrame();
    }
    const view_id = b.keyId(key, "view");
    if ((try c.control(view_id, view, true)).clicked) try f.emit(.{ .open_changes = "" });

    const body = rect(head.x, view.bottom() + 6, head.w, 0);
    const height = body.y - r.y + try layoutTree(f, body, 0, tree.children.items, expanded_files) + 6;
    expanded.* = for (dirs.items) |id| {
        if (!expanded_files.contains(id)) break false;
    } else has_dirs;
    try c.border(rect(r.x, r.y, r.w, height), 12, .{ 1, 1, 1, if (c.palette.dark) 0.048 else 0.42 }, .{ 1, 1, 1, if (c.palette.dark) 0.11 else 0.72 }, 1);
    try title.emit(c.scene, head.x * c.scale, (head.y + 12) * c.scale + (title.ascent - title.descent) / 2, c.palette.text_muted);
    try badges.draw(c, head.x + title.width / c.scale + 8, head.y + 12);
    if (has_dirs) {
        if (c.hovered == key or (c.focus_visible and c.layout.focused == key)) try c.box(toggle, 6, c.palette.surface_hover);
        try c.icon(if (expanded.*) .chevrons_down_up else .chevrons_up_down, rect(toggle.x + 6.25, toggle.y + 5.25, 13.5, 13.5), c.palette.icon_muted);
    }
    if (c.hovered == view_id or (c.focus_visible and c.layout.focused == view_id)) try c.box(view, 6, c.palette.surface_hover);
    try c.icon(.file_diff, rect(view.x + 5, view.y + 5.5, 13, 13), c.palette.text_muted);
    try c.labelWeight(rect(view.x + 23, view.y, view.w - 26, 24), open_label, 12, .medium, c.palette.text_muted, false);
    try drawTree(f, tree.children.items);
    return height;
}

test "ordinary build logs need no step file storage and turn summaries still retain paths" {
    const log = "running tests\r\n[ok] check diff --git and @@ markers\r\nfinished\r\n";
    const steps = try stepFiles(std.testing.failing_allocator, .{
        .Text = "zig build test",
        .OutputTail = log,
        .OutputHead = "M main.zig\nA extra.zig",
    }, "");
    try std.testing.expectEqual(@as(usize, 0), steps.len);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const files = try parseTurnChanges(arena.allocator(), .{ .Text = "M main.zig\r\nA extra.zig" });
    try std.testing.expectEqual(@as(usize, 2), files.len);
    try std.testing.expectEqualStrings("extra.zig", files[1].path);
}

test "step previews keep encoded patches, named files and hunks following CRLF paths" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const hunk = "@@ -1 +1 @@\n-a\n+b";
    for ([_][]const u8{
        "  " ++ hunk,
        "\"\\u0040\\u0040 -1 +1 @@\\n-a\\n+b\"",
        "{\"output\":\"@@ -1 +1 @@\\n-a\\n+b\"}",
        "[{\"path\":\"main.zig\",\"diff\":\"@@ -1 +1 @@\\n-a\\n+b\"}]",
        "ARGUMENTS: {\"path\":\"main.zig\"}\n" ++ hunk,
        "*** Begin Patch\n*** Update File: main.zig\n" ++ hunk ++ "\n*** End Patch",
    }) |source| {
        const one = try stepFiles(a, .{ .Text = "zig build", .OutputTail = "build done", .OutputHead = source }, "main.zig");
        try std.testing.expectEqual(@as(usize, 1), one.len);
        try std.testing.expectEqualStrings("main.zig", one[0].path);
        try std.testing.expectEqualStrings(hunk, one[0].diff);
    }

    const multi = try stepFiles(a, .{ .OutputTail = "M one.zig\r\n@@ -1 +1 @@\r\n-a\r\n+b\r\n\r\nA two.zig\r\n--- /dev/null\r\n+++ two.zig\r\n+x" }, "");
    try std.testing.expectEqual(@as(usize, 2), multi.len);
    try std.testing.expectEqualStrings("one.zig", multi[0].path);
    try std.testing.expectEqualStrings(hunk, multi[0].diff);
    try std.testing.expectEqualStrings("two.zig", multi[1].path);
    try std.testing.expectEqualStrings("--- /dev/null\n+++ two.zig\n+x", multi[1].diff);
}

test "step previews recognize add and delete patches after a status envelope without unified hunks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{
        "*** Begin Patch\n*** Add File: one.zig\n+first\n*** Add File: two.zig\n+second\n*** End Patch",
        "*** Begin Patch\n*** Delete File: old.zig\n*** End Patch",
    }) |patch| {
        for ([_][]const u8{
            try std.mem.concat(a, u8, &.{ "{\"status\":\"success\"}\r\n", patch }),
            try std.mem.concat(a, u8, &.{ "arguments: \r\n", patch }),
            try std.json.Stringify.valueAlloc(a, .{ .status = "ok", .output = patch }, .{}),
            try std.json.Stringify.valueAlloc(a, patch, .{}),
        }) |raw| {
            const files = try stepFiles(a, .{ .OutputTail = raw }, "result");
            try std.testing.expectEqual(@as(usize, 1), files.len);
            try std.testing.expectEqualStrings(patch, files[0].diff);
        }
    }
}

test "diff viewport caps and serialized totals include omitted files" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const totals = try Summary.parse(arena.allocator(), .{ .Text = "{\"files\":[],\"added\":0,\"removed\":93,\"truncatedCount\":12}" });
    try std.testing.expectEqual(@as(?usize, 0), totals.added);
    try std.testing.expectEqual(@as(?usize, 93), totals.removed);
    try std.testing.expectEqual(@as(usize, 12), totals.truncated);
    try std.testing.expectEqual(@as(f32, 352), diffHeight(try std.mem.join(arena.allocator(), "\n", &@as([50][]const u8, @splat("+row"))), 50));
}
