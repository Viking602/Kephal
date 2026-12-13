//! Interactive terminal viewer of `kephal history` (Go internal/cli/history_viewer.go and
//! history_tty_{linux,darwin,windows,other}.go).
//!
//! history.zig builds the transcript lines and key markers (history.Viewer). This file adds the
//! keyboard state, the ANSI frame, raw terminal mode and the input loop.
//! The loop reads keys through the Term interface, so tests drive it with scripted bytes.
//! Go does not poll the daemon while the viewer is open, and this port does not poll either.
const std = @import("std");
const builtin = @import("builtin");
const args = @import("args.zig");
const history = @import("history.zig");

const Allocator = std.mem.Allocator;
const Marker = history.Marker;
const MarkerKind = history.MarkerKind;
const displayWidth = history.displayWidth;
const runeWidth = history.runeWidth;

/// Go supports raw mode on Linux, macOS and Windows (history_tty_other.go prints plain text elsewhere).
const supported = switch (builtin.os.tag) {
    .linux, .macos, .windows => true,
    else => false,
};
const is_windows = builtin.os.tag == .windows;

pub const Size = struct { width: usize, height: usize };

/// Go runHistoryTUI: alternate screen, hidden cursor, cleared screen.
pub const enter_screen = "\x1b[?1049h\x1b[?25l\x1b[2J";
/// Go runHistoryTUI restore: reset colors, show the cursor, leave the alternate screen.
pub const leave_screen = "\x1b[0m\x1b[?25h\x1b[?1049l";

/// The loop wakes at this interval to check the terminal size and the stop flag
/// (Go polls the size every 300 ms on Windows and uses SIGWINCH elsewhere).
const tick_ms: i32 = 100;

// ── key decoding (Go decodeHistoryKey) ────────────────────────────────

pub const KeyKind = enum { none, rune, up, down, page_up, page_down, home, end, enter, escape, tab, ctrl_c, ctrl_d, ctrl_u };

pub const Key = struct {
    kind: KeyKind = .none,
    rune: u21 = 0,
};

pub const Decoded = struct { key: Key, len: usize };

/// Decodes one key event (VT/ANSI arrows, Home, End, PageUp and PageDown included) from raw input.
pub fn decodeKey(buf: []const u8) Decoded {
    if (buf.len == 0) return .{ .key = .{}, .len = 0 };
    switch (buf[0]) {
        0x03 => return .{ .key = .{ .kind = .ctrl_c }, .len = 1 },
        0x04 => return .{ .key = .{ .kind = .ctrl_d }, .len = 1 },
        0x15 => return .{ .key = .{ .kind = .ctrl_u }, .len = 1 },
        '\r', '\n' => return .{ .key = .{ .kind = .enter }, .len = 1 },
        '\t' => return .{ .key = .{ .kind = .tab }, .len = 1 },
        0x1b => return decodeEscape(buf),
        else => {},
    }
    const n = std.unicode.utf8ByteSequenceLength(buf[0]) catch return .{ .key = .{}, .len = 1 };
    if (n > buf.len) return .{ .key = .{}, .len = 1 };
    const r = std.unicode.utf8Decode(buf[0..n]) catch return .{ .key = .{}, .len = 1 };
    return .{ .key = .{ .kind = .rune, .rune = r }, .len = n };
}

fn decodeEscape(buf: []const u8) Decoded {
    if (buf.len == 1) return .{ .key = .{ .kind = .escape }, .len = 1 };
    if (buf[1] == '[') {
        if (buf.len >= 3) {
            switch (buf[2]) {
                'A' => return .{ .key = .{ .kind = .up }, .len = 3 },
                'B' => return .{ .key = .{ .kind = .down }, .len = 3 },
                'H' => return .{ .key = .{ .kind = .home }, .len = 3 },
                'F' => return .{ .key = .{ .kind = .end }, .len = 3 },
                '1', '4', '5', '6', '7', '8' => if (buf.len >= 4 and buf[3] == '~') {
                    const kind: KeyKind = switch (buf[2]) {
                        '1', '7' => .home,
                        '4', '8' => .end,
                        '5' => .page_up,
                        else => .page_down,
                    };
                    return .{ .key = .{ .kind = kind }, .len = 4 };
                },
                else => {},
            }
        }
        // Consume an unknown CSI sequence up to and including its final byte.
        var i: usize = 2;
        while (i < buf.len and (buf[i] < 0x40 or buf[i] > 0x7e)) i += 1;
        if (i < buf.len) i += 1;
        return .{ .key = .{}, .len = i };
    }
    if (buf[1] == 'O' and buf.len >= 3) {
        const kind: KeyKind = switch (buf[2]) {
            'A' => .up,
            'B' => .down,
            'H' => .home,
            'F' => .end,
            else => .none,
        };
        return .{ .key = .{ .kind = kind }, .len = 3 };
    }
    return .{ .key = .{ .kind = .escape }, .len = 1 };
}

// ── viewer state (Go historyViewer) ───────────────────────────────────

pub const Mode = enum { browse, picker, help };

pub const Filter = enum {
    all,
    user,
    err,
    waiting,

    fn matches(f: Filter, k: MarkerKind) bool {
        return switch (f) {
            .user => k == .user,
            .err => k == .@"error" or k == .interrupted,
            .waiting => k == .waiting,
            .all => true,
        };
    }
    fn label(f: Filter) []const u8 {
        return switch (f) {
            .user => "User",
            .err => "Err/Int",
            .waiting => "Wait",
            .all => "All",
        };
    }
    fn lowerLabel(f: Filter) []const u8 {
        return switch (f) {
            .user => "user",
            .err => "err/int",
            .waiting => "wait",
            .all => "all",
        };
    }
};

fn ansiColor(k: MarkerKind) []const u8 {
    return switch (k) {
        .user => "36",
        .@"error" => "31",
        .interrupted => "33",
        .waiting => "35",
    };
}

fn railSymbol(k: MarkerKind) []const u8 {
    return switch (k) {
        .@"error" => "!",
        .waiting => "?",
        .interrupted => "~",
        .user => "•",
    };
}

fn priority(k: MarkerKind) u8 {
    return switch (k) {
        .@"error" => 4,
        .waiting => 3,
        .interrupted => 2,
        .user => 1,
    };
}

/// Go contentWidth for a terminal width: 3 columns go to the scrollbar rail from 54 columns.
pub fn contentWidth(width_in: usize) usize {
    const width = @max(24, width_in);
    var w = width;
    if (width >= 54) w -= 3;
    if (w < 16) w = @max(12, width);
    return w;
}

fn clampInt(v: isize, lo: isize, hi: isize) isize {
    if (hi < lo) return lo;
    return @max(lo, @min(hi, v));
}

fn roundI(x: f64) isize {
    return @intFromFloat(@round(x));
}

