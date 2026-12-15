//! UTF-8 editor state. All public offsets are bytes in committed text unless
//! explicitly relative to the preedit string. Text and selection views are
//! borrowed until the next mutation. The host owns clipboard and clock access.
const std = @import("std");
const unicode = @import("unicode");
const Allocator = std.mem.Allocator;
const Bytes = std.ArrayList(u8);

pub const Options = struct {
    multiline: bool = true,
    history_limit: usize = 128,
    coalesce_ms: u64 = 600,
    tab_width: usize = 4,
};

pub const Range = struct { start: usize, end: usize };
pub const TriggerKind = enum { mention, slash };
pub const Trigger = struct { kind: TriggerKind, query: []const u8, range: Range };
pub const Composition = struct { range: Range, preedit: []const u8, caret_utf8_offset: usize };
pub const VisualMetrics = struct {
    visual_lines: usize,
    visible_lines: usize,
    caret_row: usize,
    height: f32,
    scroll_y: f32,
};

const Selection = struct { anchor: usize, caret: usize };
const Op = enum { typing, atomic };
const Change = struct {
    at: usize,
    removed: []u8,
    inserted: Bytes,
    before: Selection,
    after: Selection,

    fn deinit(self: *Change, allocator: Allocator) void {
        allocator.free(self.removed);
        self.inserted.deinit(allocator);
    }
};

