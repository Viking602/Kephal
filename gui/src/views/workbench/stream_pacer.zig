//! All offsets are UTF-8 byte positions in the Markdown source. Time is in seconds.
const std = @import("std");

const Boundary = struct { end: usize, cost: usize };
const Unit = struct { end: usize, cost: usize, pending: bool = false };

fn run(src: []const u8, i: usize) usize {
    var j = i + 1;
    while (j < src.len and src[j] == src[i]) j += 1;
    return j - i;
}

fn word(ch: u8) bool {
    return ch == '_' or std.ascii.isAlphanumeric(ch);
}

fn balanced(src: []const u8, i: usize, close: u8) ?usize {
    var depth: usize = 1;
    var j = i + 1;
    var quote: u8 = 0;
    while (j < src.len) : (j += 1) {
        const ch = src[j];
        if (ch == '\\') {
            j += 1;
        } else if (quote != 0) {
            if (ch == quote) quote = 0;
        } else if (close == ')' and (ch == '"' or ch == '\'') and std.ascii.isWhitespace(src[j - 1])) {
            quote = ch;
        } else if (ch == src[i]) {
            depth += 1;
        } else if (ch == close) {
            depth -= 1;
            if (depth == 0) return j + 1;
        }
    }
    return null;
}

fn inlineUnit(src: []const u8, i: usize) Unit {
    const ch = src[i];
    const rune_len = std.unicode.utf8ByteSequenceLength(ch) catch 1;
    const end = @min(i + rune_len, src.len);
    const plain = Unit{ .end = end, .cost = end - i, .pending = i + rune_len > src.len };
    const pending = Unit{ .end = end, .cost = plain.cost, .pending = true };
    if (ch == '\\' and i + 1 < src.len and std.ascii.isPunctuation(src[i + 1])) return .{ .end = i + 2, .cost = 1 };
    if (ch == '[' or std.mem.startsWith(u8, src[i..], "![")) {
        const open = if (ch == '!') i + 1 else i;
        const label = balanced(src, open, ']') orelse return pending;
        if (label == src.len) return pending;
        if (src[label] == '(') {
            const stop = balanced(src, label, ')') orelse return pending;
            return .{ .end = stop, .cost = @max(1, label - open - 2) };
        }
    }
    if (ch == '\x60' or ch == '*' or ch == '_' or ch == '~') {
        const n = run(src, i);
        if (ch == '_' and i > 0 and word(src[i - 1])) return plain;
        if (ch == '~' and n == 1 and i + n < src.len) return plain;
        if (ch != '\x60' and i + n < src.len and std.ascii.isWhitespace(src[i + n])) return plain;
        var j = i + n;
        while (std.mem.indexOfScalarPos(u8, src, j, ch)) |k| {
            const count = run(src, k);
            j = k + count;
            if (count == n and (ch == '\x60' or !std.ascii.isWhitespace(src[k - 1])) and (k == 0 or src[k - 1] != '\\'))
                return .{ .end = j, .cost = @max(1, k - i - n) };
        }
        return pending;
    }
    return plain;
}

const Line = struct { bytes: []const u8, end: usize, complete: bool };
fn lineAt(src: []const u8, start: usize) Line {
    const end = std.mem.indexOfScalarPos(u8, src, start, '\n') orelse src.len;
    return .{ .bytes = std.mem.trim(u8, src[start..end], " \t\r"), .end = end + @intFromBool(end < src.len), .complete = end < src.len };
}

fn cells(line: []const u8) usize {
    const body = std.mem.trim(u8, line, "|");
    var n: usize = 1;
    var i: usize = 0;
    while (i < body.len) {
        if (body[i] == '|') n += 1;
        i = inlineUnit(body, i).end;
    }
    return n;
}

fn divider(line: []const u8, cols: usize) bool {
    var it = std.mem.splitScalar(u8, std.mem.trim(u8, line, "|"), '|');
    var n: usize = 0;
    while (it.next()) |part| {
        const rule = std.mem.trim(u8, std.mem.trim(u8, part, " \t"), ":");
        if (rule.len == 0 or !std.mem.allEqual(u8, rule, '-')) return false;
        n += 1;
    }
    return n == cols;
}

fn rowCost(line: []const u8) usize {
    var i: usize = 0;
    var cost: usize = 0;
    while (i < line.len) {
        const u = inlineUnit(line, i);
        if (line[i] != '|') cost += u.cost;
        i = u.end;
    }
    return @max(1, cost);
}