pub const State = struct {
    v: *history.Viewer,
    /// Scratch memory for one frame; render frees it before it returns.
    gpa: Allocator,
    width: isize = 80,
    height: isize = 24,
    top: isize = 0,
    highlight_line: isize = -1,
    highlight_marker: isize = -1,
    mode: Mode = .browse,
    picker_filter: Filter = .all,
    picker_cursor: isize = 0,
    picker_scroll: isize = 0,
    note_buf: [160]u8 = undefined,
    note_len: usize = 0,
    quit: bool = false,

    /// Go newHistoryViewer: lay out at the size and show the latest message.
    pub fn init(s: *State, width: usize, height: usize) !void {
        try s.resize(width, height);
        s.jumpToEnd();
    }

    pub fn note(s: *const State) []const u8 {
        return s.note_buf[0..s.note_len];
    }

    fn setNote(s: *State, comptime fmt: []const u8, fmt_args: anytype) void {
        const out = std.fmt.bufPrint(&s.note_buf, fmt, fmt_args) catch s.note_buf[0..];
        s.note_len = out.len;
    }

    fn markers(s: *const State) []const Marker {
        return s.v.markers.items;
    }

    fn lineCount(s: *const State) isize {
        return @intCast(s.v.lines.items.len);
    }

    fn markerCount(s: *const State) isize {
        return @intCast(s.v.markers.items.len);
    }

    fn markerLine(s: *const State, idx: isize) isize {
        return @intCast(s.markers()[@intCast(idx)].line);
    }

    fn railEnabled(s: *const State) bool {
        return s.width >= 54;
    }

    pub fn showRail(s: *const State) bool {
        return s.railEnabled() and s.lineCount() > 0;
    }

    pub fn bodyRows(s: *const State) isize {
        return @max(1, s.height - 2);
    }

    pub fn maxTop(s: *const State) isize {
        return @max(0, s.lineCount() - s.bodyRows());
    }

    /// Go Resize: re-wrap at the new width and keep the pinned marker or the scroll ratio.
    pub fn resize(s: *State, width_in: usize, height_in: usize) !void {
        const width: isize = if (width_in == 0) 80 else @intCast(width_in);
        const height: isize = if (height_in == 0) 24 else @intCast(height_in);
        const prev_max = s.maxTop();
        var prev_ratio: f64 = 0;
        if (prev_max > 0) prev_ratio = @as(f64, @floatFromInt(s.top)) / @as(f64, @floatFromInt(prev_max));
        const pinned = s.highlight_marker;
        s.width = @max(24, width);
        s.height = @max(5, height);
        s.v.cw = contentWidth(@intCast(s.width));
        try s.v.build();
        if (pinned >= 0 and pinned < s.markerCount()) {
            s.highlight_line = s.markerLine(pinned);
            s.scrollToLine(s.highlight_line);
            return;
        }
        if (prev_max > 0) {
            s.top = clampInt(roundI(prev_ratio * @as(f64, @floatFromInt(s.maxTop()))), 0, s.maxTop());
        } else {
            s.top = clampInt(s.top, 0, s.maxTop());
        }
    }

    fn scrollToLine(s: *State, line: isize) void {
        // Keep one line of context above the target when possible.
        const target = if (line > 0) line - 1 else line;
        s.top = clampInt(target, 0, s.maxTop());
    }

    pub fn jumpToTop(s: *State) void {
        s.top = 0;
        s.highlight_line = -1;
        s.highlight_marker = -1;
        s.setNote("Top", .{});
    }

    pub fn jumpToEnd(s: *State) void {
        s.top = s.maxTop();
        s.highlight_line = -1;
        s.highlight_marker = -1;
        s.setNote("Latest", .{});
    }

    fn jumpToMarker(s: *State, idx: isize) bool {
        if (idx < 0 or idx >= s.markerCount()) return false;
        const m = s.markers()[@intCast(idx)];
        s.highlight_marker = idx;
        s.highlight_line = @intCast(m.line);
        s.scrollToLine(s.highlight_line);
        s.setNote("Jumped to #{d}/{d} [{s}]", .{ m.index, s.markers().len, m.kind.label() });
        return true;
    }

    /// Go ActiveMarkerIndex: the key marker that belongs to the current viewport.
    pub fn activeMarkerIndex(s: *const State) isize {
        if (s.markerCount() == 0) return -1;
        const end = s.top + s.bodyRows();
        if (s.highlight_marker >= 0 and s.highlight_marker < s.markerCount()) {
            const line = s.markerLine(s.highlight_marker);
            if (line >= s.top and line < end) return s.highlight_marker;
        }
        var best: isize = 0;
        for (s.markers(), 0..) |m, i| {
            const line: isize = @intCast(m.line);
            if (line >= s.top and line < end) return @intCast(i);
            if (line <= s.top) best = @intCast(i);
        }
        return best;
    }

    fn kindAt(s: *const State, idx: isize) MarkerKind {
        return s.markers()[@intCast(idx)].kind;
    }

    /// Go JumpMarkerRelative: step to the next (delta > 0) or previous key message that matches filter.
    fn jumpMarkerRelative(s: *State, delta: isize, filter: Filter) bool {
        if (s.markerCount() == 0) {
            s.setNote("No key messages", .{});
            return false;
        }
        var cur = s.activeMarkerIndex();
        if (cur < 0) cur = 0;
        if (delta > 0) {
            var i = cur + 1;
            while (i < s.markerCount()) : (i += 1) {
                if (filter.matches(s.kindAt(i))) return s.jumpToMarker(i);
            }
            if (filter.matches(s.kindAt(cur)) and s.highlight_marker != cur) return s.jumpToMarker(cur);
            s.setNote("Last {s} marker", .{filter.lowerLabel()});
            return false;
        }
        if (delta < 0) {
            if (s.highlight_marker != cur and s.markerLine(cur) < s.top and filter.matches(s.kindAt(cur))) return s.jumpToMarker(cur);
            var i = cur - 1;
            while (i >= 0) : (i -= 1) {
                if (filter.matches(s.kindAt(i))) return s.jumpToMarker(i);
            }
            if (filter.matches(s.kindAt(cur)) and s.highlight_marker != cur) return s.jumpToMarker(cur);
            s.setNote("First {s} marker", .{filter.lowerLabel()});
            return false;
        }
        return false;
    }

    fn filteredCount(s: *const State, filter: Filter) isize {
        var n: isize = 0;
        for (s.markers()) |m| {
            if (filter.matches(m.kind)) n += 1;
        }
        return n;
    }

    /// The marker index of the n-th marker that matches filter, or -1.
    fn filteredAt(s: *const State, filter: Filter, n: isize) isize {
        var seen: isize = 0;
        for (s.markers(), 0..) |m, i| {
            if (!filter.matches(m.kind)) continue;
            if (seen == n) return @intCast(i);
            seen += 1;
        }
        return -1;
    }

    fn openPicker(s: *State) void {
        s.mode = .picker;
        s.note_len = 0;
        if (s.filteredCount(s.picker_filter) == 0 and s.picker_filter != .all) s.picker_filter = .all;
        const active = s.activeMarkerIndex();
        s.picker_cursor = 0;
        var fi: isize = 0;
        for (s.markers(), 0..) |m, i| {
            if (!s.picker_filter.matches(m.kind)) continue;
            if (@as(isize, @intCast(i)) == active) {
                s.picker_cursor = fi;
                break;
            }
            fi += 1;
        }
        s.ensurePickerCursorVisible(s.filteredCount(s.picker_filter));
    }

    fn ensurePickerCursorVisible(s: *State, total: isize) void {
        if (total <= 0) {
            s.picker_cursor = 0;
            s.picker_scroll = 0;
            return;
        }
        s.picker_cursor = clampInt(s.picker_cursor, 0, total - 1);
        const list_rows: isize = @max(1, s.bodyRows() - 2);
        if (s.picker_cursor < s.picker_scroll) s.picker_scroll = s.picker_cursor;
        if (s.picker_cursor >= s.picker_scroll + list_rows) s.picker_scroll = s.picker_cursor - list_rows + 1;
        s.picker_scroll = clampInt(s.picker_scroll, 0, @max(0, total - list_rows));
    }

    fn scrollBy(s: *State, delta: isize) void {
        s.top = clampInt(s.top + delta, 0, s.maxTop());
        s.highlight_marker = -1;
        s.note_len = 0;
    }

    /// Go HandleKey: applies one key and returns true when the viewer quits.
    pub fn handleKey(s: *State, k: Key) bool {
        if (k.kind == .ctrl_c) {
            s.quit = true;
            return true;
        }
        switch (s.mode) {
            .help => {
                if (k.kind != .none) s.mode = .browse;
                return false;
            },
            .picker => {
                s.pickerKey(k);
                return false;
            },
            .browse => {},
        }
        const half_page: isize = @max(1, @divTrunc(s.bodyRows(), 2));
        const full_page: isize = @max(1, s.bodyRows() - 1);
        switch (k.kind) {
            .up => s.scrollBy(-1),
            .down => s.scrollBy(1),
            .page_up => s.scrollBy(-full_page),
            .page_down => s.scrollBy(full_page),
            .ctrl_u => s.scrollBy(-half_page),
            .ctrl_d => s.scrollBy(half_page),
            .home => s.jumpToTop(),
            .end => s.jumpToEnd(),
            .tab => s.openPicker(),
            .rune => switch (k.rune) {
                'q' => {
                    s.quit = true;
                    return true;
                },
                'j' => s.scrollBy(1),
                'k' => s.scrollBy(-1),
                ' ' => s.scrollBy(full_page),
                'b' => s.scrollBy(-full_page),
                'g' => s.jumpToTop(),
                'G' => s.jumpToEnd(),
                ']', 'n' => _ = s.jumpMarkerRelative(1, .all),
                '[', 'p' => _ = s.jumpMarkerRelative(-1, .all),
                'u' => _ = s.jumpMarkerRelative(1, .user),
                'U' => _ = s.jumpMarkerRelative(-1, .user),
                'e' => _ = s.jumpMarkerRelative(1, .err),
                'E' => _ = s.jumpMarkerRelative(-1, .err),
                'w' => _ = s.jumpMarkerRelative(1, .waiting),
                'W' => _ = s.jumpMarkerRelative(-1, .waiting),
                'm', '/' => s.openPicker(),
                '?', 'h' => s.mode = .help,
                else => {},
            },
            else => {},
        }
        return s.quit;
    }

    fn pickerKey(s: *State, k: Key) void {
        const total = s.filteredCount(s.picker_filter);
        const step: isize = @max(1, s.bodyRows() - 3);
        switch (k.kind) {
            .escape, .tab => s.mode = .browse,
            .up => s.movePicker(s.picker_cursor - 1, total),
            .down => s.movePicker(s.picker_cursor + 1, total),
            .page_up => s.movePicker(s.picker_cursor - step, total),
            .page_down => s.movePicker(s.picker_cursor + step, total),
            .home => s.movePicker(0, total),
            .end => s.movePicker(@max(0, total - 1), total),
            .enter => {
                s.mode = .browse;
                if (s.picker_cursor >= 0 and s.picker_cursor < total) {
                    _ = s.jumpToMarker(s.filteredAt(s.picker_filter, s.picker_cursor));
                }
            },
            .rune => switch (k.rune) {
                'q', 'm' => s.mode = .browse,
                'k' => s.movePicker(s.picker_cursor - 1, total),
                'j' => s.movePicker(s.picker_cursor + 1, total),
                'g' => s.movePicker(0, total),
                'G' => s.movePicker(@max(0, total - 1), total),
                '1' => s.setFilter(.all),
                '2' => s.setFilter(.user),
                '3' => s.setFilter(.err),
                '4' => s.setFilter(.waiting),
                else => {},
            },
            else => {},
        }
    }

    fn movePicker(s: *State, cursor: isize, total: isize) void {
        s.picker_cursor = cursor;
        s.ensurePickerCursorVisible(total);
    }

    fn setFilter(s: *State, f: Filter) void {
        s.picker_filter = f;
        s.picker_cursor = 0;
        s.picker_scroll = 0;
    }

    pub fn positionPercent(s: *const State) isize {
        const mt = s.maxTop();
        if (mt <= 0) return 100;
        return clampInt(roundI(@as(f64, @floatFromInt(s.top)) * 100.0 / @as(f64, @floatFromInt(mt))), 0, 100);
    }

    // ── frame rendering (Go Render) ──

    /// Go Render: one full ANSI frame of exactly width x height cells, without a trailing newline.
    pub fn render(s: *State, w: *std.Io.Writer) !void {
        var arena_state: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const width: usize = @intCast(s.width);
        try w.writeAll("\x1b[H");
        try w.writeAll("\x1b[7m");
        try writePadded(w, a, try s.headerText(a), width);
        try w.writeAll("\x1b[0m\x1b[K\r\n");
        const body_h: usize = @intCast(s.bodyRows());
        switch (s.mode) {
            .picker => try s.renderPickerBody(w, a, body_h),
            .help => try s.renderHelpBody(w, a, body_h),
            .browse => try s.renderBrowseBody(w, a, body_h),
        }
        try w.writeAll("\x1b[7m");
        try writePadded(w, a, s.footerText(a), width);
        try w.writeAll("\x1b[0m\x1b[K");
    }

    pub fn headerText(s: *const State, a: Allocator) ![]const u8 {
        const title = history.firstNonEmpty(&.{ history.str(s.v.thread, "Title"), history.str(s.v.thread, "ID"), "Conversation" });
        const pct = s.positionPercent();
        const total = s.lineCount();
        const start_line = @min(total, s.top + 1);
        const end_line = @min(total, s.top + s.bodyRows());
        var marker_part: []const u8 = "";
        if (s.markerCount() > 0) {
            const active = s.activeMarkerIndex();
            if (active >= 0) {
                const m = s.markers()[@intCast(active)];
                marker_part = try std.fmt.allocPrint(a, " [{d}/{d} {s}]", .{ m.index, s.markers().len, m.kind.label() });
            }
        }
        const width: usize = @intCast(s.width);
        if (width < 52) {
            var right = try std.fmt.allocPrint(a, " {d}%{s}", .{ pct, marker_part });
            var right_w = displayWidth(right);
            if (right_w + 1 >= width) {
                right = try std.fmt.allocPrint(a, " {d}%", .{pct});
                right_w = displayWidth(right);
            }
            if (right_w + 1 >= width) return truncateDisplay(a, std.mem.trimStart(u8, right, " "), width);
            const left = try std.mem.concat(a, u8, &.{ " ", try truncateDisplay(a, title, width - right_w - 1) });
            const gap = width -| (displayWidth(left) + right_w);
            return join3(a, left, gap, right);
        }
        const right = try std.fmt.allocPrint(a, " L {d}-{d}/{d} ({d}%){s} ", .{ start_line, end_line, total, pct, marker_part });
        const right_w = displayWidth(right);
        const prefix = " Kephal · ";
        const prefix_w = displayWidth(prefix);
        if (width >= right_w + prefix_w + 1 + 4) {
            const left = try std.mem.concat(a, u8, &.{ prefix, try truncateDisplay(a, title, width - right_w - prefix_w - 1) });
            return join3(a, left, @max(1, width -| (displayWidth(left) + right_w)), right);
        }
        if (width >= right_w + 2 + 4) {
            const left = try std.mem.concat(a, u8, &.{ " ", try truncateDisplay(a, title, width - right_w - 2) });
            return join3(a, left, @max(1, width -| (displayWidth(left) + right_w)), right);
        }
        if (right_w <= width) return join3(a, "", width - right_w, right);
        const compact = try std.fmt.allocPrint(a, " {d}%{s} ", .{ pct, marker_part });
        const cr_w = displayWidth(compact);
        if (cr_w <= width) {
            if (width >= cr_w + 2 + 2) {
                const left = try std.mem.concat(a, u8, &.{ " ", try truncateDisplay(a, title, width - cr_w - 2) });
                return join3(a, left, @max(1, width -| (displayWidth(left) + cr_w)), compact);
            }
            return join3(a, "", width - cr_w, compact);
        }
        return truncateDisplay(a, std.mem.trim(u8, compact, " "), width);
    }

    pub fn footerText(s: *const State, a: Allocator) []const u8 {
        const narrow = s.width < 56;
        switch (s.mode) {
            .picker => return if (narrow)
                " [j/k]Move [1-4]Filter [Enter]Jump [Esc]Back"
            else
                " j/k Move · 1 All · 2 User · 3 Err/Int · 4 Wait · Enter Jump · Esc Back",
            .help => return " Press any key to return to conversation history",
            .browse => {},
        }
        if (s.note_len > 0) {
            const tail = if (narrow)
                " · [m]List [q]Quit"
            else
                "  |  g/G Top/End · [/] Key msg · u/e/w Filter · m Picker · ? Help · q Quit";
            return std.mem.concat(a, u8, &.{ " ", s.note(), tail }) catch tail;
        }
        if (narrow) return " g/G Top/End · n/p Msg · m List · ? Help · q Quit";
        if (s.width < 88) return " j/k Scroll · g/G Top/End · [/] Key · u/e/w Type · m Picker · ? Help · q Quit";
        return " j/k Scroll · PgUp/Dn Page · g/G Top/End · [/] Key msg · u/e/w User/Err/Wait · m Picker · ? Help · q Quit";
    }

    fn renderBrowseBody(s: *const State, w: *std.Io.Writer, a: Allocator, body_h: usize) !void {
        const rail = s.showRail();
        const cw: usize = contentWidth(@intCast(s.width));
        const rail_cells: []const []const u8 = if (rail) try s.buildScrollbarRail(a, body_h) else &.{};
        for (0..body_h) |r| {
            const idx = s.top + @as(isize, @intCast(r));
            if (idx >= 0 and idx < s.lineCount()) {
                const i: usize = @intCast(idx);
                const plain = s.v.lines.items[i];
                if (idx == s.highlight_line) {
                    // The jump target header shows in bold reverse video.
                    try w.writeAll("\x1b[1;7m");
                    try writePadded(w, a, try std.mem.concat(a, u8, &.{ "▸ ", plain }), cw);
                    try w.writeAll("\x1b[0m");
                } else {
                    const line_w = displayWidth(plain);
                    if (line_w > cw) {
                        try writePadded(w, a, plain, cw);
                    } else {
                        try w.writeAll(s.v.ansi.items[i]);
                        try w.splatByteAll(' ', cw - line_w);
                    }
                }
            } else {
                try w.splatByteAll(' ', cw);
            }
            if (rail) {
                try w.writeByte(' ');
                try w.writeAll(rail_cells[r]);
            }
            try w.writeAll("\x1b[K\r\n");
        }
    }

    /// Go buildScrollbarRail: the viewport thumb and the key markers on a 1-column rail.
    pub fn buildScrollbarRail(s: *const State, a: Allocator, body_h_u: usize) ![]const []const u8 {
        const body_h: isize = @intCast(body_h_u);
        const cells = try a.alloc([]const u8, body_h_u);
        const total: isize = @max(1, s.lineCount());
        var thumb_start: isize = 0;
        var thumb_end: isize = body_h - 1;
        if (total > body_h) {
            const fh: f64 = @floatFromInt(body_h);
            const thumb_len: isize = @max(1, roundI(fh * fh / @as(f64, @floatFromInt(total))));
            thumb_start = roundI(@as(f64, @floatFromInt(s.top)) * @as(f64, @floatFromInt(body_h - thumb_len)) / @as(f64, @floatFromInt(@max(1, total - body_h))));
            thumb_start = clampInt(thumb_start, 0, @max(0, body_h - thumb_len));
            thumb_end = @min(body_h - 1, thumb_start + thumb_len - 1);
        }
        // Each row keeps the marker with the highest priority.
        const at_row = try a.alloc(?MarkerKind, body_h_u);
        @memset(at_row, null);
        for (s.markers()) |m| {
            var row: isize = 0;
            if (total > 1 and body_h > 1) {
                row = roundI(@as(f64, @floatFromInt(m.line)) * @as(f64, @floatFromInt(body_h - 1)) / @as(f64, @floatFromInt(total - 1)));
                row = clampInt(row, 0, body_h - 1);
            }
            const slot = &at_row[@intCast(row)];
            if (slot.* == null or priority(m.kind) > priority(slot.*.?)) slot.* = m.kind;
        }
        for (cells, 0..) |*cell, ru| {
            const r: isize = @intCast(ru);
            const in_thumb = r >= thumb_start and r <= thumb_end;
            if (at_row[ru]) |k| {
                const pre = if (in_thumb) "\x1b[1;7;" else "\x1b[1;";
                cell.* = try std.mem.concat(a, u8, &.{ pre, ansiColor(k), "m", railSymbol(k), "\x1b[0m" });
            } else {
                cell.* = if (in_thumb) "\x1b[1m█\x1b[0m" else "\x1b[2m│\x1b[0m";
            }
        }
        return cells;
    }

    fn renderPickerBody(s: *State, w: *std.Io.Writer, a: Allocator, body_h: usize) !void {
        const total = s.filteredCount(s.picker_filter);
        s.ensurePickerCursorVisible(total);
        const width: usize = @intCast(s.width);
        var n_user: usize = 0;
        var n_err: usize = 0;
        var n_wait: usize = 0;
        for (s.markers()) |m| switch (m.kind) {
            .user => n_user += 1,
            .@"error", .interrupted => n_err += 1,
            .waiting => n_wait += 1,
        };
        const n_all = s.markers().len;
        const tab = if (width < 60)
            try std.fmt.allocPrint(a, " [{s}] 1:{d} 2:{d} 3:{d} 4:{d}", .{ s.picker_filter.label(), n_all, n_user, n_err, n_wait })
        else
            try std.fmt.allocPrint(a, " Key Messages: [1]All({d}) [2]User({d}) [3]Err/Int({d}) [4]Wait({d}) · Filter: {s}", .{ n_all, n_user, n_err, n_wait, s.picker_filter.label() });
        try w.writeAll("\x1b[1m");
        try writePadded(w, a, tab, width);
        try w.writeAll("\x1b[0m\x1b[K\r\n");
        if (body_h <= 1) return;
        try w.writeAll("\x1b[2m");
        for (0..@max(1, width)) |_| try w.writeAll("─");
        try w.writeAll("\x1b[0m\x1b[K\r\n");

        const list_rows = body_h -| 2;
        const total_lines: f64 = @floatFromInt(@max(1, s.lineCount() - 1));
        for (0..list_rows) |r| {
            const fi = s.picker_scroll + @as(isize, @intCast(r));
            if (fi >= total) {
                if (r == 0 and total == 0) {
                    try w.writeAll("\x1b[2m");
                    try writePadded(w, a, "  (no matching key messages)", width);
                    try w.writeAll("\x1b[0m\x1b[K\r\n");
                } else {
                    try w.splatByteAll(' ', width);
                    try w.writeAll("\x1b[K\r\n");
                }
                continue;
            }
            const m = s.markers()[@intCast(s.filteredAt(s.picker_filter, fi))];
            const pct = clampInt(roundI(@as(f64, @floatFromInt(m.line)) * 100.0 / total_lines), 0, 100);
            const selected = fi == s.picker_cursor;
            const tag = m.kind.tag();
            const row = try std.fmt.allocPrint(a, "{s}#{d} [{s}{s}{s}] {d:>3}% {s}", .{
                if (selected) "▸ " else "  ",
                m.index,
                tag,
                "     "[@min(5, tag.len)..],
                if (m.pending) "*" else "",
                pct,
                m.title,
            });
            if (selected) {
                try w.writeAll("\x1b[1;7m");
            } else {
                try w.print("\x1b[{s}m", .{ansiColor(m.kind)});
            }
            try writePadded(w, a, row, width);
            try w.writeAll("\x1b[0m\x1b[K\r\n");
        }
    }

    fn renderHelpBody(s: *const State, w: *std.Io.Writer, a: Allocator, body_h: usize) !void {
        const width: usize = @intCast(s.width);
        for (0..body_h) |r| {
            try writePadded(w, a, if (r < help_lines.len) help_lines[r] else "", width);
            try w.writeAll("\x1b[K\r\n");
        }
    }
};