pub const EditorCore = struct {
    allocator: Allocator,
    options: Options,
    buffer: Bytes = .empty,
    line_starts: std.ArrayList(usize) = .empty,
    anchor: usize = 0,
    caret: usize = 0,
    scroll_y: f32 = 0,

    preferred_column: ?usize = null,
    wrap_columns: usize = 0,
    // A byte offset at a soft break has positions on two consecutive rows.
    upstream_affinity: bool = false,
    ime_range: ?Range = null,
    preedit: Bytes = .empty,
    preview_line: Bytes = .empty,
    preedit_caret: usize = 0,
    history: std.ArrayList(Change) = .empty,
    history_cursor: usize = 0,
    now_ms: u64 = 0,
    last_typing_ms: ?u64 = null,

    pub fn init(allocator: Allocator, options: Options) !EditorCore {
        var self: EditorCore = .{ .allocator = allocator, .options = options };
        try self.line_starts.append(allocator, 0);
        return self;
    }

    pub fn deinit(self: *EditorCore) void {
        self.discardHistoryFrom(0);
        self.history.deinit(self.allocator);
        self.preedit.deinit(self.allocator);
        self.preview_line.deinit(self.allocator);
        self.line_starts.deinit(self.allocator);
        self.buffer.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn text(self: *const EditorCore) []const u8 {
        return self.buffer.items;
    }

    /// Loads a document, normalizes CR/CRLF to LF, and resets history and caret.
    /// In single-line mode each logical newline becomes one space.
    pub fn setText(self: *EditorCore, input: []const u8) !void {
        const normalized = try self.normalize(input);
        defer self.allocator.free(normalized);
        const range: Range = .{ .start = 0, .end = self.buffer.items.len };
        try self.reserveReplacement(range, normalized);
        self.applyReplacement(range, normalized);
        self.discardHistoryFrom(0);
        self.history_cursor = 0;
        self.setSelection(0, 0);
        self.scroll_y = 0;
    }

    /// Supply monotonic event timestamps in milliseconds for typing coalescence.
    pub fn setTime(self: *EditorCore, now_ms: u64) void {
        self.now_ms = now_ms;
    }

    pub fn selectionRange(self: *const EditorCore) Range {
        return .{ .start = @min(self.anchor, self.caret), .end = @max(self.anchor, self.caret) };
    }

    pub fn setSelection(self: *EditorCore, anchor: usize, caret: usize) void {
        const start = boundary(self.text(), anchor);
        self.selectBoundaries(start, if (caret == anchor) start else boundary(self.text(), caret));
    }

    fn selectBoundaries(self: *EditorCore, anchor: usize, caret: usize) void {
        self.imeCancel();
        self.preferred_column = null;
        self.upstream_affinity = false;
        self.last_typing_ms = null;
        self.anchor = anchor;
        self.caret = caret;
    }

    pub fn hasSelection(self: *const EditorCore) bool {
        return self.anchor != self.caret;
    }

    pub fn selectedText(self: *const EditorCore) []const u8 {
        const range = self.selectionRange();
        return self.text()[range.start..range.end];
    }

    pub fn selectAll(self: *EditorCore) void {
        self.setSelection(0, self.text().len);
    }

    pub fn lineCount(self: *const EditorCore) usize {
        return self.line_starts.items.len;
    }

    pub fn offsetToLine(self: *const EditorCore, offset: usize) usize {
        const starts = self.line_starts.items;
        var lo: usize = 0;
        var hi = starts.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (starts[mid] <= offset) lo = mid + 1 else hi = mid;
        }
        return lo - 1;
    }

    pub fn lineStart(self: *const EditorCore, line: usize) usize {
        return self.line_starts.items[@min(line, self.lineCount() - 1)];
    }

    pub fn lineEnd(self: *const EditorCore, line: usize) usize {
        if (line >= self.lineCount() - 1) return self.text().len;
        return self.line_starts.items[line + 1] - 1;
    }

    const Normalized = struct { bytes: []u8, caret: usize };

    fn normalize(self: *const EditorCore, input: []const u8) Allocator.Error![]u8 {
        return (try self.normalizeWithCaret(input, null)).bytes;
    }

    /// Normalizes line endings (`\r\n`/`\r` -> `\n`, or `' '` in single-line mode)
    /// and replaces invalid/truncated UTF-8 bytes with U+FFFD so external files,
    /// filenames, terminal output, IME preedit and clipboard bytes never fail edits.
    fn normalizeWithCaret(self: *const EditorCore, input: []const u8, caret_raw: ?usize) Allocator.Error!Normalized {
        if (std.unicode.utf8ValidateSlice(input)) {
            const result = try self.allocator.alloc(u8, input.len - std.mem.count(u8, input, "\r\n"));
            var i: usize = 0;
            for (result) |*out| {
                const c = input[i];
                i += 1;
                if (c == '\r' and i < input.len and input[i] == '\n') i += 1;
                out.* = if (c == '\r' or c == '\n') (if (self.options.multiline) @as(u8, '\n') else ' ') else c;
            }
            const mapped: usize = if (caret_raw) |raw| blk: {
                const prefix = input[0..boundary(input, raw)];
                break :blk boundary(result, prefix.len - std.mem.count(u8, prefix, "\r\n"));
            } else 0;
            return .{ .bytes = result, .caret = mapped };
        }
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(self.allocator);
        try out.ensureTotalCapacity(self.allocator, input.len);
        const want_caret = caret_raw orelse input.len;
        var mapped_caret: usize = 0;
        var caret_set = false;
        var i: usize = 0;
        while (i < input.len) {
            if (!caret_set and i >= want_caret) {
                mapped_caret = out.items.len;
                caret_set = true;
            }
            const c = input[i];
            if (c == '\r' or c == '\n') {
                if (c == '\r' and i + 1 < input.len and input[i + 1] == '\n') {
                    i += 2;
                } else {
                    i += 1;
                }
                try out.append(self.allocator, if (self.options.multiline) '\n' else ' ');
                continue;
            }
            if (c < 0x80) {
                try out.append(self.allocator, c);
                i += 1;
                continue;
            }
            if (std.unicode.utf8ByteSequenceLength(c)) |seq_len| {
                if (i + seq_len <= input.len) {
                    if (std.unicode.utf8Decode(input[i..][0..seq_len])) |_| {
                        try out.appendSlice(self.allocator, input[i..][0..seq_len]);
                        i += seq_len;
                        continue;
                    } else |_| {}
                }
            } else |_| {}
            try out.appendSlice(self.allocator, "\xEF\xBF\xBD");
            i += 1;
        }
        const bytes = try out.toOwnedSlice(self.allocator);
        const final_caret = if (caret_raw != null)
            boundary(bytes, if (caret_set) mapped_caret else bytes.len)
        else
            0;
        return .{ .bytes = bytes, .caret = final_caret };
    }

    fn reserveReplacement(self: *EditorCore, range: Range, added: []const u8) !void {
        const removed_starts = self.offsetToLine(range.end) - self.offsetToLine(range.start);
        try self.line_starts.ensureTotalCapacity(self.allocator, self.lineCount() - removed_starts + std.mem.countScalar(u8, added, '\n'));
        try self.buffer.ensureTotalCapacity(self.allocator, self.text().len - (range.end - range.start) + added.len);
    }

    fn applyReplacement(self: *EditorCore, range: Range, added: []const u8) void {
        const first = self.offsetToLine(range.start) + 1;
        const past = self.offsetToLine(range.end) + 1;
        const removed_len = range.end - range.start;
        self.buffer.replaceRangeAssumeCapacity(range.start, removed_len, added);
        self.line_starts.replaceRangeAssumeCapacity(first, past - first, &.{});
        for (self.line_starts.items[first..]) |*offset| offset.* = offset.* - removed_len + added.len;
        const count = std.mem.countScalar(u8, added, '\n');
        if (count > 0) {
            const new_starts = self.line_starts.addManyAtAssumeCapacity(first, count);
            var at: usize = 0;
            for (added, 0..) |byte, index| {
                if (byte != '\n') continue;
                new_starts[at] = range.start + index + 1;
                at += 1;
            }
        }
    }

    fn discardHistoryFrom(self: *EditorCore, at: usize) void {
        for (self.history.items[at..]) |*change| change.deinit(self.allocator);
        self.history.shrinkRetainingCapacity(at);
    }

    fn replace(self: *EditorCore, range: Range, input: []const u8, op: Op) !void {
        const added = try self.normalize(input);
        var retain_added = false;
        defer if (!retain_added) self.allocator.free(added);
        if (range.start == range.end and added.len == 0) {
            self.imeCancel();
            return;
        }
        try self.reserveReplacement(range, added);
        const typing = op == .typing and added.len != 0 and std.mem.findScalar(u8, added, '\n') == null;
        const limit = self.options.history_limit;
        if (limit != 0) {
            const merge = typing and range.start == range.end and self.history_cursor != 0 and self.history_cursor == self.history.items.len and
                self.last_typing_ms != null and self.now_ms >= self.last_typing_ms.? and
                self.now_ms - self.last_typing_ms.? <= self.options.coalesce_ms and
                self.history.items[self.history_cursor - 1].at + self.history.items[self.history_cursor - 1].inserted.items.len == range.start;
            if (merge) {
                const change = &self.history.items[self.history_cursor - 1];
                try change.inserted.appendSlice(self.allocator, added);
            } else {
                const removed = try self.allocator.dupe(u8, self.text()[range.start..range.end]);
                errdefer self.allocator.free(removed);
                try self.history.ensureTotalCapacity(self.allocator, @min(limit, self.history_cursor + 1));
                self.discardHistoryFrom(self.history_cursor);
                while (self.history.items.len >= limit) {
                    var oldest = self.history.orderedRemove(0);
                    oldest.deinit(self.allocator);
                }
                self.history.appendAssumeCapacity(.{
                    .at = range.start,
                    .removed = removed,
                    .inserted = Bytes.fromOwnedSlice(added),
                    .before = .{ .anchor = self.anchor, .caret = self.caret },
                    .after = undefined, // Filled after the edit establishes its grapheme boundaries.
                });
                retain_added = true;
                self.history_cursor = self.history.items.len;
            }
        } else {
            self.discardHistoryFrom(0);
            self.history_cursor = 0;
        }
        self.applyReplacement(range, added);
        self.imeCancel();
        // Inserting a base before a mark or deleting a separator can join both
        // sides. Keep byte-exact undo data and place the caret after the join.
        const inserted_end = range.start + added.len;
        const floor = boundary(self.text(), inserted_end);
        self.caret = if (floor == inserted_end) floor else next(self.text(), floor);
        self.anchor = self.caret;
        if (limit != 0) self.history.items[self.history_cursor - 1].after = .{ .anchor = self.anchor, .caret = self.caret };
        self.preferred_column = null;
        self.upstream_affinity = false;
        self.last_typing_ms = if (typing) self.now_ms else null;
    }

    pub fn insertText(self: *EditorCore, input: []const u8) !void {
        try self.replace(self.selectionRange(), input, .typing);
    }

    pub fn insertNewline(self: *EditorCore) !void {
        if (self.options.multiline) try self.replace(self.selectionRange(), "\n", .atomic);
    }

    pub fn backspace(self: *EditorCore) !void {
        var range = self.selectionRange();
        if (!self.hasSelection()) range.start = previous(self.text(), range.start);
        try self.replace(range, "", .atomic);
    }

    pub fn deleteForward(self: *EditorCore) !void {
        var range = self.selectionRange();
        if (!self.hasSelection()) range.end = next(self.text(), range.end);
        try self.replace(range, "", .atomic);
    }

    pub fn deleteWordBack(self: *EditorCore) !void {
        var range = self.selectionRange();
        if (!self.hasSelection()) range.start = wordLeft(self.text(), range.start);
        try self.replace(range, "", .atomic);
    }

    pub fn deleteWordForward(self: *EditorCore) !void {
        var range = self.selectionRange();
        if (!self.hasSelection()) range.end = wordRight(self.text(), range.end);
        try self.replace(range, "", .atomic);
    }

    /// The caller owns the returned UTF-8 bytes and frees them with allocator.
    pub fn copy(self: *const EditorCore, allocator: Allocator) ![]u8 {
        return allocator.dupe(u8, self.selectedText());
    }

    /// Copies into caller-owned storage and atomically deletes the selection.
    pub fn cut(self: *EditorCore, allocator: Allocator) ![]u8 {
        const copied = try self.copy(allocator);
        errdefer allocator.free(copied);
        if (self.hasSelection()) try self.replace(self.selectionRange(), "", .atomic);
        return copied;
    }

    pub fn paste(self: *EditorCore, input: []const u8) !void {
        try self.replace(self.selectionRange(), input, .atomic);
    }

    pub fn canUndo(self: *const EditorCore) bool {
        return self.history_cursor != 0;
    }

    pub fn canRedo(self: *const EditorCore) bool {
        return self.history_cursor < self.history.items.len;
    }

    pub fn undo(self: *EditorCore) !bool {
        if (!self.canUndo()) return false;
        const change = self.history.items[self.history_cursor - 1];
        const range: Range = .{ .start = change.at, .end = change.at + change.inserted.items.len };
        try self.reserveReplacement(range, change.removed);
        self.applyReplacement(range, change.removed);
        self.setSelection(change.before.anchor, change.before.caret);
        self.history_cursor -= 1;
        return true;
    }

    pub fn redo(self: *EditorCore) !bool {
        if (!self.canRedo()) return false;
        const change = self.history.items[self.history_cursor];
        const range: Range = .{ .start = change.at, .end = change.at + change.removed.len };
        try self.reserveReplacement(range, change.inserted.items);
        self.applyReplacement(range, change.inserted.items);
        self.setSelection(change.after.anchor, change.after.caret);
        self.history_cursor += 1;
        return true;
    }

    fn go(self: *EditorCore, offset: usize, extend: bool) void {
        self.selectBoundaries(if (extend) self.anchor else offset, offset);
    }

    pub fn moveLeft(self: *EditorCore, extend: bool) void {
        self.go(if (!extend and self.hasSelection()) self.selectionRange().start else previous(self.text(), self.caret), extend);
    }

    pub fn moveRight(self: *EditorCore, extend: bool) void {
        self.go(if (!extend and self.hasSelection()) self.selectionRange().end else next(self.text(), self.caret), extend);
    }

    pub fn moveWordLeft(self: *EditorCore, extend: bool) void {
        self.go(if (!extend and self.hasSelection()) self.selectionRange().start else wordLeft(self.text(), self.caret), extend);
    }

    pub fn moveWordRight(self: *EditorCore, extend: bool) void {
        self.go(if (!extend and self.hasSelection()) self.selectionRange().end else wordRight(self.text(), self.caret), extend);
    }

    pub fn moveLineStart(self: *EditorCore, extend: bool) void {
        self.go(self.lineStart(self.offsetToLine(self.caret)), extend);
    }

    pub fn moveLineEnd(self: *EditorCore, extend: bool) void {
        self.go(self.lineEnd(self.offsetToLine(self.caret)), extend);
    }

    pub fn moveDocStart(self: *EditorCore, extend: bool) void {
        self.go(0, extend);
    }

    pub fn moveDocEnd(self: *EditorCore, extend: bool) void {
        self.go(self.text().len, extend);
    }

    /// The vertical movement methods use this width. visualMetrics also sets it.
    pub fn setWrapColumns(self: *EditorCore, columns: usize) void {
        if (columns == self.wrap_columns) return;
        self.preferred_column = null;
        self.upstream_affinity = false;
        self.wrap_columns = columns;
    }

    fn rowFrom(self: *const EditorCore, start: usize, hard_end: usize) Range {
        var rows = Rows.init(self.text()[0..hard_end], start, self.wrap_columns, self.options.tab_width);
        return rows.nextRow();
    }

    const LocatedRow = struct { row: Range, prior: ?Range };

    fn locateRow(self: *const EditorCore, line: usize, offset: usize, upstream: bool) LocatedRow {
        const end = self.lineEnd(line);
        var rows = Rows.init(self.text()[0..end], self.lineStart(line), self.wrap_columns, self.options.tab_width);
        var row = rows.nextRow();
        var prior: ?Range = null;
        while (row.end < end and (row.end < offset or (row.end == offset and !upstream))) {
            prior = row;
            row = rows.nextRow();
        }
        return .{ .row = row, .prior = prior };
    }

    fn vertical(self: *EditorCore, down: bool, extend: bool) void {
        const line = self.offsetToLine(self.caret);
        const current = self.locateRow(line, self.caret, self.upstream_affinity);
        var target_line = line;
        const target = target: {
            if (down) {
                if (current.row.end < self.lineEnd(line)) break :target self.rowFrom(current.row.end, self.lineEnd(line));
                if (line + 1 >= self.lineCount()) return;
                target_line = line + 1;
                break :target self.rowFrom(self.lineStart(target_line), self.lineEnd(target_line));
            }
            if (current.prior) |prior| break :target prior;
            if (line == 0) return;
            target_line = line - 1;
            break :target self.locateRow(target_line, self.lineEnd(target_line), false).row;
        };
        const source = self.text();
        const preferred = self.preferred_column orelse p: {
            var clusters = trustedGraphemes(source[0..self.caret], current.row.start);
            var col: usize = 0;
            while (clusters.next()) |cluster| col +|= cellWidth(cluster, col, self.options.tab_width);
            break :p col;
        };
        var offset = target.start;
        var column: usize = 0;
        var clusters = trustedGraphemes(source[0..target.end], offset);
        while (clusters.next()) |cluster| {
            const width = cellWidth(cluster, column, self.options.tab_width);
            if (width > preferred - column) break;
            column += width;
            offset += cluster.len;
        }
        self.go(offset, extend);
        self.preferred_column = preferred;
        self.upstream_affinity = offset == target.end and offset != self.lineEnd(target_line);
    }

    pub fn moveUp(self: *EditorCore, extend: bool) void {
        self.vertical(false, extend);
    }

    pub fn moveDown(self: *EditorCore, extend: bool) void {
        self.vertical(true, extend);
    }

    /// Double click selects a lexical segment. Triple click includes the line break.
    pub fn click(self: *EditorCore, offset: usize, clicks: usize, extend: bool) void {
        var at = boundary(self.text(), offset);
        if (clicks >= 3) {
            const line = self.offsetToLine(at);
            self.setSelection(self.lineStart(line), if (line + 1 < self.lineCount()) self.lineStart(line + 1) else self.text().len);
        } else if (clicks == 2 and self.text().len != 0) {
            if (at == self.text().len) at = previous(self.text(), at);
            const segment = wordAt(self.text(), at);
            self.setSelection(segment.start, segment.end);
        } else self.go(at, extend);
    }

    pub fn imeStart(self: *EditorCore) void {
        self.ime_range = self.selectionRange();
        self.preview_line.clearRetainingCapacity();
        self.preedit.clearRetainingCapacity();
        self.preedit_caret = 0;
        self.last_typing_ms = null;
    }

    pub fn imeUpdate(self: *EditorCore, preedit_utf8: []const u8, caret_utf8_offset: usize) !void {
        const norm = try self.normalizeWithCaret(preedit_utf8, caret_utf8_offset);
        const normalized = norm.bytes;
        errdefer self.allocator.free(normalized);
        const range = self.ime_range orelse self.selectionRange();
        const before = self.text()[self.lineStart(self.offsetToLine(range.start))..range.start];
        const after = self.text()[range.end..self.lineEnd(self.offsetToLine(range.end))];
        try self.preview_line.ensureTotalCapacity(self.allocator, before.len + normalized.len + after.len);
        if (self.ime_range == null) self.imeStart();
        self.preview_line.clearRetainingCapacity();
        self.preview_line.appendSliceAssumeCapacity(before);
        self.preview_line.appendSliceAssumeCapacity(normalized);
        self.preview_line.appendSliceAssumeCapacity(after);
        self.preedit.deinit(self.allocator);
        self.preedit = Bytes.fromOwnedSlice(normalized);
        self.preedit_caret = norm.caret;
    }

    pub fn composition(self: *const EditorCore) ?Composition {
        return .{ .range = self.ime_range orelse return null, .preedit = self.preedit.items, .caret_utf8_offset = self.preedit_caret };
    }

    pub fn imeCommit(self: *EditorCore, result_utf8: []const u8) !void {
        try self.replace(self.ime_range orelse self.selectionRange(), result_utf8, .atomic);
    }

    pub fn imeCancel(self: *EditorCore) void {
        self.ime_range = null;
        self.preedit.clearRetainingCapacity();
        self.preedit_caret = 0;
    }

    pub fn activeTrigger(self: *const EditorCore) ?Trigger {
        if (self.ime_range != null or self.hasSelection()) return null;
        const source = self.text();
        var start = self.caret;
        while (start != 0) {
            const before = scalarStart(source, start - 1);
            const cp = scalar(source, before);
            if (cp == '/' and triggerBoundary(source, before)) break;
            if (!isQueryChar(cp) and cp != '/' and cp != '\\') break;
            start = before;
        }
        if (start == 0) return null;
        const marker = start - 1;
        const kind: TriggerKind = switch (source[marker]) {
            '@' => .mention,
            '/' => .slash,
            else => return null,
        };
        if (!triggerBoundary(source, marker) or boundary(source, marker) != marker) return null;
        var end = self.caret;
        while (end < source.len) {
            const cp = scalar(source, end);
            if (!isQueryChar(cp) and !(kind == .mention and (cp == '/' or cp == '\\'))) break;
            end = next(source, end);
        }
        return .{ .kind = kind, .query = source[start..self.caret], .range = .{ .start = marker, .end = end } };
    }

    /// Measures the composed document in terminal-style display cells. A wrap
    /// width of zero uses hard line breaks only. scroll_y keeps the caret visible.
    pub fn visualMetrics(self: *EditorCore, min_lines: usize, max_lines: usize, wrap_columns: usize, line_height: f32) VisualMetrics {
        self.setWrapColumns(wrap_columns);
        var flow: Flow = .{ .wrap = wrap_columns, .tab_width = self.options.tab_width, .caret = self.caret, .upstream = self.upstream_affinity };
        if (wrap_columns == 0) {
            flow.rows = self.lineCount();
            flow.caret_row = self.offsetToLine(self.caret);
            if (self.composition()) |ime| {
                const first = self.offsetToLine(ime.range.start);
                flow.rows = flow.rows - (self.offsetToLine(ime.range.end) - first) + std.mem.countScalar(u8, ime.preedit, '\n');
                flow.caret_row = first + std.mem.countScalar(u8, ime.preedit[0..ime.caret_utf8_offset], '\n');
            }
        } else {
            var line: usize = 0;
            if (self.composition()) |ime| {
                flow.caret = ime.range.start + ime.caret_utf8_offset;
                flow.upstream = false;
                const first = self.offsetToLine(ime.range.start);
                const last = self.offsetToLine(ime.range.end);
                while (line < first) : (line += 1) flow.addLine(self.text()[self.lineStart(line)..self.lineEnd(line)]);
                if (self.preview_line.items.len != 0) {
                    var lines = std.mem.splitScalar(u8, self.preview_line.items, '\n');
                    while (lines.next()) |part| flow.addLine(part);
                } else {
                    // imeStart can hide a selection before the first preedit update.
                    // Join the surviving fragments for measurement without allocating.
                    const start = self.lineStart(first);
                    const end = self.lineEnd(last);
                    const removed = ime.range.end - ime.range.start;
                    if (removed == 0 or ime.range.start == start) {
                        flow.addLine(self.text()[start + removed .. end]);
                    } else if (ime.range.end == end) {
                        flow.addLine(self.text()[start..ime.range.start]);
                    } else {
                        const prefix_and_selection = self.buffer.items[start..ime.range.end];
                        std.mem.rotate(u8, prefix_and_selection, ime.range.start - start);
                        defer std.mem.rotate(u8, prefix_and_selection, removed);
                        flow.addLine(self.text()[start + removed .. end]);
                    }
                }
                line = last + 1;
            }
            while (line < self.lineCount()) : (line += 1) flow.addLine(self.text()[self.lineStart(line)..self.lineEnd(line)]);
        }
        const lines = flow.rows;
        const caret_row = flow.caret_row.?;
        const min = @max(1, min_lines);
        const visible = std.math.clamp(lines, min, @max(min, max_lines));
        const h = @max(0, line_height);
        const height = h * @as(f32, @floatFromInt(visible));
        const top = h * @as(f32, @floatFromInt(caret_row));
        const max_scroll = h * @as(f32, @floatFromInt(lines -| visible));
        self.scroll_y = @min(max_scroll, @min(top, @max(self.scroll_y, top + h - height)));
        return .{ .visual_lines = lines, .visible_lines = visible, .caret_row = caret_row, .height = height, .scroll_y = self.scroll_y };
    }
};