// The scanner advances from a previously committed boundary. Table headers
// and their separator, complete rows, and fences enter the parser atomically.
fn unit(src: []const u8, i: usize, table_columns: *usize) Unit {
    if (i == 0 or src[i - 1] == '\n') {
        const line = lineAt(src, i);
        const t = line.bytes;
        const pending = Unit{ .end = line.end, .cost = line.end - i, .pending = true };
        if (t.len != 0 and (t[0] == '\x60' or t[0] == '~') and run(t, 0) >= 3 and @intFromPtr(t.ptr) - @intFromPtr(src[i..].ptr) <= 3) {
            const n = run(t, 0);
            var j = line.end;
            while (j < src.len) {
                const close = lineAt(src, j);
                if (close.bytes.len >= n and std.mem.allEqual(u8, close.bytes, t[0]))
                    return .{ .end = close.end, .cost = @max(1, j - line.end) };
                j = close.end;
            }
            return pending;
        }
        if (table_columns.* != 0) {
            if (std.mem.indexOfScalar(u8, t, '|') != null) {
                if (!line.complete) {
                    if (t[0] != '|' or t[t.len - 1] != '|' or cells(t) < table_columns.*) return pending;
                    var k: usize = 0;
                    while (k < t.len) {
                        const u = inlineUnit(t, k);
                        if (u.pending or (t[k] == '\\' and u.end == t.len)) return pending;
                        k = u.end;
                    }
                }
                return .{ .end = line.end, .cost = rowCost(t) };
            }
            table_columns.* = 0;
        }
        if (std.mem.indexOfScalar(u8, t, '|') != null) {
            const cols = cells(t);
            if (line.end < src.len) {
                const next = lineAt(src, line.end);
                if (divider(next.bytes, cols)) {
                    if (!next.complete and next.bytes[next.bytes.len - 1] != '|') return pending;
                    table_columns.* = cols;
                    return .{ .end = next.end, .cost = rowCost(t) };
                }
                if (!next.complete and std.mem.findNone(u8, next.bytes, "|-: \t") == null) return pending;
            }
            if (t[0] == '|' and line.end == src.len) return pending;
        }
        if (t.len != 0) {
            var prefix: usize = switch (t[0]) {
                '#' => if (run(t, 0) <= 6) run(t, 0) else 0,
                '>' => run(t, 0),
                '-', '+', '*' => 1,
                '0'...'9' => blk: {
                    var n: usize = 1;
                    while (n < t.len and n < 9 and std.ascii.isDigit(t[n])) n += 1;
                    break :blk if (n < t.len and (t[n] == '.' or t[n] == ')')) n + 1 else 0;
                },
                else => 0,
            };
            if (prefix != 0 and (prefix == t.len or std.ascii.isWhitespace(t[prefix]))) {
                while (prefix < t.len and std.ascii.isWhitespace(t[prefix])) prefix += 1;
                if (prefix == t.len) {
                    if (!line.complete) return pending;
                } else {
                    const begin = @intFromPtr(t.ptr) - @intFromPtr(src.ptr) + prefix;
                    const u = inlineUnit(src[0..line.end], begin);
                    if (u.pending and !line.complete) return pending;
                    var end = u.end;
                    while (end < line.end and word(src[begin]) and word(src[end]) and end - begin < 12) end += 1;
                    return .{ .end = end, .cost = u.cost + end - u.end };
                }
            }
        }
        if (!line.complete and t.len != 0 and std.mem.findNone(u8, t, "#-*>_= \t") == null) return pending;
    }
    if (src[i] == ':' and (i == 0 or (!word(src[i - 1]) and src[i - 1] != ':'))) {
        var j = i + run(src, i);
        const tag = j;
        while (j < src.len and (word(src[j]) or src[j] == '-')) j += 1;
        const name = src[tag..j];
        if (std.ascii.startsWithIgnoreCase(name, "codex-") or std.ascii.eqlIgnoreCase(name, "file-citation")) {
            const pending = Unit{ .end = j, .cost = 1, .pending = true };
            if (j < src.len and src[j] == '[') j = balanced(src, j, ']') orelse return pending;
            if (j == src.len) return pending;
            if (src[j] == '{') {
                const end = balanced(src, j, '}') orelse return pending;
                return .{ .end = end, .cost = 12 };
            }
        } else if (name.len > 0 and j == src.len and (std.ascii.startsWithIgnoreCase("codex-", name) or std.ascii.startsWithIgnoreCase("file-citation", name)))
            return .{ .end = j, .cost = 1, .pending = true };
    }
    // Inline syntax at a completed line cannot keep subsequent prose hidden.
    if (std.mem.indexOfScalar(u8, "[!*_\x60~", src[i]) != null) {
        const eol = std.mem.indexOfScalarPos(u8, src, i, '\n') orelse src.len;
        var u = inlineUnit(src[0..eol], i);
        if (eol != src.len) u.pending = false;
        return u;
    }
    return inlineUnit(src, i);
}