const help_lines = [_][]const u8{
    " Kephal CLI Conversation History — Keyboard Navigation",
    " ─────────────────────────────────────────────────────",
    "  j / ↓, k / ↑        Scroll down / up one line",
    "  Space / PgDn, b/PgUp Page down / up",
    "  Ctrl+D / Ctrl+U      Half-page down / up",
    "  g / Home, G / End    Jump to beginning / latest message",
    "  ] / n, [ / p         Jump to next / previous key message",
    "  u / U                Jump to next / previous User message",
    "  e / E                Jump to next / previous Error / Interrupted",
    "  w / W                Jump to next / previous Waiting-for-input",
    "  m / Tab / /          Open Key Message Picker (1-4 filter, Enter jump)",
    "  q / Ctrl+C           Quit history viewer",
};

fn join3(a: Allocator, left: []const u8, gap: usize, right: []const u8) ![]const u8 {
    const out = try a.alloc(u8, left.len + gap + right.len);
    @memcpy(out[0..left.len], left);
    @memset(out[left.len..][0..gap], ' ');
    @memcpy(out[left.len + gap ..], right);
    return out;
}

/// Go truncateDisplay: cut s to max_cols display columns and end it with "…".
pub fn truncateDisplay(a: Allocator, s: []const u8, max_cols: usize) ![]const u8 {
    if (max_cols == 0) return "";
    if (displayWidth(s) <= max_cols) return s;
    if (max_cols == 1) return "…";
    var out: std.ArrayList(u8) = .empty;
    var w: usize = 0;
    const view = std.unicode.Utf8View.init(s) catch return s[0..@min(s.len, max_cols)];
    var it = view.iterator();
    while (it.nextCodepointSlice()) |cp| {
        const rw = runeWidth(std.unicode.utf8Decode(cp) catch 0);
        if (w + rw > max_cols - 1) break;
        try out.appendSlice(a, cp);
        w += rw;
    }
    try out.appendSlice(a, "…");
    return out.items;
}