const Flow = struct {
    wrap: usize,
    tab_width: usize,
    rows: usize = 0,
    caret: usize,
    byte_offset: usize = 0,
    caret_row: ?usize = null,
    upstream: bool = false,

    fn addLine(self: *Flow, bytes: []const u8) void {
        var rows = Rows.init(bytes, 0, self.wrap, self.tab_width);
        while (true) {
            const row = rows.nextRow();
            const end = self.byte_offset + row.end;
            if (self.caret_row == null and (self.caret < end or (self.caret == end and (self.upstream or row.end == bytes.len)))) self.caret_row = self.rows;
            self.rows += 1;
            if (row.end == bytes.len) break;
        }
        self.byte_offset += bytes.len + 1; // Include the logical LF before the next line.
    }
};

const Rows = struct {
    clusters: unicode.Graphemes,
    piece: unicode.line.Piece,
    columns: usize,
    tab_width: usize,

    fn init(bytes: []const u8, start: usize, columns: usize, tab_width: usize) Rows {
        return .{
            .clusters = trustedGraphemes(bytes, start),
            .piece = .{ .end = start, .forced = false },
            .columns = columns,
            .tab_width = tab_width,
        };
    }

    fn nextRow(self: *Rows) Range {
        const bytes = self.clusters.it.bytes;
        const start = self.clusters.it.i;
        if (self.columns == 0) return .{ .start = start, .end = bytes.len };
        var column: usize = 0;
        var last_break = start;
        var at = start;
        while (self.clusters.next()) |cluster| : (at += cluster.len) {
            while (self.piece.end < at) self.piece = unicode.line.next(bytes, self.piece.end);
            if (self.piece.end == at) {
                const forced = self.piece.forced;
                last_break = at;
                self.piece = unicode.line.next(bytes, at);
                if (forced) break;
            }
            const width = cellWidth(cluster, column, self.tab_width);
            if (column != 0 and width > self.columns -| column) {
                // Keep the existing column stops inside an ASCII identifier
                // directly following Han, as in "界ab12".
                const split_identifier = last_break > start and last_break < at and
                    asciiIdentifier(bytes[last_break]) and asciiIdentifier(bytes[at]) and
                    wordClass(scalar(bytes, scalarStart(bytes, last_break - 1))) == .ideograph;
                if (last_break > start and !split_identifier) {
                    at = last_break;
                    break;
                }
                // At emergency widths even a single ideograph and its closing
                // marks may exceed the row. Let the marks hang together.
                if (!cjkClosing(scalar(cluster, 0))) break;
            }
            column +|= width;
        }
        self.clusters.it.i = at;
        return .{ .start = start, .end = at };
    }
};