pub fn safeMarkdownStreamEnd(src: []const u8, active: bool) usize {
    if (!active) return src.len;
    var i: usize = 0;
    var table_columns: usize = 0;
    while (i < src.len) {
        const u = unit(src, i, &table_columns);
        if (u.pending) return i;
        i = u.end;
    }
    return i;
}

pub fn snapMarkdownStreamBoundary(src: []const u8, cur: usize, next: usize, limit: usize) Boundary {
    const bytes = src[0..@min(limit, src.len)];
    var end = @min(next, bytes.len);
    if (end <= cur) return .{ .end = cur, .cost = 0 };
    while (end < bytes.len and bytes[end] & 0xc0 == 0x80) end += 1;
    if (end < bytes.len and word(bytes[end]) and word(bytes[end - 1])) {
        var lo = end;
        while (lo > 0 and end - lo < 12 and word(bytes[lo - 1])) lo -= 1;
        var hi = end;
        while (hi < bytes.len and hi - lo < 12 and word(bytes[hi])) hi += 1;
        if (hi - lo < 12) end = hi;
    }
    var i = cur;
    var table_columns: usize = 0;
    // cur is a committed boundary. A preceding pipe row supplies the context
    // when a frame starts midway through a table.
    if (cur > 1 and bytes[cur - 1] == '\n') {
        const from = if (std.mem.lastIndexOfScalar(u8, bytes[0 .. cur - 1], '\n')) |pos| pos + 1 else 0;
        const prior = bytes[from .. cur - 1];
        if (std.mem.indexOfScalar(u8, prior, '|') != null) table_columns = cells(std.mem.trim(u8, prior, " \t\r"));
    }
    var cost: usize = 0;
    while (i < end) {
        const u = unit(bytes, i, &table_columns);
        i = u.end;
        cost += u.cost;
    }
    return .{ .end = i, .cost = @max(1, cost) };
}

pub const Sample = struct { alpha: f32 = 1, dy: f32 = 0 };
const Mark = struct { start: usize, end: usize, born_at: f64 };

pub const RevealTrack = struct {
    // At most ceil(360 / 16) non-coalesced births fit in a fade window.
    marks: [24]Mark = undefined,
    len: usize = 0,

    pub fn prune(t: *RevealTrack, now: f64) void {
        var n: usize = 0;
        while (n < t.len and now - t.marks[n].born_at >= 0.36) n += 1;
        if (n > 0) {
            @memmove(t.marks[0 .. t.len - n], t.marks[n..t.len]);
            t.len -= n;
        }
    }

    pub fn append(t: *RevealTrack, start: usize, end: usize, now: f64) void {
        t.prune(now);
        if (t.len != 0) {
            const last = &t.marks[t.len - 1];
            if (last.end == start and now - last.born_at < 0.016) {
                last.end = end;
                return;
            }
        }
        t.marks[t.len] = .{ .start = start, .end = end, .born_at = now };
        t.len += 1;
    }

    pub fn settledPrefix(t: *const RevealTrack) usize {
        return if (t.len == 0) std.math.maxInt(usize) else t.marks[0].start;
    }
    pub fn sampleAt(t: *const RevealTrack, now: f64, offset: usize) Sample {
        if (offset < t.settledPrefix()) return .{};
        for (t.marks[0..t.len]) |m| {
            if (offset < m.end and offset >= m.start) {
                const v: f32 = @floatCast(1 - std.math.clamp((now - m.born_at) / 0.36, 0, 1));
                const remaining = v * v * v;
                return .{ .alpha = 1 - remaining, .dy = 3 * remaining };
            }
        }
        return .{};
    }
    pub fn active(t: *const RevealTrack, now: f64) bool {
        return t.len > 0 and now - t.marks[t.len - 1].born_at < 0.36;
    }
};