/// Go padOrTruncateDisplay: exactly cols display columns.
fn writePadded(w: *std.Io.Writer, a: Allocator, s: []const u8, cols: usize) !void {
    if (cols == 0) return;
    const t = try truncateDisplay(a, s, cols);
    try w.writeAll(t);
    try w.splatByteAll(' ', cols -| displayWidth(t));
}

// ── input loop ────────────────────────────────────────────────────────

/// The terminal as the loop sees it. Tests pass scripted input and capture the frames.
pub const Term = struct {
    ctx: *anyopaque,
    /// Reads input bytes. Returns 0 when no input arrived within timeout_ms.
    /// error.EndOfStream ends the viewer.
    readFn: *const fn (ctx: *anyopaque, buf: []u8, timeout_ms: i32) anyerror!usize,
    sizeFn: *const fn (ctx: *anyopaque) Size,
    out: *std.Io.Writer,
    /// The loop ends when this flag is set (SIGINT, SIGTERM or SIGHUP; see args.catchSignals).
    stop: ?*const std.atomic.Value(bool) = null,
};

/// Go runHistoryTUI after raw mode: alternate screen, redraw on keys and size changes,
/// and restore the screen on every exit path.
pub fn loop(s: *State, term: Term) !void {
    try term.out.writeAll(enter_screen);
    defer {
        term.out.writeAll(leave_screen) catch {};
        term.out.flush() catch {};
    }
    var size = term.sizeFn(term.ctx);
    if (size.width != @as(usize, @intCast(s.width)) or size.height != @as(usize, @intCast(s.height))) try s.resize(size.width, size.height);
    try draw(s, term.out);
    var buf: [64]u8 = undefined;
    while (true) {
        if (term.stop) |f| if (f.load(.acquire)) return;
        const n = term.readFn(term.ctx, &buf, tick_ms) catch |err| switch (err) {
            error.EndOfStream => return,
            else => return err,
        };
        const now = term.sizeFn(term.ctx);
        if (now.width != size.width or now.height != size.height) {
            size = now;
            try s.resize(size.width, size.height);
            try draw(s, term.out);
        }
        var data: []const u8 = buf[0..n];
        while (data.len > 0) {
            const d = decodeKey(data);
            if (d.len == 0) break;
            data = data[d.len..];
            if (d.key.kind == .none) continue;
            if (s.handleKey(d.key)) return;
            try draw(s, term.out);
        }
    }
}