fn asciiIdentifier(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn cjkClosing(cp: u21) bool {
    return switch (cp) {
        0x3001,
        0x3002,
        0x3009,
        0x300b,
        0x300d,
        0x300f,
        0x3011,
        0x3015,
        0x30fb,
        0x30fc,
        0xff01,
        0xff09,
        0xff0c,
        0xff0e,
        0xff1a,
        0xff1b,
        0xff1f,
        0xff3d,
        0xff5d,
        => true,
        else => false,
    };
}

fn boundary(bytes: []const u8, offset: usize) usize {
    if (offset >= bytes.len) return bytes.len;
    if (offset == 0 or (bytes[offset - 1] < 0x80 and bytes[offset] < 0x80 and
        !(bytes[offset - 1] == '\r' and bytes[offset] == '\n'))) return offset;
    const start = paragraphStart(bytes, offset);
    // Only the prefix through the scalar under the pointer affects this break.
    const head = scalarStart(bytes, offset);
    const through = head + unicode.nextScalar(bytes[head..]).len;
    var clusters = unicode.graphemes(bytes[start..through]) catch return offset;
    var at = start;
    while (clusters.next()) |cluster| {
        if (offset < at + cluster.len) break;
        at += cluster.len;
    }
    return at;
}

fn previous(bytes: []const u8, offset: usize) usize {
    return boundary(bytes, offset -| 1);
}

fn next(bytes: []const u8, offset: usize) usize {
    var clusters = trustedGraphemes(bytes, offset);
    return if (clusters.next()) |cluster| offset + cluster.len else offset;
}

fn scalar(bytes: []const u8, offset: usize) u21 {
    return unicode.nextScalar(bytes[offset..]).cp;
}

fn scalarStart(bytes: []const u8, byte: usize) usize {
    var at = byte;
    while (at != 0 and bytes[at] & 0xc0 == 0x80) at -= 1;
    return at;
}

// Committed text and preedit are validated by normalize before reaching these
// helpers. Starting an iterator at a known boundary avoids revalidating a
// whole document on every keystroke.
fn trustedGraphemes(bytes: []const u8, start: usize) unicode.Graphemes {
    return .{ .it = .{ .bytes = bytes, .i = start } };
}

fn paragraphStart(bytes: []const u8, at: usize) usize {
    return if (std.mem.findScalarLast(u8, bytes[0..at], '\n')) |lf| lf + 1 else 0;
}

const WordClass = enum { space, word, ideograph, punct };

fn wordClass(cp: u21) WordClass {
    return switch (cp) {
        'a'...'z', 'A'...'Z', '0'...'9', '_' => .word,
        '\t'...'\r', ' ', 0x85, 0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000 => .space,
        0x3400...0x4dbf, 0x4e00...0x9fff, 0xf900...0xfaff, 0x20000...0x2fffd, 0x30000...0x3fffd => .ideograph,
        0x80...0x84, 0x86...0x9f, 0xa1...0xbf, 0x200b...0x2027, 0x202a...0x202e, 0x2030...0x205e, 0x2060...0x2bff, 0x3001...0x303f, 0xff01...0xff0f, 0xff1a...0xff20, 0xff3b...0xff40, 0xff5b...0xff65, 0x1f000...0x1faff => .punct,
        else => if (cp < 128) .punct else .word,
    };
}

fn wordAt(bytes: []const u8, at: usize) Range {
    if (at >= bytes.len) return .{ .start = bytes.len, .end = bytes.len };
    if (bytes[at] == '\n') return .{ .start = at, .end = at + 1 };
    const base = paragraphStart(bytes, at);
    const end = if (std.mem.findScalar(u8, bytes[at..], '\n')) |lf| at + lf else bytes.len;
    const line = bytes[base..end];
    var words = unicode.wordBounds(line) catch return .{ .start = at, .end = @min(end, next(bytes, at)) };
    var clusters = trustedGraphemes(line, 0);
    var start = base;
    while (words.next()) |_| {
        // A word stop must also be a legal caret position (e.g. Prepend + letter).
        while (clusters.it.i < words.it.i) _ = clusters.next();
        if (clusters.it.i != words.it.i) continue;
        const stop = base + words.it.i;
        if (at < stop) return .{ .start = start, .end = stop };
        start = stop;
    }
    return .{ .start = start, .end = end };
}

fn wordLeft(bytes: []const u8, offset: usize) usize {
    var at = offset;
    while (at != 0) {
        const before = previous(bytes, at);
        if (!unicode.isWhitespace(scalar(bytes, before))) return wordAt(bytes, before).start;
        at = before;
    }
    return at;
}

fn wordRight(bytes: []const u8, offset: usize) usize {
    var at = offset;
    while (at < bytes.len and unicode.isWhitespace(scalar(bytes, at))) at = next(bytes, at);
    return if (at < bytes.len) wordAt(bytes, at).end else at;
}

fn triggerBoundary(source: []const u8, offset: usize) bool {
    if (offset == 0) return true;
    const prior = scalar(source, previous(source, offset));
    return wordClass(prior) == .space or prior == '(' or prior == '[' or prior == '{';
}

fn isQueryChar(cp: u21) bool {
    return switch (wordClass(cp)) {
        .word, .ideograph => true,
        else => cp == '-' or cp == '.',
    };
}

fn cellWidth(cluster: []const u8, column: usize, tab_width: usize) usize {
    if (cluster[0] == '\t') {
        const tab = @max(1, tab_width);
        return tab - column % tab;
    }
    // One rendered cluster occupies at most one wide cell pair in this
    // column heuristic, including a family formed from multiple emoji.
    return @min(2, unicode.displayWidth(cluster));
}

test "scalar boundaries, line cache, selection and clipboard round trip" {
    const a = std.testing.allocator;
    var e = try EditorCore.init(a, .{});
    defer e.deinit();
    try e.setText("a中🙂\r\n二\r");
    try std.testing.expectEqualStrings("a中🙂\n二\n", e.text());
    try std.testing.expectEqualSlices(usize, &.{ 0, 9, 13 }, e.line_starts.items);
    try std.testing.expectEqual(@as(usize, 1), e.offsetToLine(12));
    e.setSelection(3, 7);
    try std.testing.expectEqualStrings("中", e.selectedText());
    e.moveRight(false);
    try std.testing.expectEqual(@as(usize, 4), e.caret);
    e.moveRight(true);
    const copied = try e.cut(a);
    defer a.free(copied);
    try std.testing.expectEqualStrings("🙂", copied);
    try std.testing.expectEqualSlices(usize, &.{ 0, 5, 9 }, e.line_starts.items);
    try e.paste(copied);
    e.moveLeft(false);
    try e.backspace();
    try e.deleteForward();
    try std.testing.expectEqualStrings("a\n二\n", e.text());
    e.setSelection(1, 5);
    try e.insertText("X\nY\n");
    try std.testing.expectEqualStrings("aX\nY\n\n", e.text());
    try std.testing.expectEqualSlices(usize, &.{ 0, 3, 5, 6 }, e.line_starts.items);
    e.selectAll();
    try e.paste(e.selectedText());
    try std.testing.expectEqualStrings("aX\nY\n\n", e.text());
}

test "CJK word stops, keyboard deletion and multiple click selection" {
    var e = try EditorCore.init(std.testing.allocator, .{});
    defer e.deinit();
    try e.setText("one_2 中文，foo\n次");
    e.moveWordRight(false);
    try std.testing.expectEqual(@as(usize, 5), e.caret);
    e.moveWordRight(false);
    try std.testing.expectEqual(@as(usize, 9), e.caret);
    e.moveWordRight(true);
    try std.testing.expectEqualStrings("文", e.selectedText());
    e.moveWordLeft(false);
    e.moveWordLeft(false);
    try std.testing.expectEqual(@as(usize, 6), e.caret);
    e.moveLineEnd(false);
    try e.deleteWordBack();
    try std.testing.expectEqualStrings("one_2 中文，\n次", e.text());
    e.click(3, 2, false);
    try std.testing.expectEqualStrings("one_2", e.selectedText());
    e.click(8, 2, false);
    try std.testing.expectEqualStrings("中", e.selectedText());
    e.click(8, 3, false);
    try std.testing.expectEqualStrings("one_2 中文，\n", e.selectedText());
    e.moveDocEnd(false);
    e.moveLineStart(true);
    try std.testing.expectEqualStrings("次", e.selectedText());
    e.click(0, 1, false);
    e.click(5, 1, true);
    try std.testing.expectEqualStrings("one_2", e.selectedText());
}

test "vertical navigation restores preferred column across narrow lines and tabs" {
    var e = try EditorCore.init(std.testing.allocator, .{});
    defer e.deinit();
    try e.setText("中ab\nx\n\txy\n界ab");
    e.moveLineEnd(false);
    e.moveDown(false);
    try std.testing.expectEqual(e.lineEnd(1), e.caret);
    e.moveDown(false);
    try std.testing.expectEqual(e.lineStart(2) + 1, e.caret);
    e.moveDown(false);
    try std.testing.expectEqual(e.lineEnd(3), e.caret);
    e.moveUp(true);
    try std.testing.expectEqual(e.lineStart(2) + 1, e.caret);
    try std.testing.expect(e.hasSelection());
    e.moveLeft(false);
    e.moveLineStart(false);
    e.moveUp(false);
    try std.testing.expectEqual(e.lineStart(1), e.caret);
}

test "single line normalization and malformed UTF-8 leave selection and history usable" {
    var e = try EditorCore.init(std.testing.allocator, .{ .multiline = false });
    defer e.deinit();
    try e.paste("a\r\n中\rb\nc");
    try e.insertNewline();
    try std.testing.expectEqualStrings("a 中 b c", e.text());
    try std.testing.expectEqual(@as(usize, 1), e.lineCount());
    e.setSelection(2, 5);
    try e.insertText("\xff");
    try std.testing.expectEqualStrings("a \u{FFFD} b c", e.text());
    try std.testing.expect(std.unicode.utf8ValidateSlice(e.text()));
    try std.testing.expect(try e.undo());
    try std.testing.expectEqualStrings("a 中 b c", e.text());
    try std.testing.expectEqualStrings("中", e.selectedText());
    try std.testing.expect(try e.undo());
    try std.testing.expectEqualStrings("", e.text());
    try std.testing.expect(try e.redo());
    try std.testing.expectEqualStrings("a 中 b c", e.text());
}

test "typing bursts, timeout, navigation, paste and deletes have distinct undo units" {
    var e = try EditorCore.init(std.testing.allocator, .{ .coalesce_ms = 200 });
    defer e.deinit();
    for ([_][]const u8{ "h", "i", "中" }, 0..) |part, time| {
        e.setTime(@intCast(time * 80));
        try e.insertText(part);
    }
    e.setTime(400);
    try e.insertText("!");
    try e.paste("abc");
    try e.backspace();
    try std.testing.expect(try e.undo());
    try std.testing.expectEqualStrings("hi中!abc", e.text());
    try std.testing.expect(try e.undo());
    try std.testing.expectEqualStrings("hi中!", e.text());
    try std.testing.expect(try e.undo());
    try std.testing.expectEqualStrings("hi中", e.text());
    try std.testing.expect(try e.undo());
    try std.testing.expectEqualStrings("", e.text());
    try std.testing.expect(!(try e.undo()));
    try std.testing.expect(try e.redo());
    e.moveLeft(false);
    e.moveRight(false);
    try e.insertText("!");
    try std.testing.expect(!e.canRedo());
    try std.testing.expect(try e.undo());
    try std.testing.expectEqualStrings("hi中", e.text());
}

test "bounded history and disabled history" {
    var e = try EditorCore.init(std.testing.allocator, .{ .history_limit = 2 });
    defer e.deinit();
    for ([_][]const u8{ "a", "b", "c" }) |c| try e.paste(c);
    try std.testing.expect(try e.undo());
    try std.testing.expect(try e.undo());
    try std.testing.expect(!(try e.undo()));
    try std.testing.expectEqualStrings("a", e.text());
    e.options.history_limit = 0;
    try e.paste("b");
    try std.testing.expect(!e.canUndo() and !e.canRedo());
}

test "IME preedit replacement, cancellation, atomic commit and reverse selection restoration" {
    var e = try EditorCore.init(std.testing.allocator, .{});
    defer e.deinit();
    try e.setText("A旧B");
    e.setSelection(4, 1);
    e.imeStart();
    try e.imeUpdate("zhong", 4);
    try e.imeUpdate("中国", 4);
    try std.testing.expectEqualStrings("A旧B", e.text());
    const state = e.composition().?;
    try std.testing.expectEqual(Range{ .start = 1, .end = 4 }, state.range);
    try std.testing.expectEqualStrings("中国", state.preedit);
    try std.testing.expectEqual(@as(usize, 3), state.caret_utf8_offset);
    try e.imeUpdate("ok\xc0中", 3);
    try std.testing.expectEqualStrings("ok\u{FFFD}中", e.composition().?.preedit);
    try std.testing.expectEqual("ok\u{FFFD}".len, e.composition().?.caret_utf8_offset);
    try e.imeUpdate("中国", 4);
    try std.testing.expectEqualStrings("中国", e.composition().?.preedit);
    e.imeCancel();
    try std.testing.expect(e.composition() == null and !e.canUndo());
    try std.testing.expectEqualStrings("旧", e.selectedText());
    try e.imeUpdate("中\r\n国", 6);
    try std.testing.expectEqual(@as(usize, 4), e.composition().?.caret_utf8_offset);
    try e.imeCommit(e.composition().?.preedit);
    try std.testing.expectEqualStrings("A中\n国B", e.text());
    try std.testing.expect(e.composition() == null);
    try std.testing.expect(try e.undo());
    try std.testing.expect(!e.canUndo());
    try std.testing.expectEqualStrings("A旧B", e.text());
    try std.testing.expectEqual(@as(usize, 4), e.anchor);
    try std.testing.expectEqual(@as(usize, 1), e.caret);
    try std.testing.expect(try e.redo());
    try std.testing.expectEqualStrings("A中\n国B", e.text());
}

test "composer trigger finds marker query and full replacement including suffix" {
    var e = try EditorCore.init(std.testing.allocator, .{});
    defer e.deinit();
    try e.setText("one @模型_2 /hello");
    e.setSelection(8, 8);
    const mention = e.activeTrigger().?;
    try std.testing.expectEqual(TriggerKind.mention, mention.kind);
    try std.testing.expectEqualStrings("模", mention.query);
    try std.testing.expectEqualStrings("@模型_2", e.text()[mention.range.start..mention.range.end]);
    e.moveDocEnd(false);
    try std.testing.expectEqual(TriggerKind.slash, e.activeTrigger().?.kind);
    try std.testing.expectEqualStrings("hello", e.activeTrigger().?.query);
    e.imeStart();
    try std.testing.expect(e.activeTrigger() == null);
    try e.setText("x@y");
    e.moveDocEnd(false);
    try std.testing.expect(e.activeTrigger() == null);
    try e.setText("/");
    e.moveDocEnd(false);
    try std.testing.expectEqualStrings("", e.activeTrigger().?.query);
}

test "autogrow scrolls wrapped wide text, composed text and trailing blank lines" {
    var e = try EditorCore.init(std.testing.allocator, .{});
    defer e.deinit();
    try e.setText("中ab界\n1234\n");
    e.moveDocEnd(false);
    const end = e.visualMetrics(1, 2, 4, 16);
    try std.testing.expectEqual(VisualMetrics{ .visual_lines = 4, .visible_lines = 2, .height = 32, .caret_row = 3, .scroll_y = 32 }, end);
    e.moveDocStart(false);
    try std.testing.expectEqual(@as(f32, 0), e.visualMetrics(1, 2, 4, 16).scroll_y);
    e.selectAll();
    try e.imeUpdate("一二三", 6);
    try std.testing.expectEqual(@as(usize, 1), e.visualMetrics(1, 2, 4, 16).caret_row);
    e.imeCancel();
    e.moveDocEnd(false);
    try std.testing.expectEqual(@as(f32, 16), e.visualMetrics(1, 2, 0, 16).scroll_y);
    try e.setText("");
    try std.testing.expectEqual(@as(f32, 48), e.visualMetrics(3, 6, 0, 16).height);
}

test "line cache matches direct scan across repeated edits, undo and redo" {
    var e = try EditorCore.init(std.testing.allocator, .{});
    defer e.deinit();
    var seed: u32 = 47;
    for (0..300) |_| {
        seed = seed *% 1664525 +% 1013904223;
        const a = seed % (e.text().len + 1);
        seed = seed *% 1664525 +% 1013904223;
        const b = seed % (e.text().len + 1);
        e.setSelection(a, b);
        switch (seed % 5) {
            0 => _ = try e.undo(),
            1 => _ = try e.redo(),
            2 => try e.paste("字\n\nA"),
            3 => try e.backspace(),
            else => try e.insertNewline(),
        }
        var line: usize = 0;
        for (e.text(), 0..) |byte, offset| {
            try std.testing.expectEqual(line, e.offsetToLine(offset));
            if (byte == '\n') {
                line += 1;
                try std.testing.expectEqual(offset + 1, e.lineStart(line));
            }
        }
        try std.testing.expectEqual(line + 1, e.lineCount());
        try std.testing.expect(std.unicode.utf8ValidateSlice(e.text()));
    }
}

test "vertical movement follows soft wraps, including both caret positions at a break" {
    var e = try EditorCore.init(std.testing.allocator, .{});
    defer e.deinit();
    try e.setText("a中bZ\nx\n界ab12");
    e.setSelection("a中".len, "a中".len);
    try std.testing.expectEqual(@as(usize, 0), e.visualMetrics(1, 2, 4, 12).caret_row);
    e.moveDown(false);
    try std.testing.expectEqual(e.lineEnd(0), e.caret);
    try std.testing.expectEqual(@as(usize, 1), e.visualMetrics(1, 2, 4, 12).caret_row);
    e.moveDown(false);
    try std.testing.expectEqual(e.lineEnd(1), e.caret);
    e.moveDown(false);
    try std.testing.expectEqual(e.lineStart(2) + "界a".len, e.caret);
    e.moveDown(true);
    try std.testing.expectEqualStrings("b12", e.selectedText());
    try std.testing.expectEqual(@as(usize, 4), e.visualMetrics(1, 2, 4, 12).caret_row);
    e.moveUp(false);
    try std.testing.expectEqual(e.lineStart(2) + "界a".len, e.caret);

    try e.setText("1234\na中bZ");
    e.moveLineEnd(false);
    e.moveDown(false);
    try std.testing.expectEqual(e.lineStart(1) + "a中b".len, e.caret);
    try std.testing.expectEqual(@as(usize, 1), e.visualMetrics(1, 2, 4, 12).caret_row);
    e.moveDown(false);
    try std.testing.expectEqual(e.lineEnd(1), e.caret);
    try std.testing.expectEqual(@as(usize, 2), e.visualMetrics(1, 2, 4, 12).caret_row);
}

fn allocationScenario(a: Allocator) !void {
    var e = try EditorCore.init(a, .{});
    defer e.deinit();
    try e.setText("hello\nworld");
    e.selectAll();
    try e.imeUpdate("shijie", 4);
    e.imeCommit("世界\n\n\n\n\n\n\n\n\n") catch |err| {
        try std.testing.expectEqualStrings("hello\nworld", e.selectedText());
        try std.testing.expectEqualStrings("shijie", e.composition().?.preedit);
        try std.testing.expect(!e.canUndo());
        return err;
    };
    try e.insertText("x");
    try e.insertText("abcdefgabcdefgabcdefg");
    try std.testing.expect(try e.undo());
    try std.testing.expect(try e.undo());
    try std.testing.expectEqualStrings("hello\nworld", e.selectedText());
}

test "allocation failure keeps in-flight IME edits atomic and owned storage balanced" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationScenario, .{});
}