pub const StreamReveal = RevealTrack;

pub const StreamPacer = struct {
    shown: usize = 0,
    last_at: ?f64 = null,
    rate: f64 = 0,
    carry: f64 = 0,
    pacing: bool = false,
    live_seen: bool = false,
    reveal: RevealTrack = .{},
    revision: ?u64 = null,
    safe_end: usize = 0,
    stepped_serial: u64 = 0,

    pub fn active(p: *const StreamPacer, now: f64) bool {
        return p.pacing or p.reveal.active(now);
    }

    pub fn step(p: *StreamPacer, now: f64, src: []const u8, revision: u64, streaming: bool, arriving: bool, snap: bool) void {
        if (streaming and p.revision != revision) {
            p.safe_end = safeMarkdownStreamEnd(src, true);
            p.revision = revision;
        } else if (!streaming) p.revision = null;
        const limit = if (streaming) p.safe_end else src.len;
        var dt = if (p.last_at) |at| now - at else 0.016;
        p.reveal.prune(now);
        p.live_seen = p.live_seen or arriving or streaming;
        const split_rune = p.shown < limit and src[p.shown] & 0xc0 == 0x80;
        // Snap immediately after a background/minimized pause (`dt >= 1.5s`) even if the
        // previous chunk had already caught up (`!p.pacing`), so returning to foreground
        // never replays stale backlog across multiple messages or shifts layout.
        const stalled = dt >= 1.5 and (p.pacing or !streaming or (p.last_at != null and limit > p.shown + 160));
        if (snap or !p.live_seen or stalled or p.shown > limit or split_rune) {
            p.* = .{ .live_seen = p.live_seen, .shown = limit, .last_at = now, .revision = p.revision, .safe_end = p.safe_end };
            return;
        }
        p.last_at = now;
        if (p.shown >= limit) {
            p.pacing = false;
            p.carry = 0;
            p.rate = 0;
            return;
        }
        if (!p.pacing and dt > 0.05) dt = 0.016;
        dt = std.math.clamp(dt, 0, 0.35);
        const sample = src[p.shown..@min(limit, p.shown + 64)];
        var non_ascii: f64 = 0;
        for (sample) |ch| {
            if (ch >= 128) non_ascii += 1;
        }
        const scale = 0.62 + 0.38 * non_ascii / @as(f64, @floatFromInt(sample.len));
        const base = 185 * scale;
        const backlog: f64 = @floatFromInt(limit - p.shown);
        const cap = @min(1350 * scale, (660 + @max(0, backlog - 1200) * 0.45) * scale);
        const target = @min(base + backlog * 0.52, cap);
        if (p.rate == 0) p.rate = @min(target, base * 1.25) else p.rate += (target - p.rate) * (1 - @exp(-dt / 0.09));
        p.carry += p.rate * dt;
        if (p.carry >= 1) {
            const next = snapMarkdownStreamBoundary(src, p.shown, p.shown + @as(usize, @intFromFloat(p.carry)), limit);
            p.reveal.append(p.shown, next.end, now);
            p.shown = next.end;
            p.carry = @max(-24, p.carry - @as(f64, @floatFromInt(next.cost)));
        }
        p.pacing = p.shown < limit;
    }
};

