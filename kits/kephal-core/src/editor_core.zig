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
    gap_buf: []u8 = &.{},
    gap_start: usize = 0,
    gap_end: usize = 0,
    line_starts: std.ArrayList(usize) = .empty,
    line_delta_at: usize = 1,
    line_delta: isize = 0,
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
        if (self.gap_buf.len > 0) self.allocator.free(self.gap_buf);
        self.* = undefined;
    }

    /// Logical UTF-8 byte length of the committed document in O(1) without moving the gap.
    pub inline fn textLen(self: *const EditorCore) usize {
        return self.gap_buf.len - (self.gap_end - self.gap_start);
    }

    pub inline fn byteAt(self: *const EditorCore, offset: usize) u8 {
        return if (offset < self.gap_start)
            self.gap_buf[offset]
        else
            self.gap_buf[offset + (self.gap_end - self.gap_start)];
    }

    /// Returns the committed document as up to two contiguous slices around the gap
    /// without mutating or collapsing the gap buffer.
    pub fn parts(self: *const EditorCore) [2][]const u8 {
        return .{ self.gap_buf[0..self.gap_start], self.gap_buf[self.gap_end..] };
    }

    /// Returns logical byte range `[start, end)` as up to two slices without moving the gap.
    pub fn rangeParts(self: *const EditorCore, start: usize, end: usize) [2][]const u8 {
        if (start >= end) return .{ "", "" };
        if (end <= self.gap_start) return .{ self.gap_buf[start..end], "" };
        if (start >= self.gap_start) {
            const shift = self.gap_end - self.gap_start;
            return .{ self.gap_buf[start + shift .. end + shift], "" };
        }
        return .{
            self.gap_buf[start..self.gap_start],
            self.gap_buf[self.gap_end .. self.gap_end + (end - self.gap_start)],
        };
    }

    /// Compares the committed document against `other` without collapsing the gap.
    pub fn eqlText(self: *const EditorCore, other: []const u8) bool {
        if (other.len != self.textLen()) return false;
        const p = self.parts();
        return std.mem.eql(u8, other[0..p[0].len], p[0]) and std.mem.eql(u8, other[p[0].len..], p[1]);
    }

    /// Copies logical range `[range.start, range.end)` into caller-owned memory without moving the gap.
    pub fn dupeRange(self: *const EditorCore, range: Range, allocator: Allocator) ![]u8 {
        const p = self.rangeParts(range.start, range.end);
        const out = try allocator.alloc(u8, p[0].len + p[1].len);
        if (p[0].len > 0) @memcpy(out[0..p[0].len], p[0]);
        if (p[1].len > 0) @memcpy(out[p[0].len..], p[1]);
        return out;
    }

    /// Returns a zero-copy slice of logical `line` when it does not straddle the gap,
    /// or joins both halves into `scratch` when the active cursor line straddles the gap.
    pub fn lineSliceInto(self: *const EditorCore, line: usize, scratch: *std.ArrayList(u8), a: Allocator) ![]const u8 {
        const p = self.rangeParts(self.lineStart(line), self.lineEnd(line));
        if (p[1].len == 0) return p[0];
        scratch.clearRetainingCapacity();
        try scratch.ensureTotalCapacity(a, p[0].len + p[1].len);
        scratch.appendSliceAssumeCapacity(p[0]);
        scratch.appendSliceAssumeCapacity(p[1]);
        return scratch.items;
    }

    /// Returns a zero-copy slice of logical `line` when it does not straddle the gap,
    /// or allocates a contiguous copy in `a` (for example a per-frame arena) when it does.
    pub fn lineSlice(self: *const EditorCore, line: usize, a: Allocator) ![]const u8 {
        const p = self.rangeParts(self.lineStart(line), self.lineEnd(line));
        if (p[1].len == 0) return p[0];
        const out = try a.alloc(u8, p[0].len + p[1].len);
        @memcpy(out[0..p[0].len], p[0]);
        @memcpy(out[p[0].len..], p[1]);
        return out;
    }

    fn moveGap(self: *EditorCore, pos: usize) void {
        if (pos == self.gap_start) return;
        if (pos < self.gap_start) {
            const dist = self.gap_start - pos;
            std.mem.copyBackwards(u8, self.gap_buf[self.gap_end - dist .. self.gap_end], self.gap_buf[pos..self.gap_start]);
            self.gap_start = pos;
            self.gap_end -= dist;
        } else {
            const dist = pos - self.gap_start;
            std.mem.copyForwards(u8, self.gap_buf[self.gap_start .. self.gap_start + dist], self.gap_buf[self.gap_end .. self.gap_end + dist]);
            self.gap_start = pos;
            self.gap_end += dist;
        }
    }

    /// Materializes a contiguous view of the committed document. Callers that only
    /// inspect individual lines or compare equality should prefer `lineSlice`/`eqlText`/`parts`.
    pub fn text(self: *EditorCore) []const u8 {
        if (self.gap_end != self.gap_buf.len) self.moveGap(self.textLen());
        return self.gap_buf[0..self.gap_start];
    }

    const LineView = struct {
        bytes: []const u8,
        start: usize,
        heap: ?[]u8 = null,

        fn deinit(self: LineView, a: Allocator) void {
            if (self.heap) |h| a.free(h);
        }
    };

    fn borrowLine(self: *const EditorCore, line: usize, stack: []u8) LineView {
        const ls = self.lineStart(line);
        const le = self.lineEnd(line);
        const p = self.rangeParts(ls, le);
        if (p[1].len == 0) return .{ .bytes = p[0], .start = ls };
        const total = p[0].len + p[1].len;
        if (total <= stack.len) {
            @memcpy(stack[0..p[0].len], p[0]);
            @memcpy(stack[p[0].len..total], p[1]);
            return .{ .bytes = stack[0..total], .start = ls };
        }
        if (self.allocator.alloc(u8, total)) |heap| {
            @memcpy(heap[0..p[0].len], p[0]);
            @memcpy(heap[p[0].len..total], p[1]);
            return .{ .bytes = heap, .start = ls, .heap = heap };
        } else |_| {
            return .{ .bytes = p[0], .start = ls };
        }
    }

    fn scalarAt(self: *const EditorCore, offset: usize) u21 {
        const total = self.textLen();
        if (offset >= total) return 0;
        var b4: [4]u8 = undefined;
        const n = @min(@as(usize, 4), total - offset);
        for (0..n) |i| b4[i] = self.byteAt(offset + i);
        return unicode.nextScalar(b4[0..n]).cp;
    }

    fn scalarStartAt(self: *const EditorCore, byte: usize) usize {
        var at = byte;
        while (at != 0 and self.byteAt(at) & 0xc0 == 0x80) at -= 1;
        return at;
    }

    fn boundaryAt(self: *const EditorCore, offset: usize) usize {
        const total = self.textLen();
        if (offset >= total) return total;
        if (offset == 0) return 0;
        if (self.byteAt(offset - 1) < 0x80 and self.byteAt(offset) < 0x80) return offset;
        const line = self.offsetToLine(offset);
        var stack: [1024]u8 = undefined;
        const lv = self.borrowLine(line, &stack);
        defer lv.deinit(self.allocator);
        return lv.start + boundary(lv.bytes, offset - lv.start);
    }

    fn prevAt(self: *const EditorCore, offset: usize) usize {
        if (offset == 0) return 0;
        const prev_b = self.byteAt(offset - 1);
        if (prev_b == '\n') return offset - 1;
        const total = self.textLen();
        if (prev_b < 0x80 and (offset >= total or self.byteAt(offset) < 0x80)) return offset - 1;
        return self.boundaryAt(offset - 1);
    }

    fn nextAt(self: *const EditorCore, offset: usize) usize {
        const total = self.textLen();
        if (offset >= total) return total;
        const cur_b = self.byteAt(offset);
        if (cur_b == '\n') return offset + 1;
        if (cur_b < 0x80 and (offset + 1 == total or self.byteAt(offset + 1) < 0x80)) return offset + 1;
        const line = self.offsetToLine(offset);
        var stack: [1024]u8 = undefined;
        const lv = self.borrowLine(line, &stack);
        defer lv.deinit(self.allocator);
        return lv.start + next(lv.bytes, offset - lv.start);
    }

    fn wordAtOffset(self: *const EditorCore, at: usize) Range {
        const total = self.textLen();
        if (at >= total) return .{ .start = total, .end = total };
        if (self.byteAt(at) == '\n') return .{ .start = at, .end = at + 1 };
        const line = self.offsetToLine(at);
        var stack: [1024]u8 = undefined;
        const lv = self.borrowLine(line, &stack);
        defer lv.deinit(self.allocator);
        const rel = wordAt(lv.bytes, at - lv.start);
        return .{ .start = lv.start + rel.start, .end = lv.start + rel.end };
    }

    fn wordLeftAt(self: *const EditorCore, offset: usize) usize {
        var at = offset;
        while (at != 0) {
            const before = self.prevAt(at);
            if (!unicode.isWhitespace(self.scalarAt(before))) return self.wordAtOffset(before).start;
            at = before;
        }
        return at;
    }

    fn wordRightAt(self: *const EditorCore, offset: usize) usize {
        const total = self.textLen();
        var at = offset;
        while (at < total and unicode.isWhitespace(self.scalarAt(at))) at = self.nextAt(at);
        return if (at < total) self.wordAtOffset(at).end else at;
    }

    /// Loads a document, normalizes CR/CRLF to LF, and resets history and caret.
    /// In single-line mode each logical newline becomes one space.
    pub fn setText(self: *EditorCore, input: []const u8) !void {
        const normalized = try self.normalize(input);
        defer self.allocator.free(normalized);
        const range: Range = .{ .start = 0, .end = self.textLen() };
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
        const start = self.boundaryAt(anchor);
        self.selectBoundaries(start, if (caret == anchor) start else self.boundaryAt(caret));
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

    pub fn selectedText(self: *EditorCore) []const u8 {
        const range = self.selectionRange();
        if (range.start == range.end) return "";
        if (range.end <= self.gap_start) return self.gap_buf[range.start..range.end];
        if (range.start >= self.gap_start) {
            const shift = self.gap_end - self.gap_start;
            return self.gap_buf[range.start + shift .. range.end + shift];
        }
        self.moveGap(range.end);
        return self.gap_buf[range.start..range.end];
    }

    pub fn selectAll(self: *EditorCore) void {
        self.setSelection(0, self.textLen());
    }

    pub fn lineCount(self: *const EditorCore) usize {
        return self.line_starts.items.len;
    }

    fn rawLineStart(self: *const EditorCore, line: usize) usize {
        const base = self.line_starts.items[line];
        if (line >= self.line_delta_at and self.line_delta != 0) {
            return @intCast(@as(isize, @intCast(base)) + self.line_delta);
        }
        return base;
    }

    fn flushLineDelta(self: *EditorCore) void {
        if (self.line_delta != 0) {
            for (self.line_starts.items[self.line_delta_at..]) |*off| {
                off.* = @intCast(@as(isize, @intCast(off.*)) + self.line_delta);
            }
            self.line_delta = 0;
        }
        self.line_delta_at = self.line_starts.items.len;
    }

    fn moveLineDelta(self: *EditorCore, target: usize) void {
        const clamped = @min(target, self.line_starts.items.len);
        if (self.line_delta == 0) {
            self.line_delta_at = clamped;
            return;
        }
        if (clamped > self.line_delta_at) {
            for (self.line_starts.items[self.line_delta_at..clamped]) |*off| {
                off.* = @intCast(@as(isize, @intCast(off.*)) + self.line_delta);
            }
            self.line_delta_at = clamped;
        } else if (clamped < self.line_delta_at) {
            if (self.line_delta > 0 and self.line_starts.items[clamped] < @as(usize, @intCast(self.line_delta))) {
                self.flushLineDelta();
                self.line_delta_at = clamped;
                return;
            }
            for (self.line_starts.items[clamped..self.line_delta_at]) |*off| {
                off.* = @intCast(@as(isize, @intCast(off.*)) - self.line_delta);
            }
            self.line_delta_at = clamped;
        }
    }

    pub fn offsetToLine(self: *const EditorCore, offset: usize) usize {
        var lo: usize = 0;
        var hi = self.line_starts.items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.rawLineStart(mid) <= offset) lo = mid + 1 else hi = mid;
        }
        return lo - 1;
    }

    pub fn lineStart(self: *const EditorCore, line: usize) usize {
        return self.rawLineStart(@min(line, self.lineCount() - 1));
    }

    pub fn lineEnd(self: *const EditorCore, line: usize) usize {
        if (line >= self.lineCount() - 1) return self.textLen();
        return self.rawLineStart(line + 1) - 1;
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
        const removed_len = range.end - range.start;
        const cur_gap = self.gap_end - self.gap_start;
        if (cur_gap + removed_len < added.len) {
            const cur_len = self.textLen();
            const needed_len = cur_len - removed_len + added.len;
            const extra_gap = @max(@as(usize, 64), @min(@as(usize, 64 * 1024), needed_len / 4));
            const new_cap = needed_len + extra_gap;
            const new_buf = try self.allocator.alloc(u8, new_cap);
            const suffix_len = self.gap_buf.len - self.gap_end;
            const new_gap_end = new_cap - suffix_len;
            if (self.gap_start > 0) @memcpy(new_buf[0..self.gap_start], self.gap_buf[0..self.gap_start]);
            if (suffix_len > 0) @memcpy(new_buf[new_gap_end..], self.gap_buf[self.gap_end..]);
            if (self.gap_buf.len > 0) self.allocator.free(self.gap_buf);
            self.gap_buf = new_buf;
            self.gap_end = new_gap_end;
        }
    }

    fn applyReplacement(self: *EditorCore, range: Range, added: []const u8) void {
        const first = self.offsetToLine(range.start) + 1;
        const past = self.offsetToLine(range.end) + 1;
        const removed_len = range.end - range.start;
        self.moveGap(range.start);
        self.gap_end += removed_len;
        if (added.len > 0) {
            @memcpy(self.gap_buf[self.gap_start .. self.gap_start + added.len], added);
            self.gap_start += added.len;
        }
        self.moveLineDelta(past);
        if (past > first) self.line_starts.replaceRangeAssumeCapacity(first, past - first, &.{});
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
        self.line_delta_at = first + count;
        self.line_delta += @as(isize, @intCast(added.len)) - @as(isize, @intCast(removed_len));
        if (self.line_delta == 0) self.line_delta_at = self.line_starts.items.len;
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
                const removed = try self.dupeRange(range, self.allocator);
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
        const floor = self.boundaryAt(inserted_end);
        self.caret = if (floor == inserted_end) floor else self.nextAt(floor);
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
        if (!self.hasSelection()) range.start = self.prevAt(range.start);
        try self.replace(range, "", .atomic);
    }

    pub fn deleteForward(self: *EditorCore) !void {
        var range = self.selectionRange();
        if (!self.hasSelection()) range.end = self.nextAt(range.end);
        try self.replace(range, "", .atomic);
    }

    pub fn deleteWordBack(self: *EditorCore) !void {
        var range = self.selectionRange();
        if (!self.hasSelection()) range.start = self.wordLeftAt(range.start);
        try self.replace(range, "", .atomic);
    }

    pub fn deleteWordForward(self: *EditorCore) !void {
        var range = self.selectionRange();
        if (!self.hasSelection()) range.end = self.wordRightAt(range.end);
        try self.replace(range, "", .atomic);
    }

    /// The caller owns the returned UTF-8 bytes and frees them with allocator.
    pub fn copy(self: *const EditorCore, allocator: Allocator) ![]u8 {
        return self.dupeRange(self.selectionRange(), allocator);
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
        self.go(if (!extend and self.hasSelection()) self.selectionRange().start else self.prevAt(self.caret), extend);
    }

    pub fn moveRight(self: *EditorCore, extend: bool) void {
        self.go(if (!extend and self.hasSelection()) self.selectionRange().end else self.nextAt(self.caret), extend);
    }

    pub fn moveWordLeft(self: *EditorCore, extend: bool) void {
        self.go(if (!extend and self.hasSelection()) self.selectionRange().start else self.wordLeftAt(self.caret), extend);
    }

    pub fn moveWordRight(self: *EditorCore, extend: bool) void {
        self.go(if (!extend and self.hasSelection()) self.selectionRange().end else self.wordRightAt(self.caret), extend);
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
        self.go(self.textLen(), extend);
    }

    /// The vertical movement methods use this width. visualMetrics also sets it.
    pub fn setWrapColumns(self: *EditorCore, columns: usize) void {
        if (columns == self.wrap_columns) return;
        self.preferred_column = null;
        self.upstream_affinity = false;
        self.wrap_columns = columns;
    }

    fn rowFromInLine(self: *const EditorCore, line_bytes: []const u8, line_start: usize, start: usize) Range {
        var rows = Rows.init(line_bytes, start - line_start, self.wrap_columns, self.options.tab_width);
        const rel = rows.nextRow();
        return .{ .start = line_start + rel.start, .end = line_start + rel.end };
    }

    const LocatedRow = struct { row: Range, prior: ?Range };

    fn locateRowInLine(self: *const EditorCore, line_bytes: []const u8, line_start: usize, offset: usize, upstream: bool) LocatedRow {
        const rel_end = line_bytes.len;
        const rel_off = offset - line_start;
        var rows = Rows.init(line_bytes, 0, self.wrap_columns, self.options.tab_width);
        var row = rows.nextRow();
        var prior: ?Range = null;
        while (row.end < rel_end and (row.end < rel_off or (row.end == rel_off and !upstream))) {
            prior = .{ .start = line_start + row.start, .end = line_start + row.end };
            row = rows.nextRow();
        }
        return .{
            .row = .{ .start = line_start + row.start, .end = line_start + row.end },
            .prior = prior,
        };
    }

    fn vertical(self: *EditorCore, down: bool, extend: bool) void {
        const line = self.offsetToLine(self.caret);
        var cur_stack: [1024]u8 = undefined;
        const cur_lv = self.borrowLine(line, &cur_stack);
        defer cur_lv.deinit(self.allocator);
        const current = self.locateRowInLine(cur_lv.bytes, cur_lv.start, self.caret, self.upstream_affinity);
        var target_line = line;
        var tgt_stack: [1024]u8 = undefined;
        var tgt_lv: ?LineView = null;
        defer if (tgt_lv) |lv| lv.deinit(self.allocator);
        const target = target: {
            if (down) {
                if (current.row.end < self.lineEnd(line)) break :target self.rowFromInLine(cur_lv.bytes, cur_lv.start, current.row.end);
                if (line + 1 >= self.lineCount()) return;
                target_line = line + 1;
                tgt_lv = self.borrowLine(target_line, &tgt_stack);
                break :target self.rowFromInLine(tgt_lv.?.bytes, tgt_lv.?.start, tgt_lv.?.start);
            }
            if (current.prior) |prior| break :target prior;
            if (line == 0) return;
            target_line = line - 1;
            tgt_lv = self.borrowLine(target_line, &tgt_stack);
            break :target self.locateRowInLine(tgt_lv.?.bytes, tgt_lv.?.start, self.lineEnd(target_line), false).row;
        };
        const preferred = self.preferred_column orelse p: {
            var clusters = trustedGraphemes(cur_lv.bytes[0 .. self.caret - cur_lv.start], current.row.start - cur_lv.start);
            var col: usize = 0;
            while (clusters.next()) |cluster| col +|= cellWidth(cluster, col, self.options.tab_width);
            break :p col;
        };
        const t_lv = tgt_lv orelse cur_lv;
        var offset = target.start;
        var column: usize = 0;
        var clusters = trustedGraphemes(t_lv.bytes[0 .. target.end - t_lv.start], offset - t_lv.start);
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
        const total = self.textLen();
        var at = self.boundaryAt(offset);
        if (clicks >= 3) {
            const line = self.offsetToLine(at);
            self.setSelection(self.lineStart(line), if (line + 1 < self.lineCount()) self.lineStart(line + 1) else total);
        } else if (clicks == 2 and total != 0) {
            if (at == total) at = self.prevAt(at);
            const segment = self.wordAtOffset(at);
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
        const before_p = self.rangeParts(self.lineStart(self.offsetToLine(range.start)), range.start);
        const after_p = self.rangeParts(range.end, self.lineEnd(self.offsetToLine(range.end)));
        const before_len = before_p[0].len + before_p[1].len;
        const after_len = after_p[0].len + after_p[1].len;
        try self.preview_line.ensureTotalCapacity(self.allocator, before_len + normalized.len + after_len);
        if (self.ime_range == null) self.imeStart();
        self.preview_line.clearRetainingCapacity();
        self.preview_line.appendSliceAssumeCapacity(before_p[0]);
        self.preview_line.appendSliceAssumeCapacity(before_p[1]);
        self.preview_line.appendSliceAssumeCapacity(normalized);
        self.preview_line.appendSliceAssumeCapacity(after_p[0]);
        self.preview_line.appendSliceAssumeCapacity(after_p[1]);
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

    fn triggerBoundaryAt(self: *const EditorCore, offset: usize) bool {
        if (offset == 0) return true;
        const prior = self.scalarAt(self.prevAt(offset));
        return wordClass(prior) == .space or prior == '(' or prior == '[' or prior == '{';
    }

    pub fn activeTrigger(self: *EditorCore) ?Trigger {
        if (self.ime_range != null or self.hasSelection()) return null;
        const total = self.textLen();
        var start = self.caret;
        while (start != 0) {
            const before = self.scalarStartAt(start - 1);
            const cp = self.scalarAt(before);
            if (cp == '/' and self.triggerBoundaryAt(before)) break;
            if (!isQueryChar(cp) and cp != '/' and cp != '\\') break;
            start = before;
        }
        if (start == 0) return null;
        const marker = start - 1;
        const kind: TriggerKind = switch (self.byteAt(marker)) {
            '@' => .mention,
            '/' => .slash,
            else => return null,
        };
        if (!self.triggerBoundaryAt(marker) or self.boundaryAt(marker) != marker) return null;
        var end = self.caret;
        while (end < total) {
            const cp = self.scalarAt(end);
            if (!isQueryChar(cp) and !(kind == .mention and (cp == '/' or cp == '\\'))) break;
            end = self.nextAt(end);
        }
        const query: []const u8 = if (start == self.caret)
            ""
        else if (self.caret <= self.gap_start)
            self.gap_buf[start..self.caret]
        else if (start >= self.gap_start) blk: {
            const shift = self.gap_end - self.gap_start;
            break :blk self.gap_buf[start + shift .. self.caret + shift];
        } else blk: {
            self.moveGap(self.caret);
            break :blk self.gap_buf[start..self.caret];
        };
        return .{ .kind = kind, .query = query, .range = .{ .start = marker, .end = end } };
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
            var stack: [1024]u8 = undefined;
            if (self.composition()) |ime| {
                flow.caret = ime.range.start + ime.caret_utf8_offset;
                flow.upstream = false;
                const first = self.offsetToLine(ime.range.start);
                const last = self.offsetToLine(ime.range.end);
                while (line < first) : (line += 1) {
                    const lv = self.borrowLine(line, &stack);
                    defer lv.deinit(self.allocator);
                    flow.addLine(lv.bytes);
                }
                if (self.preview_line.items.len != 0) {
                    var lines = std.mem.splitScalar(u8, self.preview_line.items, '\n');
                    while (lines.next()) |part| flow.addLine(part);
                } else {
                    // imeStart can hide a selection before the first preedit update.
                    // Join the surviving fragments for measurement without allocating.
                    const start = self.lineStart(first);
                    const end = self.lineEnd(last);
                    const pre = self.rangeParts(start, ime.range.start);
                    const suf = self.rangeParts(ime.range.end, end);
                    const joined_len = pre[0].len + pre[1].len + suf[0].len + suf[1].len;
                    if (joined_len <= stack.len) {
                        var pos: usize = 0;
                        for ([_][]const u8{ pre[0], pre[1], suf[0], suf[1] }) |seg| {
                            if (seg.len > 0) {
                                @memcpy(stack[pos .. pos + seg.len], seg);
                                pos += seg.len;
                            }
                        }
                        flow.addLine(stack[0..pos]);
                    } else {
                        const removed = ime.range.end - ime.range.start;
                        const flat = self.text();
                        if (removed == 0 or ime.range.start == start) {
                            flow.addLine(flat[start + removed .. end]);
                        } else if (ime.range.end == end) {
                            flow.addLine(flat[start..ime.range.start]);
                        } else {
                            const prefix_and_selection = self.gap_buf[start..ime.range.end];
                            std.mem.rotate(u8, prefix_and_selection, ime.range.start - start);
                            defer std.mem.rotate(u8, prefix_and_selection, removed);
                            flow.addLine(self.gap_buf[start + removed .. end]);
                        }
                    }
                }
                line = last + 1;
            }
            while (line < self.lineCount()) : (line += 1) {
                const lv = self.borrowLine(line, &stack);
                defer lv.deinit(self.allocator);
                flow.addLine(lv.bytes);
            }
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
    if (unicode.isWhitespace(cp)) return .space;
    return switch (cp) {
        'a'...'z', 'A'...'Z', '0'...'9', '_' => .word,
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
    try std.testing.expectEqual(@as(usize, 3), e.lineCount());
    try std.testing.expectEqual(@as(usize, 0), e.lineStart(0));
    try std.testing.expectEqual(@as(usize, 9), e.lineStart(1));
    try std.testing.expectEqual(@as(usize, 13), e.lineStart(2));
    try std.testing.expectEqual(@as(usize, 1), e.offsetToLine(12));
    e.setSelection(3, 7);
    try std.testing.expectEqualStrings("中", e.selectedText());
    e.moveRight(false);
    try std.testing.expectEqual(@as(usize, 4), e.caret);
    e.moveRight(true);
    const copied = try e.cut(a);
    defer a.free(copied);
    try std.testing.expectEqualStrings("🙂", copied);
    try std.testing.expectEqual(@as(usize, 3), e.lineCount());
    try std.testing.expectEqual(@as(usize, 0), e.lineStart(0));
    try std.testing.expectEqual(@as(usize, 5), e.lineStart(1));
    try std.testing.expectEqual(@as(usize, 9), e.lineStart(2));
    try e.paste(copied);
    e.moveLeft(false);
    try e.backspace();
    try e.deleteForward();
    try std.testing.expectEqualStrings("a\n二\n", e.text());
    e.setSelection(1, 5);
    try e.insertText("X\nY\n");
    try std.testing.expectEqualStrings("aX\nY\n\n", e.text());
    try std.testing.expectEqual(@as(usize, 4), e.lineCount());
    try std.testing.expectEqual(@as(usize, 0), e.lineStart(0));
    try std.testing.expectEqual(@as(usize, 3), e.lineStart(1));
    try std.testing.expectEqual(@as(usize, 5), e.lineStart(2));
    try std.testing.expectEqual(@as(usize, 6), e.lineStart(3));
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

test "Unicode spacing separates mentions without splitting joined text" {
    for ([_]u21{ '\t', 0x85, 0xa0, 0x2009, 0x202f, 0x3000 }) |cp| {
        try std.testing.expectEqual(WordClass.space, wordClass(cp));
    }
    try std.testing.expectEqual(WordClass.ideograph, wordClass('字'));
    try std.testing.expectEqual(WordClass.punct, wordClass(0x200d));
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

test "lazy line_delta matches direct newline scan across 20k lines and jumping edits" {
    const a = std.testing.allocator;
    var e = try EditorCore.init(a, .{});
    defer e.deinit();

    var seed: std.ArrayList(u8) = .empty;
    defer seed.deinit(a);
    for (0..20_000) |_| try seed.appendSlice(a, "alpha beta\n");
    try e.setText(seed.items);
    try std.testing.expectEqual(@as(usize, 20_001), e.lineCount());

    // Repeated typing on line 3 (O(1) lazy delta accumulation).
    e.setSelection(e.lineStart(3) + 2, e.lineStart(3) + 2);
    for (0..25) |_| try e.insertText("XYZ");
    // Jump forward to line 10,000 and insert multiple lines.
    e.setSelection(e.lineStart(10_000), e.lineStart(10_000));
    try e.insertText("L1\nL2\nL3");
    // Jump back to line 0 (tests underflow flush guard when line_delta > lineStart(0)).
    e.setSelection(0, 0);
    try e.insertText("HEAD ");
    // Delete across lines near the end.
    e.setSelection(e.lineStart(19_990), e.lineStart(19_995) + 3);
    try e.backspace();

    const buf = e.text();
    var expected: std.ArrayList(usize) = .empty;
    defer expected.deinit(a);
    try expected.append(a, 0);
    for (buf, 0..) |ch, i| {
        if (ch == '\n') try expected.append(a, i + 1);
    }
    try std.testing.expectEqual(expected.items.len, e.lineCount());
    for (expected.items, 0..) |start, line_idx| {
        try std.testing.expectEqual(start, e.lineStart(line_idx));
        try std.testing.expectEqual(line_idx, e.offsetToLine(start));
    }
}

test "Gap Buffer supports O(1) head edits on 200k-line documents without collapsing gap during line reads or equality checks" {
    const a = std.testing.allocator;
    var e = try EditorCore.init(a, .{});
    defer e.deinit();

    // Build a ~200,000-line (~4.4 MB) document.
    const unit = "const value: usize = 42;\n";
    const lines_n: usize = 200_000;
    const raw = try a.alloc(u8, unit.len * lines_n);
    defer a.free(raw);
    for (0..lines_n) |i| @memcpy(raw[i * unit.len ..][0..unit.len], unit);

    try e.setText(raw);
    try std.testing.expectEqual(lines_n + 1, e.lineCount());
    try std.testing.expect(e.eqlText(raw));

    // Type 256 characters + newlines at byte 0 (worst case for a flat ArrayList).
    e.setSelection(0, 0);
    for (0..64) |_| {
        try e.insertText("abcd");
    }
    try e.insertNewline();
    // Gap must stay right at the edit site (~257), never collapsed to the 4.4 MB tail.
    try std.testing.expect(e.gap_start == 257);
    try std.testing.expect(e.gap_end > e.gap_start);
    try std.testing.expect(!e.eqlText(raw));
    try std.testing.expectEqual(lines_n + 2, e.lineCount());

    // Zero-collapse line reads work on line 0 (before gap), line 1 (after gap), and last line.
    var scratch: std.ArrayList(u8) = .empty;
    defer scratch.deinit(a);
    const l0 = try e.lineSliceInto(0, &scratch, a);
    try std.testing.expectEqual(@as(usize, 256), l0.len);
    try std.testing.expect(std.mem.startsWith(u8, l0, "abcdabcd"));
    const l1 = try e.lineSliceInto(1, &scratch, a);
    try std.testing.expectEqualStrings("const value: usize = 42;", l1);
    const l_last = try e.lineSliceInto(lines_n, &scratch, a);
    try std.testing.expectEqualStrings("const value: usize = 42;", l_last);
    // Gap STILL remained at byte 257 after eqlText and lineSliceInto!
    try std.testing.expectEqual(@as(usize, 257), e.gap_start);

    // Undo/redo restore exact equality.
    try std.testing.expect(try e.undo()); // undo newline
    try std.testing.expect(try e.undo()); // undo coalesced typing burst
    try std.testing.expect(e.eqlText(raw));
    try std.testing.expect(try e.redo());
    try std.testing.expect(try e.redo());
    try std.testing.expectEqual(lines_n + 2, e.lineCount());
}