test "every byte of an extended grapheme snaps, steps and deletes as one unit" {
    var e = try EditorCore.init(std.testing.allocator, .{});
    defer e.deinit();
    inline for (.{ "👨‍👩‍👧‍👦", "🇨🇳", "👍🏽", "e\u{0301}", "क्षि" }) |cluster| {
        const doc = "L" ++ cluster ++ "R";
        const end = 1 + cluster.len;
        try e.setText(doc);
        for (1..end) |byte| {
            e.click(byte, 1, false);
            try std.testing.expectEqual(@as(usize, 1), e.caret);
            e.setSelection(end, byte);
            try std.testing.expectEqualStrings(cluster, e.selectedText());
        }
        e.setSelection(1, 1);
        e.moveRight(false);
        try std.testing.expectEqual(end, e.caret);
        e.moveLeft(true);
        try std.testing.expectEqualStrings(cluster, e.selectedText());
        e.moveRight(false);
        try e.backspace();
        try std.testing.expectEqualStrings("LR", e.text());
        try std.testing.expect(try e.undo());
        e.moveLeft(false);
        try std.testing.expectEqual(@as(usize, 1), e.caret);
        try e.deleteForward();
        try std.testing.expectEqualStrings("LR", e.text());
        try std.testing.expect(try e.undo());
        try std.testing.expectEqualStrings(doc, e.text());
    }
}

