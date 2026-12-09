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
                return .{ .kind = .hunk, .text = s };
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
            return .{ .kind = kind, .text = s[1..], .number = n };
        }
        return null;
    }
};

fn diffHeight(raw: []const u8, max_lines: usize) f32 {
    var lines = Lines.init(raw);
    var n: usize = 0;
    while (n < max_lines and lines.next() != null) n += 1;
    return if (n == 0) 0 else 8 + b.num(n) * 19;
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
    const c = f.c;
    const rows = try diffRows(c.temp(), raw);
    if (rows.len == 0 or max_lines == 0) return 0;
    const h = 8 + b.num(@min(rows.len, max_lines)) * 19;
    const frame = rect(r.x, r.y, r.w, h);
    try c.border(frame, 8, c.palette.code_bg, c.palette.code_border, 1);
    try c.scene.pushClip(c.pixels(frame.inset(.all(1))), 7 * c.scale);
    defer c.scene.popClip() catch unreachable;
    const body = rect(r.x + 1, r.y + 4, r.w - 2, h - 8);
    var painter = DiffPainter{ .rows = rows, .lang = b.rich.syntax.normalizeLanguage(path) };
    if (rows.len > max_lines) {
        const scroll_key = b.keyId(key, "diff.scroll");
        const slot = try f.s.timeline.diff_lists.getOrPut(f.s.allocator, scroll_key);
        if (!slot.found_existing) {
            slot.value_ptr.* = .init(f.s.allocator);
            slot.value_ptr.setEstimatedHeight(19);
        }
        const caller = c.user_data;
        c.user_data = &painter;
        defer c.user_data = caller;
        try b.w.virtualListView(c, scroll_key, body, slot.value_ptr, rows.len, DiffPainter.paintRow);
    } else for (0..rows.len) |i| try painter.draw(c, i, rect(body.x, body.y + b.num(i) * 19, body.w, 19));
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
            try c.box(rect(rr.x + 38, rr.y + 9, rr.w - 46, 1), 0, c.palette.code_border);
            try c.label(rect(rr.x, rr.y, 38, 19), "···", 12, c.palette.text_subtle, true);
            return;
        }
        const tokens = try self.tokenize(c, row);
        if (rr.intersect(c.layer.clip).isEmpty()) return;
        const add = row.kind == .add;
        const tint = b.ui.theme.hex(if (add) 0x22C55E else 0xEF4444);
        const ink = if (add) c.palette.diff_add else c.palette.diff_del;
        if (row.kind != .context) {
            try c.box(rr, 0, b.ui.theme.withAlpha(tint, if (c.palette.dark) 0.14 else 0.10));
            try c.box(rect(rr.x, rr.y, 2, 19), 0, ink);
            try c.labelStyled(rect(rr.x + 38, rr.y, 17, 19), if (add) "+" else "−", .{ .px = 12, .mono = true, .color = ink, .align_x = .center });
        }
        var number = try c.text.shapeSingleLine(try std.fmt.allocPrint(c.temp(), "{d}", .{row.number}), spec);
        defer number.deinit();
        const baseline = (rr.y + 9.5) * c.scale + (number.ascent - number.descent) / 2;
        try c.scene.pushClip(c.pixels(rect(rr.x + 2, rr.y, 36, 19)), 0);
        try number.emit(c.scene, (rr.x + 36) * c.scale - number.width, baseline, c.palette.text_subtle);
        try c.scene.popClip();
        if (row.text.len == 0) return;
        const spans = try c.temp().alloc(b.ui.text.InlineSpan, tokens.len);
        for (tokens, spans) |token, *span| span.* = .{ .text = row.text[token.start..][0..token.len], .spec = spec, .color = b.markdown_view.tokenInk(c, token.kind) };
        var code = try c.text.shapeInline(spans);
        defer code.deinit();
        const x = rr.x + 60;
        if (row.changed[0] < row.changed[1]) {
            for (try code.selectionRects(c.temp(), row.changed[0], row.changed[1])) |box| {
                try c.box(rect(x + box[0] / c.scale, rr.y + 1, box[2] / c.scale, 17), 3, b.ui.theme.withAlpha(tint, 0.24));
            }
        }
        try code.emit(c.scene, x * c.scale, (rr.y + 9.5) * c.scale + (code.ascent - code.descent) / 2, c.palette.text);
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
    const diff = t.string(v, &.{ "diff", "patch", "unified_diff" });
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
    var files: std.ArrayList(FileChange) = .empty;
    const raw = t.trim(b.fallback(e.Text, e.OutputTail));
    const doc = try t.payload(a, raw);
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
        var blocks = std.mem.splitSequence(u8, try std.mem.replaceOwned(u8, a, raw, "\r\n", "\n"), "\n\n");
        while (blocks.next()) |block| {
            var lines = std.mem.splitScalar(u8, t.trim(block), '\n');
            const first = lines.next() orelse continue;
            var change = pathRow(first) orelse continue;
            const patch = lines.rest();
            if (std.mem.startsWith(u8, patch, "@@") or std.mem.startsWith(u8, patch, "diff --git ") or std.mem.startsWith(u8, patch, "--- ")) {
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

/// Preserve file boundaries and languages even when one tool edited several files.
pub fn stepFiles(a: A, e: b.p.Entry, fallback_path: []const u8) ![]const FileChange {
    for ([_][]const u8{ e.Text, e.OutputTail, e.OutputHead }) |raw| {
        if (raw.len == 0) continue;
        const parts = try parseTurnChanges(a, .{ .Text = raw });
        var files: std.ArrayList(FileChange) = .empty;
        for (parts) |part| if (part.diff.len > 0) try files.append(a, part);
        if (files.items.len > 0) return files.items;
        const doc = try t.payload(a, raw);
        for ([_][]const u8{ t.string(doc.args, &.{ "diff", "patch", "unified_diff" }), doc.trailing, try t.outputText(a, raw) }) |patch| {
            if (std.mem.startsWith(u8, patch, "@@") or std.mem.startsWith(u8, patch, "diff --git ") or
                std.mem.startsWith(u8, patch, "--- ") or std.mem.startsWith(u8, patch, "*** Begin Patch"))
            {
                try files.append(a, .{ .path = fallback_path, .diff = patch });
                return files.items;
            }
        }
    }
    return &.{};
}

pub fn stepPatch(a: A, e: b.p.Entry) ![]const u8 {
    const files = try stepFiles(a, e, "");
    var blocks: std.ArrayList([]const u8) = .empty;
    for (files) |file| try blocks.append(a, file.diff);
    return std.mem.join(a, "\n", blocks.items);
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

const TreeRow = struct { node: *Node, tile: b.R, id: u64, open: bool };
const preview_limit = 24;
const Toggles = std.AutoHashMapUnmanaged(u64, void);

// Folders start open. Keep their collapsed keys separate from expanded file keys.
fn layoutTree(f: *b.Frame, key: u64, r: b.R, depth: usize, nodes: []*Node, toggles: *Toggles, rows: *std.ArrayList(TreeRow), y: *f32) !void {
    for (nodes) |node| {
        const id = if (node.file) |file| b.keyId(key, file.path) else b.keyId(b.keyId(key, "folder"), node.path);
        const x = r.x + 5 + @min(b.num(depth) * 16, r.w * 0.35);
        const tile = rect(x, y.*, r.right() - 5 - x, 30);
        const expandable = node.file == null or node.file.?.diff.len > 0;
        if (expandable and (try f.c.control(id, tile, true)).clicked) {
            if (!toggles.remove(id)) try toggles.put(f.s.allocator, id, {});
            f.c.requestFrame();
        }
        const open = expandable and (toggles.contains(id) != (node.file == null));
        try rows.append(f.c.temp(), .{ .node = node, .tile = tile, .id = id, .open = open });
        y.* += 30;
        if (open) {
            if (node.file) |file| y.* += diffHeight(file.diff, preview_limit) else try layoutTree(f, key, r, depth + 1, node.children.items, toggles, rows, y);
        }
    }
}

fn statusMark(status: []const u8) []const u8 {
    for ([_][]const u8{ "added", "deleted", "renamed", "copied", "untracked" }, [_][]const u8{ "A", "D", "R", "C", "?" }) |name, mark| if (std.ascii.eqlIgnoreCase(status, name)) return mark;
    return if (status.len == 1) status else "M";
}

pub fn paintTurnChangesCard(f: *b.Frame, key: u64, r: b.R, files: []const FileChange, expanded: *bool, expanded_files: *Toggles) !f32 {
    const c = f.c;
    const view_width: f32 = if (r.w < 300) 28 else 74;
    const view = rect(r.right() - view_width - 28, r.y + 5, view_width, 26);
    const header = rect(r.x, r.y, r.w, 36);
    if ((try c.control(key, header, true)).clicked) {
        expanded.* = !expanded.*;
        c.requestFrame();
    }
    var rows: std.ArrayList(TreeRow) = .empty;
    var y = header.bottom();
    var added: usize = 0;
    var removed: usize = 0;
    for (files) |file| {
        added +|= file.added;
        removed +|= file.removed;
    }
    if (expanded.*) {
        const tree = try buildChangeTree(c.temp(), files, b.fallback(f.thread.Worktree, f.project.Path));
        try layoutTree(f, key, r, 0, tree.children.items, expanded_files, &rows, &y);
        y += 5;
    }
    try b.w.sectionCard(c, rect(r.x, r.y, r.w, y - r.y), .{ .radius = 11 });
    try c.icon(.file_diff, rect(r.x + 10, r.y + 10, 16, 16), c.palette.accent);
    const edge = try deltas(c, view.x - 5, r.y + 9, added, removed);
    const label = try std.fmt.allocPrint(c.temp(), "{d} {s}", .{ files.len, f.s.tr(if (files.len == 1) "changed file" else "changed files", "个已更改的文件") });
    try c.labelWeight(rect(r.x + 33, r.y, edge - r.x - 36, 36), label, 13, .semibold, c.palette.text, false);
    if ((try b.w.button(c, b.keyId(key, "view"), view, .{ .label = if (view_width > 30) f.s.tr("View all", "查看全部") else "", .leading = if (view_width <= 30) .external_link else null, .variant = .ghost })).clicked) try f.emit(.open_changes);
    try c.icon(if (expanded.*) .chevron_up else .chevron_down, rect(r.right() - 20, r.y + 12, 12, 12), c.palette.icon_muted);
    for (rows.items) |row| {
        const tile = row.tile;
        const node = row.node;
        if (!tile.intersect(c.layer.clip).isEmpty()) {
            if (c.hovered == row.id) try c.box(tile, 6, c.palette.surface_hover);
            if (node.file == null or node.file.?.diff.len > 0) try c.icon(if (row.open) .chevron_down else .chevron_right, rect(tile.x + 2, tile.y + 10, 10, 10), c.palette.icon_muted);
            const mark = rect(tile.x + 17, tile.y + 6, 18, 18);
            var end = try deltas(c, tile.right() - 5, tile.y + 6, node.added, node.removed);
            if (node.file) |file| {
                try c.fileIcon(file.path, mark);
                end -= 20;
                try c.labelWeight(rect(end, tile.y, 18, 30), statusMark(file.status), 11, .medium, c.palette.text_muted, true);
            } else try c.icon(if (row.open) .folder_open else .folder, mark, c.palette.icon_muted);
            try c.label(rect(mark.right() + 7, tile.y, end - mark.right() - 10, 30), node.name, 12.5, c.palette.text, false);
        }
        if (row.open) if (node.file) |file| {
            _ = try paintInlineDiffForPath(f, row.id, rect(tile.x + 12, tile.bottom(), tile.w - 18, 0), file.path, file.diff, preview_limit);
        };
    }
    return y - r.y;
}