fn draw(s: *State, out: *std.Io.Writer) !void {
    try s.render(out);
    try out.flush();
}

// ── process entry ─────────────────────────────────────────────────────

/// Go isInteractiveTTY: stdin and stdout are both terminals.
pub fn interactive() bool {
    return args.isTty(std.Io.File.stdin()) and args.isTty(std.Io.File.stdout());
}

/// Go historyTermSize(stdout): the window size, or 80x24 when stdout is not a terminal.
pub fn outputSize() Size {
    const fallback: Size = .{ .width = 80, .height = 24 };
    if (!supported or !args.isTty(std.Io.File.stdout())) return fallback;
    return platform.termSize() orelse fallback;
}

/// Runs the viewer on the process terminal. v is built; out is the buffered stdout.
/// Without raw mode (other platforms or an error), it prints the plain transcript like Go.
pub fn run(out: *std.Io.Writer, v: *history.Viewer, start_top: bool) !void {
    const size = outputSize();
    var st: State = .{ .v = v, .gpa = std.heap.page_allocator };
    try st.init(size.width, size.height);
    if (start_top) st.jumpToTop();

    if (!supported) return v.renderPlain(out);
    var raw = platform.Raw.enter() catch return v.renderPlain(out);
    defer raw.restore();
    args.catchSignals();
    var ctx: u8 = 0;
    try loop(&st, .{
        .ctx = &ctx,
        .readFn = platform.read,
        .sizeFn = platform.size,
        .out = out,
        .stop = &args.interrupted,
    });
}

const platform = if (is_windows) windows_tty else if (supported) posix_tty else struct {};

const posix_tty = struct {
    const stdin_fd: std.posix.fd_t = 0;
    const stdout_fd: std.posix.fd_t = 1;

    fn termSize() ?Size {
        var ws: std.posix.winsize = undefined;
        if (std.c.ioctl(stdout_fd, @bitCast(@as(u32, @intCast(std.posix.T.IOCGWINSZ))), &ws) != 0) return null;
        if (ws.col == 0 or ws.row == 0) return null;
        return .{ .width = ws.col, .height = ws.row };
    }

    fn size(_: *anyopaque) Size {
        return termSize() orelse .{ .width = 80, .height = 24 };
    }

    /// Go makeHistoryRawTTY (cfmakeraw flags, VMIN 1, VTIME 0) on stdin.
    const Raw = struct {
        orig: std.posix.termios,

        fn enter() !Raw {
            const orig = try std.posix.tcgetattr(stdin_fd);
            var raw = orig;
            raw.iflag.IGNBRK = false;
            raw.iflag.BRKINT = false;
            raw.iflag.PARMRK = false;
            raw.iflag.ISTRIP = false;
            raw.iflag.INLCR = false;
            raw.iflag.IGNCR = false;
            raw.iflag.ICRNL = false;
            raw.iflag.IXON = false;
            raw.oflag.OPOST = false;
            raw.lflag.ECHO = false;
            raw.lflag.ECHONL = false;
            raw.lflag.ICANON = false;
            raw.lflag.ISIG = false;
            raw.lflag.IEXTEN = false;
            raw.cflag.CSIZE = .CS8;
            raw.cflag.PARENB = false;
            raw.cc[@intFromEnum(std.posix.V.MIN)] = 1;
            raw.cc[@intFromEnum(std.posix.V.TIME)] = 0;
            try std.posix.tcsetattr(stdin_fd, .NOW, raw);
            return .{ .orig = orig };
        }

        fn restore(r: *Raw) void {
            std.posix.tcsetattr(stdin_fd, .NOW, r.orig) catch {};
        }
    };

    fn read(_: *anyopaque, buf: []u8, timeout_ms: i32) anyerror!usize {
        var fds = [_]std.posix.pollfd{.{ .fd = stdin_fd, .events = std.posix.POLL.IN, .revents = 0 }};
        if (try std.posix.poll(&fds, timeout_ms) == 0) return 0;
        const n = try std.posix.read(stdin_fd, buf);
        if (n == 0) return error.EndOfStream;
        return n;
    }
};

/// Go history_tty_windows.go: console modes and the screen buffer window size.
const windows_tty = struct {
    const HANDLE = *anyopaque;
    const BOOL = i32;
    const DWORD = u32;
    const COORD = extern struct { X: i16, Y: i16 };
    const SMALL_RECT = extern struct { Left: i16, Top: i16, Right: i16, Bottom: i16 };
    const CONSOLE_SCREEN_BUFFER_INFO = extern struct {
        dwSize: COORD,
        dwCursorPosition: COORD,
        wAttributes: u16,
        srWindow: SMALL_RECT,
        dwMaximumWindowSize: COORD,
    };
    const KEY_EVENT: u16 = 0x0001;
    /// INPUT_RECORD with the KEY_EVENT_RECORD layout of its union.
    const INPUT_RECORD = extern struct {
        EventType: u16,
        _pad: u16,
        bKeyDown: BOOL,
        wRepeatCount: u16,
        wVirtualKeyCode: u16,
        wVirtualScanCode: u16,
        uChar: u16,
        dwControlKeyState: DWORD,
    };
    const ENABLE_PROCESSED_INPUT: DWORD = 0x0001;
    const ENABLE_LINE_INPUT: DWORD = 0x0002;
    const ENABLE_ECHO_INPUT: DWORD = 0x0004;
    const ENABLE_VIRTUAL_TERMINAL_INPUT: DWORD = 0x0200;
    const ENABLE_VIRTUAL_TERMINAL_PROCESSING: DWORD = 0x0004;
    const WAIT_OBJECT_0: DWORD = 0;

    extern "kernel32" fn GetConsoleMode(h: HANDLE, mode: *DWORD) callconv(.winapi) BOOL;
    extern "kernel32" fn SetConsoleMode(h: HANDLE, mode: DWORD) callconv(.winapi) BOOL;
    extern "kernel32" fn GetConsoleScreenBufferInfo(h: HANDLE, info: *CONSOLE_SCREEN_BUFFER_INFO) callconv(.winapi) BOOL;
    extern "kernel32" fn WaitForSingleObject(h: HANDLE, ms: DWORD) callconv(.winapi) DWORD;
    extern "kernel32" fn PeekConsoleInputW(h: HANDLE, buf: [*]INPUT_RECORD, len: DWORD, read: *DWORD) callconv(.winapi) BOOL;
    extern "kernel32" fn ReadConsoleInputW(h: HANDLE, buf: [*]INPUT_RECORD, len: DWORD, read: *DWORD) callconv(.winapi) BOOL;
    extern "kernel32" fn ReadFile(h: HANDLE, buf: [*]u8, len: DWORD, read: *DWORD, overlapped: ?*anyopaque) callconv(.winapi) BOOL;

    fn inHandle() HANDLE {
        return @ptrCast(std.Io.File.stdin().handle);
    }

    fn outHandle() HANDLE {
        return @ptrCast(std.Io.File.stdout().handle);
    }

    fn termSize() ?Size {
        var info: CONSOLE_SCREEN_BUFFER_INFO = undefined;
        if (GetConsoleScreenBufferInfo(outHandle(), &info) == 0) return null;
        const w = @as(i32, info.srWindow.Right) - info.srWindow.Left + 1;
        const h = @as(i32, info.srWindow.Bottom) - info.srWindow.Top + 1;
        if (w <= 0 or h <= 0) return null;
        return .{ .width = @intCast(w), .height = @intCast(h) };
    }

    fn size(_: *anyopaque) Size {
        return termSize() orelse .{ .width = 80, .height = 24 };
    }

    const Raw = struct {
        orig_in: DWORD,
        orig_out: ?DWORD,

        fn enter() !Raw {
            var orig_in: DWORD = 0;
            if (GetConsoleMode(inHandle(), &orig_in) == 0) return error.NotATerminal;
            var raw_in = orig_in & ~(ENABLE_ECHO_INPUT | ENABLE_LINE_INPUT | ENABLE_PROCESSED_INPUT);
            raw_in |= ENABLE_VIRTUAL_TERMINAL_INPUT;
            if (SetConsoleMode(inHandle(), raw_in) == 0) return error.NotATerminal;
            var orig_out: DWORD = 0;
            var has_out = false;
            if (GetConsoleMode(outHandle(), &orig_out) != 0) {
                has_out = true;
                _ = SetConsoleMode(outHandle(), orig_out | ENABLE_VIRTUAL_TERMINAL_PROCESSING);
            }
            return .{ .orig_in = orig_in, .orig_out = if (has_out) orig_out else null };
        }

        fn restore(r: *Raw) void {
            _ = SetConsoleMode(inHandle(), r.orig_in);
            if (r.orig_out) |m| _ = SetConsoleMode(outHandle(), m);
        }
    };

    /// Waits for console input. Focus, mouse, resize and key-up records carry no bytes,
    /// so they are dropped before ReadFile, which would block on them.
    fn read(_: *anyopaque, buf: []u8, timeout_ms: i32) anyerror!usize {
        const h = inHandle();
        if (WaitForSingleObject(h, @intCast(timeout_ms)) != WAIT_OBJECT_0) return 0;
        var recs: [64]INPUT_RECORD = undefined;
        var got: DWORD = 0;
        if (PeekConsoleInputW(h, &recs, recs.len, &got) == 0) return error.EndOfStream;
        var first_char: ?DWORD = null;
        for (recs[0..got], 0..) |rec, i| {
            if (rec.EventType == KEY_EVENT and rec.bKeyDown != 0 and rec.uChar != 0) {
                first_char = @intCast(i);
                break;
            }
        }
        const drop = first_char orelse got;
        if (drop > 0) {
            var dropped: DWORD = 0;
            _ = ReadConsoleInputW(h, &recs, drop, &dropped);
        }
        if (first_char == null) return 0;
        var n: DWORD = 0;
        if (ReadFile(h, buf.ptr, @intCast(buf.len), &n, null) == 0) return error.EndOfStream;
        if (n == 0) return error.EndOfStream;
        return n;
    }
};