test "edits that join graphemes keep byte-exact history and legal carets" {
    var e = try EditorCore.init(std.testing.allocator, .{});
    defer e.deinit();
    try e.setText("\u{301}Z");
    try e.insertText("e");
    try std.testing.expectEqual("e\u{301}".len, e.caret);
    try e.insertText("!");
    try std.testing.expect(try e.undo());
    try std.testing.expectEqualStrings("e\u{301}Z", e.text());
    try std.testing.expect(try e.undo());
    try std.testing.expectEqualStrings("\u{301}Z", e.text());
    try std.testing.expect(try e.redo());
    try std.testing.expectEqual("e\u{301}".len, e.caret);

    try e.setText("🇨x🇳🇯🇵");
    e.setSelection("🇨".len, "🇨x".len);
    try e.deleteForward();
    try std.testing.expectEqual("🇨🇳".len, e.caret);
    e.moveRight(true);
    try std.testing.expectEqualStrings("🇯🇵", e.selectedText());
    try std.testing.expect(try e.undo());
    try std.testing.expectEqualStrings("x", e.selectedText());
    try std.testing.expect(try e.redo());
    try std.testing.expectEqual("🇨🇳".len, e.caret);
}

test "Unicode words share stops for keyboard navigation and double clicks" {
    var e = try EditorCore.init(std.testing.allocator, .{});
    defer e.deinit();
    const doc = "can't  e\u{301}clair_id2中文，3.14!カナ";
    const segments = [_][]const u8{ "can't", "  ", "e\u{301}clair_id2", "中", "文", "，", "3.14", "!", "カナ" };
    try e.setText(doc);
    var end: usize = 0;
    for (segments) |segment| {
        const start = end;
        end += segment.len;
        for (start..end) |byte| {
            e.click(byte, 2, false);
            try std.testing.expectEqualStrings(segment, e.selectedText());
        }
        if (segment[0] != ' ') {
            e.setSelection(start, start);
            e.moveWordRight(true);
            try std.testing.expectEqualStrings(segment, e.selectedText());
            e.setSelection(end, end);
            e.moveWordLeft(true);
            try std.testing.expectEqualStrings(segment, e.selectedText());
        }
    }
    e.setSelection("can't".len, "can't".len);
    e.moveWordRight(true);
    try std.testing.expectEqualStrings("  e\u{301}clair_id2", e.selectedText());
    e.setSelection("can't  ".len, "can't  ".len);
    e.moveWordLeft(true);
    try std.testing.expectEqualStrings("can't  ", e.selectedText());

    // The break between a Prepend character and a letter is inside one EGC.
    try e.setText("\u{600}abc!");
    e.click(0, 2, false);
    try std.testing.expectEqualStrings("\u{600}abc", e.selectedText());
}