test "stream boundaries hold partial syntax and charge complete links by their label" {
    const prefix = "前文\n\n";
    for ([_][]const u8{ "[read](file:///C:/a", "| A | B |\n| :-- | -", "| A | B |", "\x60\x60\x60zig\nconst x = 1;\n", "优化了**", "\x60partial", "[unfinished", "\xe4\xb8" }, 0..) |tail, i| {
        const src = try std.mem.concat(std.testing.allocator, u8, &.{ prefix, tail });
        defer std.testing.allocator.free(src);
        const expected = prefix.len + (if (i == 4) "优化了".len else @as(usize, 0));
        try std.testing.expectEqual(expected, safeMarkdownStreamEnd(src, true));
        try std.testing.expectEqual(src.len, safeMarkdownStreamEnd(src, false));
    }
    const table = "| A | B |\n| --- | :---: |\n";
    const rows = table ++ "| 新 | [a](file:///a";
    try std.testing.expectEqual(table.len, safeMarkdownStreamEnd(rows, true));
    try std.testing.expectEqual(table.len, snapMarkdownStreamBoundary(rows, 0, 1, table.len).end);
    const fence = "\x60\x60\x60c\nchar c = '*';\n\x60\x60\x60";
    try std.testing.expectEqual(fence.len, safeMarkdownStreamEnd(fence, true));
    try std.testing.expectEqual(fence.len, snapMarkdownStreamBoundary(fence, 0, 1, fence.len).end);
    const text = "你hello 好";
    try std.testing.expectEqual("你".len, snapMarkdownStreamBoundary(text, 0, 1, text.len).end);
    try std.testing.expectEqual("你hello".len, snapMarkdownStreamBoundary(text, 3, 4, text.len).end);
    const link = "[go](file:///a/long/path/(v2)/module.zig)";
    const rich = link ++ " **bold** \x60code\x60";
    const first = snapMarkdownStreamBoundary(rich, 0, 2, rich.len);
    try std.testing.expectEqual(link.len, first.end);
    try std.testing.expectEqual(2, first.cost);
    try std.testing.expectEqual(link.len + 9, snapMarkdownStreamBoundary(rich, first.end, first.end + 2, rich.len).end);
    try std.testing.expectEqual(rich.len, snapMarkdownStreamBoundary(rich, link.len + 9, link.len + 11, rich.len).end);
}

test "liquid pacing seeds history, coalesces high refresh ink, and snaps after a stall" {
    const part = "一二三 test stream **bold** ";
    const text = part ++ part ++ part ++ part ++ part;
    var history: StreamPacer = .{};
    history.step(0, text, 1, false, false, false);
    try std.testing.expectEqual(text.len, history.shown);
    try std.testing.expect(!history.active(0));
    var live: StreamPacer = .{};
    live.step(0, text, 1, true, false, false);
    try std.testing.expect(live.active(0) and live.shown < text.len);
    var at: f64 = 0;
    var previous = live.shown;
    while (live.pacing and at < 12) {
        at += 0.002;
        live.step(at, text, 1, true, false, false);
        try std.testing.expect(live.shown >= previous and std.unicode.utf8ValidateSlice(text[0..live.shown]));
        try std.testing.expect(live.reveal.len <= 24);
        previous = live.shown;
    }
    try std.testing.expectEqual(text.len, live.shown);
    try std.testing.expect(live.active(at));
    live.step(at + 0.361, text, 1, false, false, false);
    try std.testing.expect(!live.active(at + 0.361) and live.reveal.len == 0);
    const partial = text ++ "[tail](url";
    var stalled: StreamPacer = .{};
    stalled.step(0, partial, 2, true, true, false);
    stalled.step(1.5, partial, 2, true, true, false);
    try std.testing.expectEqual(text.len, stalled.shown);
    try std.testing.expect(!stalled.active(1.5));
    var reduced: StreamPacer = .{};
    reduced.step(0, partial, 2, true, true, true);
    try std.testing.expectEqual(text.len, reduced.shown);
    try std.testing.expect(!reduced.active(0));
    reduced.step(0.1, partial, 2, false, false, true);
    try std.testing.expectEqual(partial.len, reduced.shown);
    // Returning from background after a pause snaps finished/accumulated text even if !pacing.
    var bg: StreamPacer = .{};
    bg.step(0, part, 1, true, true, false);
    bg.step(0.5, part, 1, true, false, false);
    bg.shown = part.len;
    bg.pacing = false;
    bg.step(3.0, text, 2, false, false, false);
    try std.testing.expectEqual(text.len, bg.shown);
    try std.testing.expect(!bg.active(3.0));
}

test "ink ages from birth of the first contiguous chunk at 500 Hz" {
    var track: RevealTrack = .{};
    for (0..500) |i| track.append(i, i + 1, @as(f64, @floatFromInt(i)) * 0.002);
    try std.testing.expect(track.len >= 20 and track.len <= 24);
    try std.testing.expectEqual(Sample{}, track.sampleAt(1, 1));
    const young = track.sampleAt(1, 499);
    try std.testing.expect(young.alpha < 0.2 and young.dy > 2.4);
    track.prune(1.36);
    try std.testing.expect(!track.active(1.36));
}