// ── tests (Go history_test.go viewer cases) ───────────────────────────

const testing = std.testing;

const SampleEntry = struct {
    Seq: i64,
    ID: []const u8,
    RunID: []const u8,
    Kind: []const u8,
    Title: []const u8 = "",
    Status: []const u8 = "",
    Text: []const u8 = "",
};

/// Go makeSampleCLIConversation as daemon JSON: user turns, a failed result (turn 3),
/// an interrupted result (turn 6), an async question (turn 7) and one pending approval.
fn sampleViewer(a: Allocator, turns: usize, title: []const u8, extra: []const SampleEntry) !*history.Viewer {
    const Run = struct { ID: []const u8, ThreadID: []const u8, Kind: []const u8 = "agent", State: []const u8 };
    var entries: std.ArrayList(SampleEntry) = .empty;
    var runs: std.ArrayList(Run) = .empty;
    var seq: i64 = 1;
    for (1..turns + 1) |i| {
        const run_id = try std.fmt.allocPrint(a, "run-{d:0>2}", .{i});
        const st = if (i == 3) "failed" else if (i == 6) "interrupted" else "completed";
        try runs.append(a, .{ .ID = run_id, .ThreadID = "th-cli-nav-01", .State = st });
        try entries.append(a, .{ .Seq = seq, .ID = try std.fmt.allocPrint(a, "in-{d:0>2}", .{i}), .RunID = run_id, .Kind = "input", .Title = "User", .Text = try std.fmt.allocPrint(a, "用户需求第 {d:0>2} 轮：请检查模块 {d:0>2} 的长对话滚动定位。", .{ i, i }) });
        try entries.append(a, .{ .Seq = seq + 1, .ID = try std.fmt.allocPrint(a, "asst-{d:0>2}", .{i}), .RunID = run_id, .Kind = "assistant", .Title = "Codex", .Status = "completed", .Text = try std.fmt.allocPrint(a, "第 {d:0>2} 轮详细分析：\n1. 核查布局宽度与行号映射\n2. 核查跳转定位后首行可见性\n3. 校验小终端降级行为\n", .{i}) });
        seq += 2;
        if (i == 3) {
            try entries.append(a, .{ .Seq = seq, .ID = "err-03", .RunID = run_id, .Kind = "result", .Status = "failed", .Text = "compile error: undefined symbol in worker.go" });
            seq += 1;
        }
        if (i == 6) {
            try entries.append(a, .{ .Seq = seq, .ID = "int-06", .RunID = run_id, .Kind = "result", .Status = "interrupted", .Text = "interrupted by user before deployment" });
            seq += 1;
        }
        if (i == 7) {
            try entries.append(a, .{ .Seq = seq, .ID = "ask-07", .RunID = run_id, .Kind = "event", .Title = "async_user_input", .Text = "{\"questions\":[{\"id\":\"q1\",\"question\":\"确认继续执行数据库迁移吗？\",\"options\":[{\"label\":\"继续\"},{\"label\":\"取消\"}]}]}" });
            seq += 1;
        }
    }
    try entries.appendSlice(a, extra);
    const Approval = struct { ID: []const u8, ThreadID: []const u8, Method: []const u8, Summary: []const u8, State: []const u8 };
    const approvals: []const Approval = if (turns > 0) &.{
        .{ .ID = "ap-live-1", .ThreadID = "th-cli-nav-01", .Method = "exec", .Summary = "Approve git push to release branch", .State = "pending" },
    } else &.{};
    const json = try std.json.Stringify.valueAlloc(a, .{
        .thread = .{ .ID = @as([]const u8, if (turns > 0) "th-cli-nav-01" else "empty"), .Title = title, .Runtime = "codex" },
        .entries = entries.items,
        .runs = runs.items,
        .approvals = approvals,
    }, .{});
    const root = try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{});
    const v = try a.create(history.Viewer);
    v.* = .{
        .a = a,
        .thread = root.object.get("thread").?,
        .entries = root.object.get("entries").?.array.items,
        .runs = root.object.get("runs").?.array.items,
        .approvals = root.object.get("approvals").?.array.items,
        .has_older = false,
    };
    try v.build();
    return v;
}

fn newState(a: Allocator, turns: usize, width: usize, height: usize) !State {
    var s: State = .{ .v = try sampleViewer(a, turns, "Long CLI Debugging Session", &.{}), .gpa = testing.allocator };
    try s.init(width, height);
    return s;
}

fn stripAnsi(a: Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == 0x1b and i + 1 < s.len and s[i + 1] == '[') {
            var j = i + 2;
            while (j < s.len and (std.ascii.isDigit(s[j]) or s[j] == ';' or s[j] == '?')) j += 1;
            if (j < s.len and std.ascii.isAlphabetic(s[j])) {
                i = j + 1;
                continue;
            }
        }
        try out.append(a, s[i]);
        i += 1;
    }
    return out.items;
}

fn frameOf(a: Allocator, s: *State) ![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(a);
    try s.render(&aw.writer);
    return aw.written();
}

fn plainFrame(a: Allocator, s: *State) ![]const u8 {
    return stripAnsi(a, try frameOf(a, s));
}

fn rune(r: u21) Key {
    return .{ .kind = .rune, .rune = r };
}

fn activeKind(s: *const State) ?MarkerKind {
    const i = s.activeMarkerIndex();
    if (i < 0) return null;
    return s.markers()[@intCast(i)].kind;
}

fn contains(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

test "history viewer: keyboard navigation and key markers" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s = try newState(a, 8, 96, 18);
    // The viewer opens at the end (100%) with the rail at width 96.
    try testing.expectEqual(s.maxTop(), s.top);
    try testing.expectEqual(@as(isize, 100), s.positionPercent());
    try testing.expect(s.showRail());
    // 8 user, 1 error, 1 interrupted and 2 waiting (async question and pending approval).
    var counts: [4]usize = @splat(0);
    for (s.markers()) |m| counts[@intFromEnum(m.kind)] += 1;
    try testing.expectEqual([_]usize{ 8, 1, 1, 2 }, counts);

    _ = s.handleKey(rune('g'));
    try testing.expectEqual(@as(isize, 0), s.top);
    try testing.expectEqual(@as(isize, 0), s.positionPercent());

    _ = s.handleKey(rune('e'));
    try testing.expectEqual(MarkerKind.@"error", activeKind(&s).?);
    const err_line = s.markerLine(s.activeMarkerIndex());
    try testing.expect(err_line >= s.top and err_line < s.top + s.bodyRows());
    try testing.expect(contains(try plainFrame(a, &s), "compile error: undefined symbol"));

    _ = s.handleKey(rune('e'));
    try testing.expectEqual(MarkerKind.interrupted, activeKind(&s).?);

    _ = s.handleKey(rune('w'));
    try testing.expectEqual(MarkerKind.waiting, activeKind(&s).?);
    try testing.expect(contains(try plainFrame(a, &s), "确认继续执行数据库迁移吗"));

    _ = s.handleKey(rune('w'));
    try testing.expectEqual(MarkerKind.waiting, activeKind(&s).?);
    try testing.expect(s.markers()[@intCast(s.activeMarkerIndex())].pending);
    try testing.expect(contains(try plainFrame(a, &s), "Approve git push"));

    _ = s.handleKey(rune('U'));
    try testing.expectEqual(MarkerKind.user, activeKind(&s).?);

    _ = s.handleKey(rune('G'));
    try testing.expectEqual(s.maxTop(), s.top);
    try testing.expectEqual(@as(isize, 100), s.positionPercent());
}