test "word deletion handles interior carets, whitespace, punctuation and selections" {
    var e = try EditorCore.init(std.testing.allocator, .{});
    defer e.deinit();
    try e.setText("don't\t3.14，文件");
    e.setSelection(2, 2);
    try e.deleteWordForward();
    try std.testing.expectEqualStrings("do\t3.14，文件", e.text());
    try e.deleteWordForward();
    try std.testing.expectEqualStrings("do，文件", e.text());
    try e.deleteWordForward();
    try std.testing.expectEqualStrings("do文件", e.text());
    try e.deleteWordForward();
    try std.testing.expectEqualStrings("do件", e.text());
    try std.testing.expect(try e.undo());
    e.selectAll();
    try e.deleteWordForward();
    try std.testing.expectEqualStrings("", e.text());
    try e.setText("  don't\u{3000}中");
    e.setSelection("  don't\u{3000}".len, "  don't\u{3000}".len);
    try e.deleteWordBack();
    try std.testing.expectEqualStrings("  中", e.text());
}

test "soft wrapping keeps Chinese closing punctuation with its preceding grapheme" {
    var e = try EditorCore.init(std.testing.allocator, .{});
    defer e.deinit();
    inline for (.{ "，", "。", "：", "；", "！", "？", "）", "》", "】", "、", "！？》" }) |marks| {
        try e.setText("甲乙" ++ marks ++ "丙");
        for ([_]usize{ 1, 4 }) |columns| {
            e.setSelection("甲".len, "甲".len);
            const metrics = e.visualMetrics(1, 8, columns, 12);
            try std.testing.expectEqual(@as(usize, 3), metrics.visual_lines);
            try std.testing.expectEqual(@as(usize, 1), metrics.caret_row);
            e.setSelection("甲乙".len, "甲乙".len);
            try std.testing.expectEqual(@as(usize, 1), e.visualMetrics(1, 8, columns, 12).caret_row);
            e.setSelection("甲".len, "甲".len);
            e.moveDown(false);
            try std.testing.expectEqual(("甲乙" ++ marks).len, e.caret);
        }
    }
}

test "word wrapping and preferred columns use whole grapheme display widths" {
    var e = try EditorCore.init(std.testing.allocator, .{});
    defer e.deinit();
    try e.setText("ab cdef");
    e.setSelection(3, 3);
    try std.testing.expectEqual(@as(usize, 1), e.visualMetrics(1, 8, 5, 1).caret_row);
    try e.setText("a👨‍👩‍👧‍👦e\u{301}z\n界👍🏽Q");
    e.setSelection("a👨‍👩‍👧‍👦e\u{301}".len, "a👨‍👩‍👧‍👦e\u{301}".len);
    const m = e.visualMetrics(1, 8, 0, 1);
    try std.testing.expectEqual(@as(usize, 2), m.visual_lines);
    e.moveDown(false);
    try std.testing.expectEqual(e.lineStart(1) + "界👍🏽".len, e.caret);
    try e.setText("🇨🇳🇯🇵");
    try std.testing.expectEqual(@as(usize, 2), e.visualMetrics(1, 8, 2, 1).visual_lines);
}

test "IME layout segments across replacement seams and preserves committed bytes" {
    var e = try EditorCore.init(std.testing.allocator, .{});
    defer e.deinit();
    const doc = "前\n甲乙x\ny，丙\n后";
    try e.setText(doc);
    e.setSelection("前\n甲乙".len, "前\n甲乙x\ny".len);
    e.imeStart();
    const hidden = e.visualMetrics(1, 8, 4, 1);
    try std.testing.expectEqual(@as(usize, 5), hidden.visual_lines);
    try std.testing.expectEqual(@as(usize, 2), hidden.caret_row);
    try std.testing.expectEqualStrings(doc, e.text());
    try std.testing.expectEqualStrings("x\ny", e.selectedText());
    try e.imeUpdate("丁", "丁".len);
    const preview = e.visualMetrics(1, 8, 4, 1);
    try e.imeCommit("丁");
    try std.testing.expectEqual(preview, e.visualMetrics(1, 8, 4, 1));

    try e.setText("a👩b");
    e.setSelection(1, 1);
    try e.imeUpdate("👨‍", "👨".len);
    try std.testing.expectEqual(@as(usize, 0), e.composition().?.caret_utf8_offset);
    try std.testing.expectEqual(@as(usize, 1), e.visualMetrics(1, 8, 4, 1).visual_lines);
    try std.testing.expectEqualStrings("a👩b", e.text());
}

test "malformed UTF-8 is sanitized cleanly across document, clipboard, IME, cursor and undo" {
    var e = try EditorCore.init(std.testing.allocator, .{});
    defer e.deinit();
    for ([_][]const u8{ "\x80", "ok\xff", "\xc0\xaf", "\xf0\x9f", "\xed\xa0\x80", "\xf4\x90\x80\x80", "前\xff\xfe\r\n后\xe4\xb8!" }) |bad| {
        try e.setText(bad);
        try std.testing.expect(std.unicode.utf8ValidateSlice(e.text()));
        try std.testing.expect(std.mem.indexOf(u8, e.text(), "\u{FFFD}") != null);
        e.moveDocEnd(false);
        e.moveLeft(false);
        e.moveWordLeft(false);
        e.moveWordRight(false);
        e.click(0, 2, false);
        try e.insertText(bad);
        try std.testing.expect(std.unicode.utf8ValidateSlice(e.text()));
        try e.paste(bad);
        try std.testing.expect(std.unicode.utf8ValidateSlice(e.text()));
        try e.imeUpdate(bad, bad.len);
        try std.testing.expect(std.unicode.utf8ValidateSlice(e.composition().?.preedit));
        try e.imeCommit(bad);
        try std.testing.expect(std.unicode.utf8ValidateSlice(e.text()));
        try e.backspace();
        try std.testing.expect(std.unicode.utf8ValidateSlice(e.text()));
        try std.testing.expect(try e.undo());
        try std.testing.expect(try e.redo());
    }
}