test "history viewer: scroll keys, pages and status line" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s = try newState(a, 8, 96, 18);
    try testing.expectEqualStrings("Latest", s.note());
    _ = s.handleKey(.{ .kind = .home });
    try testing.expectEqualStrings("Top", s.note());
    _ = s.handleKey(rune('j'));
    try testing.expectEqual(@as(isize, 1), s.top);
    try testing.expectEqualStrings("", s.note());
    _ = s.handleKey(.{ .kind = .down });
    _ = s.handleKey(rune('k'));
    try testing.expectEqual(@as(isize, 1), s.top);
    _ = s.handleKey(rune(' '));
    try testing.expectEqual(@as(isize, 1 + 15), s.top);
    _ = s.handleKey(rune('b'));
    try testing.expectEqual(@as(isize, 1), s.top);
    _ = s.handleKey(.{ .kind = .ctrl_d });
    try testing.expectEqual(@as(isize, 1 + 8), s.top);
    _ = s.handleKey(.{ .kind = .ctrl_u });
    _ = s.handleKey(.{ .kind = .page_down });
    try testing.expectEqual(@as(isize, 1 + 15), s.top);
    _ = s.handleKey(.{ .kind = .end });
    try testing.expectEqual(s.maxTop(), s.top);
    // n from the end: the last marker is the pending approval; p steps back.
    _ = s.handleKey(rune('p'));
    try testing.expect(contains(s.note(), "Jumped to #"));
    const frame = try frameOf(a, &s);
    // The jump target header is drawn in bold reverse video with a "▸ " prefix.
    try testing.expect(contains(frame, "\x1b[1;7m▸ ["));
    // The footer shows the status note and the key hints at width 96.
    // Go pads or cuts the footer to the width: here the hints end with "…".
    try testing.expect(contains(frame, "\x1b[7m Jumped to #"));
    try testing.expect(contains(frame, "  |  g/G Top/End · [/] Key msg"));
    try testing.expect(contains(frame, "…\x1b[0m\x1b[K"));
    try testing.expect(std.mem.startsWith(u8, frame, "\x1b[H\x1b[7m Kephal · Long CLI Debugging Session"));
    try testing.expect(std.mem.endsWith(u8, frame, "\x1b[0m\x1b[K"));
    // User headers keep their Go color; the rail draws the thumb and the marker symbols.
    try testing.expect(contains(frame, "\x1b[1;36m[USER #"));
    try testing.expect(contains(frame, "\x1b[1m█\x1b[0m") or contains(frame, "\x1b[1;7;"));
}

test "history viewer: message picker filter and jump" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s = try newState(a, 8, 88, 16);
    _ = s.handleKey(rune('m'));
    try testing.expectEqual(Mode.picker, s.mode);
    _ = s.handleKey(rune('3'));
    const picker = try plainFrame(a, &s);
    try testing.expect(contains(picker, "ERROR") and contains(picker, "INT"));
    try testing.expect(contains(picker, " Key Messages: [1]All(12) [2]User(8) [3]Err/Int(2) [4]Wait(2) · Filter: Err/Int"));
    try testing.expect(contains(picker, "▸ #"));
    _ = s.handleKey(.{ .kind = .down });
    _ = s.handleKey(.{ .kind = .enter });
    try testing.expectEqual(Mode.browse, s.mode);
    try testing.expectEqual(MarkerKind.interrupted, activeKind(&s).?);
    try testing.expect(contains(try plainFrame(a, &s), "interrupted by user"));

    // Tab opens the picker, Escape closes it; 4 filters waiting markers and shows the pending mark.
    _ = s.handleKey(.{ .kind = .tab });
    _ = s.handleKey(rune('4'));
    try testing.expect(contains(try plainFrame(a, &s), "[WAIT *]"));
    _ = s.handleKey(.{ .kind = .escape });
    try testing.expectEqual(Mode.browse, s.mode);
}

test "history viewer: help overlay and quit" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s = try newState(a, 3, 80, 24);
    _ = s.handleKey(rune('?'));
    try testing.expectEqual(Mode.help, s.mode);
    const help = try plainFrame(a, &s);
    try testing.expect(contains(help, " Kephal CLI Conversation History — Keyboard Navigation"));
    try testing.expect(contains(help, " Press any key to return to conversation history"));
    // In help mode q only closes the overlay.
    try testing.expect(!s.handleKey(rune('q')));
    try testing.expectEqual(Mode.browse, s.mode);
    _ = s.handleKey(rune('h'));
    try testing.expectEqual(Mode.help, s.mode);
    // Ctrl+C quits from every mode.
    try testing.expect(s.handleKey(.{ .kind = .ctrl_c }));
    try testing.expect(s.quit);
}

test "history viewer: small terminal and short conversation" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // 40x10: the rail hides and every row stays within 40 columns.
    var s = try newState(a, 5, 40, 10);
    try testing.expect(!s.showRail());
    _ = s.handleKey(rune('g'));
    _ = s.handleKey(rune('e'));
    const frame = try plainFrame(a, &s);
    var rows = std.mem.splitSequence(u8, frame, "\r\n");
    var n: usize = 0;
    while (rows.next()) |row| : (n += 1) try testing.expect(displayWidth(row) <= 40);
    try testing.expectEqual(@as(usize, 10), n);

    // One turn fits without scrolling.
    var short = try newState(a, 1, 80, 24);
    try testing.expectEqual(@as(isize, 100), short.positionPercent());
    try testing.expectEqual(@as(isize, 0), short.maxTop());
    _ = short.handleKey(rune('n'));
    _ = short.handleKey(rune('p'));
    try testing.expect(contains(try plainFrame(a, &short), "用户需求第 01 轮"));

    // An empty conversation does not crash and q quits.
    var empty: State = .{ .v = try sampleViewer(a, 0, "", &.{}), .gpa = testing.allocator };
    try empty.init(32, 8);
    _ = empty.handleKey(rune('n'));
    try testing.expectEqualStrings("No key messages", empty.note());
    _ = empty.handleKey(rune('m'));
    try testing.expect(contains(try plainFrame(a, &empty), "(no matching key messages)"));
    _ = empty.handleKey(.{ .kind = .escape });
    try testing.expect(empty.handleKey(rune('q')));
}

test "history viewer: key decoder" {
    const cases = [_]struct { in: []const u8, want: Key, len: usize }{
        .{ .in = "\x1b[A", .want = .{ .kind = .up }, .len = 3 },
        .{ .in = "\x1b[B", .want = .{ .kind = .down }, .len = 3 },
        .{ .in = "\x1b[5~", .want = .{ .kind = .page_up }, .len = 4 },
        .{ .in = "\x1b[6~", .want = .{ .kind = .page_down }, .len = 4 },
        .{ .in = "\x1b[H", .want = .{ .kind = .home }, .len = 3 },
        .{ .in = "\x1b[F", .want = .{ .kind = .end }, .len = 3 },
        .{ .in = "\x1b[1~", .want = .{ .kind = .home }, .len = 4 },
        .{ .in = "\x1b[4~", .want = .{ .kind = .end }, .len = 4 },
        .{ .in = "\x1bOA", .want = .{ .kind = .up }, .len = 3 },
        .{ .in = "\x1b[1;5C", .want = .{}, .len = 6 },
        .{ .in = "\x1b", .want = .{ .kind = .escape }, .len = 1 },
        .{ .in = "\r", .want = .{ .kind = .enter }, .len = 1 },
        .{ .in = "\t", .want = .{ .kind = .tab }, .len = 1 },
        .{ .in = "\x03", .want = .{ .kind = .ctrl_c }, .len = 1 },
        .{ .in = "\x04", .want = .{ .kind = .ctrl_d }, .len = 1 },
        .{ .in = "\x15", .want = .{ .kind = .ctrl_u }, .len = 1 },
        .{ .in = "g", .want = rune('g'), .len = 1 },
        .{ .in = "G", .want = rune('G'), .len = 1 },
        .{ .in = "é", .want = rune('é'), .len = 2 },
        .{ .in = "\xff", .want = .{}, .len = 1 },
    };
    for (cases) |c| {
        const d = decodeKey(c.in);
        try testing.expectEqual(c.want, d.key);
        try testing.expectEqual(c.len, d.len);
    }
}

test "history viewer: initial render width and long title header" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const long_text = try a.alloc(u8, 180);
    for (long_text, 0..) |*c, i| c.* = "abcdefghij"[i % 10];
    const long_line = [_]SampleEntry{.{ .Seq = 999, .ID = "long-wrap-line", .RunID = "run-10", .Kind = "assistant", .Title = "Codex", .Text = long_text }};
    const title = "超长会话标题测试：这是一个用来验证终端顶栏不会截断进度百分比和关键消息计数的极长标题-extra-long-conversation-title";
    const v = try sampleViewer(a, 10, title, &long_line);
    for ([_]usize{ 28, 48, 54, 64, 80, 120 }) |width| {
        var s: State = .{ .v = v, .gpa = testing.allocator };
        try s.init(width, 18);
        const frame = try plainFrame(a, &s);
        var rows = std.mem.splitSequence(u8, frame, "\r\n");
        var n: usize = 0;
        while (rows.next()) |row| : (n += 1) try testing.expect(displayWidth(row) <= width);
        try testing.expectEqual(@as(usize, 18), n);
        const hdr = try s.headerText(a);
        try testing.expect(displayWidth(hdr) <= width);
        try testing.expect(contains(hdr, "%"));
        if (width >= 54) {
            try testing.expect(contains(hdr, "L ") and contains(hdr, "/"));
            try testing.expectEqual(width - 3, v.cw);
            for (v.lines.items) |l| try testing.expect(displayWidth(l) <= width - 3);
        }
    }
}

test "history viewer: resize keeps the pinned marker" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s = try newState(a, 8, 96, 18);
    _ = s.handleKey(rune('g'));
    _ = s.handleKey(rune('e'));
    const pinned = s.highlight_marker;
    try s.resize(50, 12);
    try testing.expectEqual(@as(isize, 50), s.width);
    try testing.expectEqual(contentWidth(50), s.v.cw);
    try testing.expectEqual(pinned, s.activeMarkerIndex());
    try testing.expectEqual(s.markerLine(pinned), s.highlight_line);
}

/// Scripted terminal: each read returns the next chunk; size i applies after read i.
const Script = struct {
    chunks: []const []const u8,
    sizes: []const Size,
    i: usize = 0,

    fn read(ctx: *anyopaque, buf: []u8, _: i32) anyerror!usize {
        const s: *Script = @ptrCast(@alignCast(ctx));
        if (s.i >= s.chunks.len) return error.EndOfStream;
        const c = s.chunks[s.i];
        s.i += 1;
        @memcpy(buf[0..c.len], c);
        return c.len;
    }

    fn size(ctx: *anyopaque) Size {
        const s: *Script = @ptrCast(@alignCast(ctx));
        return s.sizes[@min(s.i, s.sizes.len - 1)];
    }
};

fn runScript(a: Allocator, s: *State, script: *Script, stop: ?*const std.atomic.Value(bool)) ![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(a);
    try loop(s, .{ .ctx = script, .readFn = Script.read, .sizeFn = Script.size, .out = &aw.writer, .stop = stop });
    return aw.written();
}

test "history viewer loop: scripted keys draw frames and quit restores the screen" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s = try newState(a, 8, 80, 24);
    // "?" opens help, "x" closes it, an empty read is a timeout, "gq" jumps to the top and quits.
    var script: Script = .{ .chunks = &.{ "?", "x", "", "gq", "j" }, .sizes = &.{.{ .width = 80, .height = 24 }} };
    const out = try runScript(a, &s, &script, null);
    try testing.expect(std.mem.startsWith(u8, out, enter_screen ++ "\x1b[H"));
    try testing.expect(std.mem.endsWith(u8, out, leave_screen));
    try testing.expect(contains(out, "Keyboard Navigation"));
    try testing.expect(s.quit);
    try testing.expectEqual(@as(isize, 0), s.top);
    // The loop stops at q: the last chunk stays unread.
    try testing.expectEqual(@as(usize, 4), script.i);
    // 1 initial frame + "?" + "x" + "g" = 4 frames.
    try testing.expectEqual(@as(usize, 4), std.mem.count(u8, out, "\x1b[H"));
}

test "history viewer loop: end of input, stop flag and resize restore the screen" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s = try newState(a, 4, 80, 24);
    var eof: Script = .{ .chunks = &.{"\x1b[A"}, .sizes = &.{ .{ .width = 80, .height = 24 }, .{ .width = 60, .height = 20 } } };
    const out = try runScript(a, &s, &eof, null);
    try testing.expect(std.mem.endsWith(u8, out, leave_screen));
    try testing.expectEqual(@as(isize, 60), s.width);
    try testing.expectEqual(@as(isize, 20), s.height);
    try testing.expectEqual(contentWidth(60), s.v.cw);

    var stop: std.atomic.Value(bool) = .init(true);
    var never: Script = .{ .chunks = &.{"q"}, .sizes = &.{.{ .width = 60, .height = 20 }} };
    const out2 = try runScript(a, &s, &never, &stop);
    try testing.expectEqual(@as(usize, 0), never.i);
    try testing.expect(std.mem.endsWith(u8, out2, leave_screen));
}

fn waitPtyOutput(sess: anytype, a: Allocator, needle: []const u8) ![]u8 {
    var tries: usize = 0;
    while (tries < 400) : (tries += 1) {
        const out = try sess.replayAlloc(a);
        if (std.mem.indexOf(u8, out, needle) != null) return out;
        if (tries == 399) {
            std.debug.print("pty output without {s} (exited={}, code={d}): {f}\n", .{ needle, sess.exited.load(.acquire), sess.exit_code.load(.acquire), std.zig.fmtString(out) });
        }
        a.free(out);
        args.sleepMs(25);
    }
    return error.PtyOutputTimeout;
}

test "e2e: history opens the keyboard viewer on a pseudo-terminal and restores it on q" {
    if (is_windows) return error.SkipZigTest;
    const e2e = @import("e2e.zig");
    const pty = @import("../pty/pty.zig");
    var env = try e2e.Env.init(testing.allocator);
    defer env.deinit();
    const a = env.a;
    try env.fakeRuntime("codex");
    try env.startDaemon(&.{}, .ignore);
    const tid = try env.newThread("Known");
    defer a.free(tid);
    const rid = try env.startRun(tid, "alpha question");
    defer a.free(rid);
    try env.waitActiveRuns(1);
    const p = try std.json.Stringify.valueAlloc(a, .{ .RunID = rid }, .{});
    defer a.free(p);
    a.free(try env.rpc("run.cancel", p));
    try env.waitActiveRuns(0);

    // stdin and stdout of the child are the PTY slave, so the viewer starts.
    // The child runs in env.root, so the binary path must be absolute.
    const cwd = try std.Io.Dir.cwd().realPathFileAlloc(args.io(), ".", a);
    defer a.free(cwd);
    const exe = try std.fs.path.resolve(a, &.{ cwd, env.exe });
    defer a.free(exe);
    const sess = try pty.PtySession.spawnEx(a, "history-viewer-e2e", .{
        .shell_path = exe,
        .args = &.{ "history", "--data-dir", env.data_dir, tid },
        .cols = 90,
        .rows = 20,
        .login_shell = false,
        .cwd = env.root,
    });
    defer sess.close();

    a.free(try waitPtyOutput(sess, a, " Kephal · Known"));
    const first = try waitPtyOutput(sess, a, "alpha question");
    defer a.free(first);
    try testing.expect(std.mem.indexOf(u8, first, enter_screen) != null);
    try testing.expect(std.mem.indexOf(u8, first, "[INT #2] CANCELLED") != null);

    try sess.write("?");
    a.free(try waitPtyOutput(sess, a, "Keyboard Navigation"));
    try sess.write("x");
    try sess.write("q");
    var tries: usize = 0;
    while (tries < 400 and !sess.exited.load(.acquire)) : (tries += 1) args.sleepMs(25);
    try testing.expect(sess.exited.load(.acquire));
    try testing.expectEqual(@as(i32, 0), sess.exit_code.load(.acquire));
    const last = try sess.replayAlloc(a);
    defer a.free(last);
    try testing.expect(std.mem.endsWith(u8, std.mem.trimEnd(u8, last, "\r\n"), leave_screen));
}
