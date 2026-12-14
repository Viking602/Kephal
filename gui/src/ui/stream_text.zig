//! Shared streamed-AI text pacing, unit segmentation, GPU reveal transitions,
//! and waiting figure. Used by both workbench surfaces (chat prose, reasoning,
//! fenced code, tool output, subagent replies, live titles) and Settings live preview.
const std = @import("std");
const unicode = @import("unicode");
const scene = @import("scene.zig");
const theme = @import("theme.zig");
const text_mod = @import("text.zig");
const ui = @import("widget_context.zig");

const UiContext = ui.UiContext;
const Rect = ui.Rect;
const Color = ui.Color;
const rect = ui.rect;

pub const Effect = enum(u8) {
    blur_in = 0,
    soft_edge = 1,
    decode = 2,
    pixel_trail = 3,
    rise = 4,

    pub const all = [_]Effect{ .blur_in, .soft_edge, .decode, .pixel_trail, .rise };

    pub fn parse(raw: []const u8) Effect {
        if (std.mem.eql(u8, raw, "soft-edge") or std.mem.eql(u8, raw, "soft_edge")) return .soft_edge;
        if (std.mem.eql(u8, raw, "decode")) return .decode;
        if (std.mem.eql(u8, raw, "pixel-trail") or std.mem.eql(u8, raw, "pixel_trail")) return .pixel_trail;
        if (std.mem.eql(u8, raw, "rise")) return .rise;
        return .blur_in;
    }

    pub fn key(self: Effect) []const u8 {
        return switch (self) {
            .blur_in => "blur-in",
            .soft_edge => "soft-edge",
            .decode => "decode",
            .pixel_trail => "pixel-trail",
            .rise => "rise",
        };
    }

    pub fn label(self: Effect, is_zh: bool) []const u8 {
        return switch (self) {
            .blur_in => if (is_zh) "柔焦浮现" else "Blur in",
            .soft_edge => if (is_zh) "柔边渐显" else "Soft edge",
            .decode => if (is_zh) "字符解码" else "Decode",
            .pixel_trail => if (is_zh) "像素尾迹" else "Pixel trail",
            .rise => if (is_zh) "轻盈上浮" else "Rise",
        };
    }

    pub fn description(self: Effect, is_zh: bool) []const u8 {
        return switch (self) {
            .blur_in => if (is_zh) "新文字从柔和失焦迅速聚焦清晰，适合日常对话与阅读。" else "New text sharpens from a soft optical defocus into crisp ink.",
            .soft_edge => if (is_zh) "沿书写前沿柔和羽化淡入，零位移、零扰动，适合长文阅读。" else "A feathered left-to-right ink wipe with zero motion or blur.",
            .decode => if (is_zh) "字符经短促信号解码锁定真字，适合代码、数据与工具输出。" else "Characters step briefly through matching glyphs before locking in.",
            .pixel_trail => if (is_zh) "由真实字形采样硬边像素块凝聚成形，呈现清晰数字书写感。" else "Hard-edged pixel blocks sampled from each glyph coalesce into crisp text.",
            .rise => if (is_zh) "新短语轻盈向上归位淡入，适合标题、短回复与状态提示。" else "Fresh phrases glide smoothly upward into baseline with crisp opacity.",
        };
    }
};

pub const Unit = enum(u8) {
    auto = 0,
    letter = 1,
    word = 2,
    phrase = 3,

    pub const all = [_]Unit{ .auto, .letter, .word, .phrase };

    pub fn parse(raw: []const u8) Unit {
        if (std.mem.eql(u8, raw, "letter")) return .letter;
        if (std.mem.eql(u8, raw, "word")) return .word;
        if (std.mem.eql(u8, raw, "phrase")) return .phrase;
        return .auto;
    }

    pub fn key(self: Unit) []const u8 {
        return switch (self) {
            .auto => "auto",
            .letter => "letter",
            .word => "word",
            .phrase => "phrase",
        };
    }

    pub fn label(self: Unit, is_zh: bool) []const u8 {
        return switch (self) {
            .auto => if (is_zh) "智能匹配" else "Auto",
            .letter => if (is_zh) "逐字" else "Letter",
            .word => if (is_zh) "逐词" else "Word",
            .phrase => if (is_zh) "逐句" else "Phrase",
        };
    }
};

pub const Context = enum(u8) {
    prose,
    reasoning,
    code,
    title,
};

pub const Config = struct {
    effect: Effect = .blur_in,
    unit: Unit = .auto,
    smart_context: bool = true,
    pace_cps: u16 = 110,
    buffer_ms: u16 = 400,
    transition_ms: u16 = 300,
    wait_figure: bool = true,

    pub fn resolveEffect(self: Config, ctx: Context) Effect {
        if (!self.smart_context) return self.effect;
        return switch (ctx) {
            .prose, .reasoning => self.effect,
            .code => if (self.effect == .pixel_trail) .pixel_trail else .decode,
            .title => .rise,
        };
    }

    pub fn resolveUnit(self: Config, ctx: Context, arrival_cps: f64) Unit {
        // Never split code, data, or tool output by phrase (breaks 3.14, 1,000, a.b).
        if (ctx == .code) return .letter;
        if (ctx == .title) {
            if (self.unit == .auto or self.smart_context) return .phrase;
            return self.unit;
        }
        if (self.unit != .auto) return self.unit;
        if (arrival_cps > 0 and arrival_cps < 32.0) return .letter;
        return .word;
    }

    pub fn paceCps(self: Config) f64 {
        return @floatFromInt(std.math.clamp(self.pace_cps, 40, 260));
    }

    pub fn bufferSec(self: Config) f64 {
        return @as(f64, @floatFromInt(std.math.clamp(self.buffer_ms, 100, 800))) / 1000.0;
    }

    pub fn transitionSec(self: Config) f64 {
        return @as(f64, @floatFromInt(std.math.clamp(self.transition_ms, 120, 550))) / 1000.0;
    }
};

// ── Markdown & Unit-Aware Boundary Scanner ──────────────────────────────────

pub const Boundary = struct { end: usize, cost: usize, held_phrase: bool = false };
const ScanUnit = struct { end: usize, cost: usize, pending: bool = false };

fn run(src: []const u8, i: usize) usize {
    var j = i + 1;
    while (j < src.len and src[j] == src[i]) j += 1;
    return j - i;
}

fn wordByte(ch: u8) bool {
    return ch == '_' or std.ascii.isAlphanumeric(ch);
}

fn isCjkCodepoint(cp: u21) bool {
    return switch (cp) {
        0x3000...0x303f,
        0x3040...0x30ff,
        0x3400...0x4dbf,
        0x4e00...0x9fff,
        0xac00...0xd7af,
        0xf900...0xfaff,
        0xff00...0xff60,
        0x20000...0x323af,
        => true,
        else => false,
    };
}

fn isCjkPhraseStop(cp: u21) bool {
    return switch (cp) {
        '，', '。', '；', '：', '！', '？', '、' => true,
        else => false,
    };
}

fn isGluedCloser(cp: u21) bool {
    return switch (cp) {
        '，', '。', '：', '；', '！', '？', '）', '》', '】', '、', '」', '』', '〉', '〕', '］', '｝', '．', '”', '’' => true,
        else => false,
    };
}

fn utf8LenAt(src: []const u8, i: usize) usize {
    if (i >= src.len) return 0;
    return std.unicode.utf8ByteSequenceLength(src[i]) catch 1;
}

fn decodeAt(src: []const u8, i: usize) ?struct { cp: u21, len: usize } {
    if (i >= src.len) return null;
    const n = std.unicode.utf8ByteSequenceLength(src[i]) catch return .{ .cp = src[i], .len = 1 };
    if (i + n > src.len) return null;
    const cp = std.unicode.utf8Decode(src[i..][0..n]) catch return .{ .cp = src[i], .len = 1 };
    return .{ .cp = cp, .len = n };
}

fn visualCharWeight(cp: u21) f64 {
    // One CJK ideograph carries roughly 1.65x the reading density of a Latin letter,
    // so 110 visual chars/s reads at ~67 CJK chars/s and ~110 Latin chars/s.
    return if (isCjkCodepoint(cp)) 1.65 else 1.0;
}

pub fn countVisualChars(slice: []const u8) f64 {
    var total: f64 = 0;
    var i: usize = 0;
    while (i < slice.len) {
        const d = decodeAt(slice, i) orelse {
            i += 1;
            continue;
        };
        total += visualCharWeight(d.cp);
        i += d.len;
    }
    return total;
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

fn inlineUnit(src: []const u8, i: usize) ScanUnit {
    const ch = src[i];
    const rune_len = std.unicode.utf8ByteSequenceLength(ch) catch 1;
    const end = @min(i + rune_len, src.len);
    const plain = ScanUnit{ .end = end, .cost = 1, .pending = i + rune_len > src.len };
    const pending = ScanUnit{ .end = end, .cost = 1, .pending = true };
    if (ch == '\\' and i + 1 < src.len and std.ascii.isPunctuation(src[i + 1])) return .{ .end = i + 2, .cost = 1 };
    if (ch == '[' or std.mem.startsWith(u8, src[i..], "![")) {
        const open = if (ch == '!') i + 1 else i;
        const label = balanced(src, open, ']') orelse return pending;
        if (label == src.len) return pending;
        if (src[label] == '(') {
            const stop = balanced(src, label, ')') orelse return pending;
            return .{ .end = stop, .cost = @max(1, @as(usize, @intFromFloat(@round(countVisualChars(src[open + 1 .. label - 1]))))) };
        }
    }
    if (ch == '\x60' or ch == '*' or ch == '_' or ch == '~') {
        const n = run(src, i);
        if (ch == '_' and i > 0 and wordByte(src[i - 1])) return plain;
        if (ch == '~' and n == 1 and i + n < src.len) return plain;
        if (ch != '\x60' and i + n < src.len and std.ascii.isWhitespace(src[i + n])) return plain;
        var j = i + n;
        while (std.mem.indexOfScalarPos(u8, src, j, ch)) |k| {
            const count = run(src, k);
            j = k + count;
            if (count == n and (ch == '\x60' or !std.ascii.isWhitespace(src[k - 1])) and (k == 0 or src[k - 1] != '\\')) {
                const inner = src[i + n .. k];
                return .{ .end = j, .cost = @max(1, @as(usize, @intFromFloat(@round(countVisualChars(inner))))) };
            }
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

const FenceState = struct {
    char: u8 = 0,
    len: usize = 0,
    is_mermaid: bool = false,
};

fn openingFence(src: []const u8, line_start: usize, line: Line) ?FenceState {
    const t = line.bytes;
    if (t.len < 3 or (t[0] != '\x60' and t[0] != '~')) return null;
    if (@intFromPtr(t.ptr) - @intFromPtr(src[line_start..].ptr) > 3) return null;
    const n = run(t, 0);
    if (n < 3) return null;
    const info = std.mem.trim(u8, t[n..], " \t\r");
    // CommonMark backtick info strings cannot contain backticks.
    if (t[0] == '\x60' and std.mem.indexOfScalar(u8, info, '\x60') != null) return null;
    const lang_end = std.mem.indexOfAny(u8, info, " \t") orelse info.len;
    const lang = info[0..lang_end];
    return .{ .char = t[0], .len = n, .is_mermaid = std.ascii.eqlIgnoreCase(lang, "mermaid") };
}

fn isClosingFence(line: Line, fence: FenceState) bool {
    return line.bytes.len >= fence.len and std.mem.allEqual(u8, line.bytes, fence.char);
}

fn looksLikePartialClosingFence(src: []const u8, line_start: usize, line: Line, fence: FenceState) bool {
    if (line.complete or line.bytes.len == 0) return false;
    if (@intFromPtr(line.bytes.ptr) - @intFromPtr(src[line_start..].ptr) > 3) return false;
    return std.mem.allEqual(u8, line.bytes, fence.char);
}

/// Returns the open code fence state at UTF-8 byte position `pos` (if inside a fenced block).
pub fn fenceStateAt(src: []const u8, pos: usize) ?FenceState {
    var i: usize = 0;
    var active: ?FenceState = null;
    const limit = @min(pos, src.len);
    while (i < limit) {
        const line = lineAt(src, i);
        if (active) |fence| {
            if (isClosingFence(line, fence)) {
                active = null;
            }
        } else {
            if (line.complete and line.end <= limit) {
                if (openingFence(src, i, line)) |fence| active = fence;
            }
        }
        if (line.end <= i) break;
        i = line.end;
    }
    return active;
}

fn trimIncompleteUtf8(src: []const u8, end: usize) usize {
    var limit = @min(end, src.len);
    if (limit == 0 or src[limit - 1] < 128) return limit;
    var lead = limit - 1;
    while (lead > 0 and src[lead] & 0xc0 == 0x80) lead -= 1;
    const expected = std.unicode.utf8ByteSequenceLength(src[lead]) catch 1;
    if (lead + expected > limit) limit = lead;
    return limit;
}

// The scanner advances from a previously committed boundary. Table headers
// and their separator, complete rows, and inline syntax enter atomically.
// Open fenced code blocks stream live after their opening line completes!
fn unit(src: []const u8, i: usize, table_columns: *usize) ScanUnit {
    if (i == 0 or src[i - 1] == '\n') {
        const line = lineAt(src, i);
        const t = line.bytes;
        const pending = ScanUnit{ .end = line.end, .cost = 1, .pending = true };
        if (openingFence(src, i, line)) |fence| {
            // Hold the opening fence header line until its newline arrives so the
            // language badge never flickers (`z` -> `zi` -> `zig`).
            if (!line.complete) return pending;
            // Once the opening header line is complete, release the header so the
            // code body streams smoothly by letter!
            _ = fence;
            return .{ .end = line.end, .cost = 1 };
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
                    while (end < line.end and wordByte(src[begin]) and wordByte(src[end]) and end - begin < 12) end += 1;
                    return .{ .end = end, .cost = @max(1, u.cost + end - u.end) };
                }
            }
        }
        if (!line.complete and t.len != 0 and std.mem.findNone(u8, t, "#-*>_= \t") == null) return pending;
    }
    if (src[i] == ':' and (i == 0 or (!wordByte(src[i - 1]) and src[i - 1] != ':'))) {
        var j = i + run(src, i);
        const tag = j;
        while (j < src.len and (wordByte(src[j]) or src[j] == '-')) j += 1;
        const name = src[tag..j];
        if (std.ascii.startsWithIgnoreCase(name, "codex-") or std.ascii.eqlIgnoreCase(name, "file-citation")) {
            const pending = ScanUnit{ .end = j, .cost = 1, .pending = true };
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
    var fence: ?FenceState = null;
    while (i < src.len) {
        if (fence) |active_fence| {
            const line = lineAt(src, i);
            if (isClosingFence(line, active_fence)) {
                fence = null;
                i = line.end;
                continue;
            }
            if (line.complete) {
                i = line.end;
                continue;
            }
            // Tail inside an open code fence:
            // - For Mermaid, hold the partial final line so progressive diagrams stay valid.
            // - For normal code, hold ONLY a partial closing-fence prefix (e.g. "``") or split UTF-8.
            if (active_fence.is_mermaid or looksLikePartialClosingFence(src, i, line, active_fence)) {
                return i;
            }
            return trimIncompleteUtf8(src, src.len);
        }
        if (i == 0 or src[i - 1] == '\n') {
            const line = lineAt(src, i);
            if (openingFence(src, i, line)) |opened| {
                if (!line.complete) return i;
                fence = opened;
                i = line.end;
                continue;
            }
        }
        const u = unit(src, i, &table_columns);
        if (u.pending) return i;
        i = u.end;
    }
    return i;
}

fn isAsciiPhraseBreak(bytes: []const u8, idx: usize, streaming: bool) bool {
    const ch = bytes[idx];
    if (ch == '\n') return true;
    if (ch != ',' and ch != '.' and ch != ';' and ch != ':' and ch != '!' and ch != '?') return false;
    // Never break inside numbers (3.14, 1,000), identifiers (a.b), or URLs (https://...).
    if (idx + 1 >= bytes.len) return !streaming;
    var next = idx + 1;
    // Allow closing quote/bracket immediately after sentence/clause punctuation.
    while (next < bytes.len and (bytes[next] == '"' or bytes[next] == '\'' or bytes[next] == ')' or bytes[next] == ']')) next += 1;
    if (next >= bytes.len) return !streaming;
    if (!std.ascii.isWhitespace(bytes[next])) return false;
    // Avoid breaking right after a bare numeric list prefix ("1. " at line start).
    if (ch == '.' and idx > 0 and std.ascii.isDigit(bytes[idx - 1])) {
        var back = idx;
        while (back > 0 and std.ascii.isDigit(bytes[back - 1])) back -= 1;
        if (back == 0 or bytes[back - 1] == '\n') return false;
    }
    return true;
}

fn advancePlainLetter(bytes: []const u8, cur: usize) usize {
    if (cur >= bytes.len) return cur;
    const len = utf8LenAt(bytes, cur);
    return @min(cur + len, bytes.len);
}

fn isInlineWordCont(bytes: []const u8, i: usize) bool {
    const ch = bytes[i];
    if (wordByte(ch) or ch == '\'' or ch == '-') return true;
    // Keep numbers (3.14, 1,000), dotted identifiers (a.b), paths, and URLs unbroken inside a word.
    if ((ch == '.' or ch == ',' or ch == ':' or ch == '/') and i > 0 and i + 1 < bytes.len and wordByte(bytes[i - 1]) and wordByte(bytes[i + 1])) {
        return true;
    }
    return false;
}

fn advancePlainWord(bytes: []const u8, cur: usize) usize {
    if (cur >= bytes.len) return cur;
    var i = cur;
    // Consume leading spaces/tabs on the same line.
    while (i < bytes.len and (bytes[i] == ' ' or bytes[i] == '\t')) i += 1;
    if (i >= bytes.len) return bytes.len;
    if (bytes[i] == '\n') return i + 1;
    const first = decodeAt(bytes, i) orelse return advancePlainLetter(bytes, i);
    if (isCjkCodepoint(first.cp)) {
        i += first.len;
        // Take a natural 1-2 CJK char cluster + any glued closing punctuation.
        if (decodeAt(bytes, i)) |second| {
            if (isCjkCodepoint(second.cp) and !isGluedCloser(second.cp)) {
                i += second.len;
            }
        }
        while (decodeAt(bytes, i)) |closer| {
            if (!isGluedCloser(closer.cp)) break;
            i += closer.len;
        }
        return i;
    }
    if (wordByte(bytes[i])) {
        const start = i;
        while (i < bytes.len and i - start < 28 and isInlineWordCont(bytes, i)) i += 1;
        // Attach trailing punctuation (like ',' or '.') to the word.
        while (i < bytes.len and (bytes[i] == '.' or bytes[i] == ',' or bytes[i] == ';' or bytes[i] == ':' or bytes[i] == '!' or bytes[i] == '?' or bytes[i] == ')' or bytes[i] == '"' or bytes[i] == '\'')) {
            if (i + 1 < bytes.len and wordByte(bytes[i + 1])) break;
            i += 1;
        }
        return i;
    }
    i += first.len;
    while (decodeAt(bytes, i)) |closer| {
        if (!isGluedCloser(closer.cp)) break;
        i += closer.len;
    }
    return i;
}

fn advancePlainPhrase(bytes: []const u8, cur: usize, streaming: bool) Boundary {
    if (cur >= bytes.len) return .{ .end = cur, .cost = 0 };
    var i = cur;
    var chars: f64 = 0;
    var fallback_word_end: ?usize = null;
    while (i < bytes.len) {
        const d = decodeAt(bytes, i) orelse break;
        chars += visualCharWeight(d.cp);
        if (d.len == 1) {
            if (isAsciiPhraseBreak(bytes, i, streaming)) {
                i += 1;
                while (i < bytes.len and (bytes[i] == '"' or bytes[i] == '\'' or bytes[i] == ')' or bytes[i] == ']')) i += 1;
                while (i < bytes.len and (bytes[i] == ' ' or bytes[i] == '\t')) i += 1;
                return .{ .end = i, .cost = @max(1, @as(usize, @intFromFloat(@round(chars)))) };
            }
            if (chars >= 56 and fallback_word_end == null and std.ascii.isWhitespace(bytes[i])) {
                fallback_word_end = i + 1;
            }
        } else if (isCjkPhraseStop(d.cp)) {
            i += d.len;
            while (decodeAt(bytes, i)) |closer| {
                if (!isGluedCloser(closer.cp)) break;
                i += closer.len;
            }
            while (i < bytes.len and (bytes[i] == ' ' or bytes[i] == '\t')) i += 1;
            return .{ .end = i, .cost = @max(1, @as(usize, @intFromFloat(@round(chars)))) };
        } else if (chars >= 56 and fallback_word_end == null and isCjkCodepoint(d.cp)) {
            fallback_word_end = i + d.len;
        }
        i += d.len;
        // Safety valve: don't stall forever on an unbroken run-on clause.
        if (chars >= 76) {
            const stop = fallback_word_end orelse i;
            return .{ .end = stop, .cost = @max(1, @as(usize, @intFromFloat(@round(countVisualChars(bytes[cur..stop]))))) };
        }
    }
    if (streaming) {
        // Wait until the full phrase arrives.
        return .{ .end = cur, .cost = 0, .held_phrase = true };
    }
    return .{ .end = bytes.len, .cost = @max(1, @as(usize, @intFromFloat(@round(chars)))) };
}

fn snapMarkdownStep(bytes: []const u8, cur: usize, unit_mode: Unit, streaming: bool) Boundary {
    if (cur >= bytes.len) return .{ .end = cur, .cost = 0 };
    // Inside an open fenced code block, stream letter-by-letter without Markdown inline parsing.
    if (fenceStateAt(bytes, cur)) |fence| {
        if (cur == 0 or bytes[cur - 1] == '\n') {
            const line = lineAt(bytes, cur);
            if (isClosingFence(line, fence)) return .{ .end = line.end, .cost = 1 };
        }
        const next = advancePlainLetter(bytes, cur);
        return .{ .end = next, .cost = 1 };
    }

    var table_columns: usize = 0;
    if (cur > 1 and bytes[cur - 1] == '\n') {
        const from = if (std.mem.lastIndexOfScalar(u8, bytes[0 .. cur - 1], '\n')) |pos| pos + 1 else 0;
        const prior = bytes[from .. cur - 1];
        if (std.mem.indexOfScalar(u8, prior, '|') != null) table_columns = cells(std.mem.trim(u8, prior, " \t\r"));
    }

    const first = unit(bytes, cur, &table_columns);
    // Atomic Markdown constructs (tables, links, bold/code spans, directives, fence headers) release as one step.
    const atomic = first.end > advancePlainLetter(bytes, cur) or bytes[cur] == '\n';
    if (unit_mode == .letter or atomic) {
        return .{ .end = first.end, .cost = @max(1, first.cost) };
    }

    if (unit_mode == .word) {
        const target = advancePlainWord(bytes, cur);
        var i = cur;
        var cost: usize = 0;
        while (i < target) {
            const u = unit(bytes, i, &table_columns);
            if (u.end <= i) break;
            i = u.end;
            cost += @max(1, u.cost);
        }
        return .{ .end = i, .cost = @max(1, cost) };
    }

    // Phrase mode in Markdown prose: scan until phrase stop or atomic block boundary.
    var i = cur;
    var chars: f64 = 0;
    var fallback_word_end: ?usize = null;
    while (i < bytes.len) {
        if (i == 0 or bytes[i - 1] == '\n') {
            const line = lineAt(bytes, i);
            if (openingFence(bytes, i, line) != null) {
                if (i > cur) return .{ .end = i, .cost = @max(1, @as(usize, @intFromFloat(@round(chars)))) };
                return .{ .end = line.end, .cost = 1 };
            }
        }
        const u = unit(bytes, i, &table_columns);
        if (u.end <= i) break;
        const step_slice = bytes[i..u.end];
        chars += @floatFromInt(@max(1, u.cost));
        if (u.end == i + 1 and isAsciiPhraseBreak(bytes, i, streaming)) {
            i = u.end;
            while (i < bytes.len and (bytes[i] == '"' or bytes[i] == '\'' or bytes[i] == ')' or bytes[i] == ']')) i += 1;
            while (i < bytes.len and (bytes[i] == ' ' or bytes[i] == '\t')) i += 1;
            return .{ .end = i, .cost = @max(1, @as(usize, @intFromFloat(@round(chars)))) };
        }
        if (decodeAt(bytes, i)) |d| {
            if (u.end == i + d.len and isCjkPhraseStop(d.cp)) {
                i = u.end;
                while (decodeAt(bytes, i)) |closer| {
                    if (!isGluedCloser(closer.cp)) break;
                    i += closer.len;
                }
                while (i < bytes.len and (bytes[i] == ' ' or bytes[i] == '\t')) i += 1;
                return .{ .end = i, .cost = @max(1, @as(usize, @intFromFloat(@round(chars)))) };
            }
            if (chars >= 56 and fallback_word_end == null) {
                if (d.len == 1 and std.ascii.isWhitespace(bytes[i])) fallback_word_end = u.end;
                if (d.len > 1 and isCjkCodepoint(d.cp)) fallback_word_end = u.end;
            }
        }
        if (std.mem.indexOfScalar(u8, step_slice, '\n') != null) {
            return .{ .end = u.end, .cost = @max(1, @as(usize, @intFromFloat(@round(chars)))) };
        }
        i = u.end;
        if (chars >= 76) {
            const stop = fallback_word_end orelse i;
            return .{ .end = stop, .cost = @max(1, @as(usize, @intFromFloat(@round(countVisualChars(bytes[cur..stop]))))) };
        }
    }
    if (streaming) return .{ .end = cur, .cost = 0, .held_phrase = true };
    return .{ .end = bytes.len, .cost = @max(1, @as(usize, @intFromFloat(@round(chars)))) };
}

/// Legacy-compatible boundary snapper used by unit tests and Markdown streaming.
pub fn snapMarkdownStreamBoundary(src: []const u8, cur: usize, next: usize, limit: usize) Boundary {
    const bytes = src[0..@min(limit, src.len)];
    var end = @min(next, bytes.len);
    if (end <= cur) return .{ .end = cur, .cost = 0 };
    while (end < bytes.len and bytes[end] & 0xc0 == 0x80) end += 1;
    if (fenceStateAt(bytes, cur)) |fence| {
        if (cur == 0 or bytes[cur - 1] == '\n') {
            const line = lineAt(bytes, cur);
            if (isClosingFence(line, fence)) return .{ .end = line.end, .cost = 1 };
        }
        return .{ .end = end, .cost = @max(1, @as(usize, @intFromFloat(@round(countVisualChars(bytes[cur..end]))))) };
    }
    if (end < bytes.len and wordByte(bytes[end]) and wordByte(bytes[end - 1])) {
        var lo = end;
        while (lo > 0 and end - lo < 12 and wordByte(bytes[lo - 1])) lo -= 1;
        var hi = end;
        while (hi < bytes.len and hi - lo < 12 and wordByte(bytes[hi])) hi += 1;
        if (hi - lo < 12) end = hi;
    }
    var i = cur;
    var table_columns: usize = 0;
    if (cur > 1 and bytes[cur - 1] == '\n') {
        const from = if (std.mem.lastIndexOfScalar(u8, bytes[0 .. cur - 1], '\n')) |pos| pos + 1 else 0;
        const prior = bytes[from .. cur - 1];
        if (std.mem.indexOfScalar(u8, prior, '|') != null) table_columns = cells(std.mem.trim(u8, prior, " \t\r"));
    }
    var cost: usize = 0;
    while (i < end) {
        const u = unit(bytes, i, &table_columns);
        if (u.end <= i) break;
        i = u.end;
        cost += u.cost;
    }
    return .{ .end = i, .cost = @max(1, cost) };
}

// ── RevealTrack & Adaptive Buffer StreamPacer ───────────────────────────────

pub const Sample = struct {
    progress: f32 = 1.0,
    alpha: f32 = 1.0,
    dy: f32 = 0.0,
    settled: bool = true,
    unit_pos: f32 = 1.0,
    unit_span: usize = 0,
};

const Mark = struct { start: usize, end: usize, born_at: f64 };

pub const RevealTrack = struct {
    pub const max_marks = 96;
    marks: [max_marks]Mark = undefined,
    len: usize = 0,
    duration: f64 = 0.30,

    pub fn prune(t: *RevealTrack, now: f64) void {
        const dur = @max(0.05, t.duration);
        var n: usize = 0;
        while (n < t.len and now - t.marks[n].born_at >= dur) n += 1;
        if (n > 0) {
            @memmove(t.marks[0 .. t.len - n], t.marks[n..t.len]);
            t.len -= n;
        }
    }

    pub fn append(t: *RevealTrack, start: usize, end: usize, now: f64) void {
        if (end <= start) return;
        t.prune(now);
        if (t.len != 0) {
            const last = &t.marks[t.len - 1];
            if (last.end == start and now - last.born_at < 0.004) {
                last.end = end;
                return;
            }
        }
        if (t.len == max_marks) {
            // Coalesce the two oldest adjacent marks instead of overflowing at high refresh/CPS.
            t.marks[0].end = t.marks[1].end;
            @memmove(t.marks[1 .. t.len - 1], t.marks[2..t.len]);
            t.len -= 1;
        }
        t.marks[t.len] = .{ .start = start, .end = end, .born_at = now };
        t.len += 1;
    }

    pub fn settledPrefix(t: *const RevealTrack) usize {
        return if (t.len == 0) std.math.maxInt(usize) else t.marks[0].start;
    }

    pub fn sampleAt(t: *const RevealTrack, now: f64, offset: usize) Sample {
        if (offset < t.settledPrefix()) return .{};
        const dur = @max(0.05, t.duration);
        for (t.marks[0..t.len]) |m| {
            if (offset < m.end and offset >= m.start) {
                const p_f64 = std.math.clamp((now - m.born_at) / dur, 0.0, 1.0);
                if (p_f64 >= 1.0) return .{};
                const p: f32 = @floatCast(p_f64);
                const v = 1.0 - p;
                const rem = v * v * v;
                const span = m.end - m.start;
                const upos: f32 = if (span <= 1) 0.0 else @as(f32, @floatFromInt(offset - m.start)) / @as(f32, @floatFromInt(span - 1));
                return .{
                    .progress = p,
                    .alpha = 1.0 - rem,
                    .dy = 4.5 * rem,
                    .settled = false,
                    .unit_pos = std.math.clamp(upos, 0.0, 1.0),
                    .unit_span = span,
                };
            }
        }
        return .{};
    }

    pub fn active(t: *const RevealTrack, now: f64) bool {
        return t.len > 0 and now - t.marks[t.len - 1].born_at < @max(0.05, t.duration);
    }
};

pub const StreamReveal = RevealTrack;

pub const StreamPacer = struct {
    shown: usize = 0,
    last_at: ?f64 = null,
    rate: f64 = 0,
    carry: f64 = 0,
    arrival_cps: f64 = 0,
    last_limit: usize = 0,
    last_arrival_at: ?f64 = null,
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
        p.stepWithConfig(now, src, revision, streaming, arriving, snap, .{}, .prose, true);
    }

    pub fn stepWithConfig(
        p: *StreamPacer,
        now: f64,
        src: []const u8,
        revision: u64,
        streaming: bool,
        arriving: bool,
        snap: bool,
        cfg: Config,
        ctx: Context,
        markdown_mode: bool,
    ) void {
        p.reveal.duration = cfg.transitionSec();
        if (streaming and p.revision != revision) {
            p.safe_end = if (markdown_mode) safeMarkdownStreamEnd(src, true) else trimIncompleteUtf8(src, src.len);
            p.revision = revision;
        } else if (!streaming) {
            p.revision = null;
        }
        const limit = if (streaming) @min(p.safe_end, src.len) else src.len;
        var dt = if (p.last_at) |at| now - at else 0.016;
        p.reveal.prune(now);
        p.live_seen = p.live_seen or arriving or streaming;
        const split_rune = p.shown < limit and src[p.shown] & 0xc0 == 0x80;
        const stalled = dt >= 1.5 and (p.pacing or !streaming or (p.last_at != null and limit > p.shown + 160));
        if (snap or !p.live_seen or stalled or p.shown > limit or split_rune) {
            p.* = .{
                .live_seen = p.live_seen,
                .shown = limit,
                .last_at = now,
                .last_limit = limit,
                .revision = p.revision,
                .safe_end = p.safe_end,
                .reveal = .{ .duration = cfg.transitionSec() },
            };
            return;
        }

        // Update smoothed incoming arrival rate whenever new safe bytes land.
        if (limit > p.last_limit) {
            const added_chars = countVisualChars(src[p.last_limit..limit]);
            if (p.last_arrival_at) |prev_at| {
                const span = std.math.clamp(now - prev_at, 0.016, 2.0);
                const inst = std.math.clamp(added_chars / span, 5.0, 1200.0);
                p.arrival_cps = if (p.arrival_cps == 0) inst else p.arrival_cps * 0.72 + inst * 0.28;
            } else {
                p.arrival_cps = cfg.paceCps();
            }
            p.last_arrival_at = now;
            p.last_limit = limit;
        } else if (streaming and p.last_arrival_at != null and now - p.last_arrival_at.? > 0.65) {
            // Gently decay arrival estimate during a long network stall.
            p.arrival_cps *= @exp(-std.math.clamp(dt, 0, 0.25) / 1.4);
        }

        p.last_at = now;
        if (p.shown >= limit) {
            p.pacing = false;
            p.carry = 0;
            p.rate = 0;
            return;
        }
        if (!p.pacing and dt > 0.05) dt = 0.016;
        dt = std.math.clamp(dt, 0.0, 0.35);

        const base_cps = cfg.paceCps();
        const buf_sec = cfg.bufferSec();
        const backlog_chars = countVisualChars(src[p.shown..limit]);
        const eff_arrival = if (p.arrival_cps > 1.0) p.arrival_cps else base_cps;

        var target: f64 = base_cps;
        if (!streaming) {
            // Stream ended: smoothly drain the final buffer in ~0.35s so the ending never lags or pops.
            const drain_window = @max(0.20, buf_sec * 0.88);
            target = @max(base_cps * 1.10, backlog_chars / drain_window);
        } else {
            const desired_buf = @max(8.0, @min(eff_arrival, 420.0) * buf_sec);
            if (backlog_chars > desired_buf) {
                const catchup = (backlog_chars - desired_buf) / @max(0.18, buf_sec);
                target = @max(base_cps, @min(eff_arrival, base_cps * 3.5) + catchup);
            } else if (p.shown < 24) {
                // Opening phase: hold a calm steady pace without sprinting or stalling.
                target = base_cps * 0.90;
            } else {
                // Glide smoothly across inter-chunk gaps instead of slamming into an empty buffer.
                const fill_ratio = std.math.clamp(backlog_chars / desired_buf, 0.0, 1.0);
                const floor_cps = @max(22.0, base_cps * 0.34);
                target = floor_cps + (base_cps - floor_cps) * fill_ratio;
            }
        }
        const ceiling = @max(base_cps * 8.0, 960.0);
        target = std.math.clamp(target, 18.0, ceiling);

        if (p.rate == 0) {
            p.rate = @min(target, base_cps);
        } else {
            p.rate += (target - p.rate) * (1.0 - @exp(-dt / 0.12));
        }

        const effective_unit = cfg.resolveUnit(ctx, p.arrival_cps);
        const bytes = src[0..limit];
        p.carry += p.rate * dt;
        // Release the very first unit immediately on arrival for minimal TTFT and
        // zero empty-body layout flash on high-refresh (120/240 Hz) frames.
        if (p.shown == 0 and p.carry < 1.0) p.carry = 1.0;

        if (p.carry >= 1.0) {
            // Advance unit by unit up to the character budget for this frame,
            // staggering discrete births across the frame interval so motion stays silky at all refresh rates.
            var steps_buf: [16]struct { start: usize, end: usize } = undefined;
            var step_count: usize = 0;
            var held_phrase = false;
            var budget = p.carry;

            while (budget >= 1.0 and p.shown < limit and step_count < steps_buf.len) {
                const cur = p.shown;
                const bnd: Boundary = if (markdown_mode)
                    snapMarkdownStep(bytes, cur, effective_unit, streaming)
                else switch (effective_unit) {
                    .letter, .auto => blk: {
                        const nxt = advancePlainLetter(bytes, cur);
                        break :blk .{ .end = nxt, .cost = 1 };
                    },
                    .word => blk: {
                        const nxt = advancePlainWord(bytes, cur);
                        break :blk .{ .end = nxt, .cost = @max(1, @as(usize, @intFromFloat(@round(countVisualChars(bytes[cur..nxt]))))) };
                    },
                    .phrase => advancePlainPhrase(bytes, cur, streaming),
                };

                if (bnd.held_phrase or bnd.end <= cur) {
                    held_phrase = bnd.held_phrase;
                    break;
                }
                steps_buf[step_count] = .{ .start = cur, .end = bnd.end };
                step_count += 1;
                p.shown = bnd.end;
                budget -= @floatFromInt(@max(1, bnd.cost));
                // In phrase mode, release at most 2 phrases per frame so phrases read distinctly.
                if (effective_unit == .phrase and step_count >= 2) break;
            }

            if (step_count > 0) {
                const stagger_span = @min(dt * 0.82, 0.028);
                for (steps_buf[0..step_count], 0..) |st, si| {
                    const frac = if (step_count <= 1) 1.0 else @as(f64, @floatFromInt(si + 1)) / @as(f64, @floatFromInt(step_count));
                    const born = now - stagger_span * (1.0 - frac);
                    p.reveal.append(st.start, st.end, born);
                }
                p.carry = @max(-18.0, budget);
            } else if (held_phrase) {
                // Keep modest carry while waiting for a complete phrase to arrive.
                p.carry = @min(p.carry, 12.0);
            }
        }
        p.pacing = p.shown < limit and !(effective_unit == .phrase and streaming and p.carry >= 1.0 and !canReleasePhrase(bytes, p.shown, markdown_mode));
    }
};

fn canReleasePhrase(bytes: []const u8, cur: usize, markdown_mode: bool) bool {
    if (cur >= bytes.len) return false;
    const bnd = if (markdown_mode) snapMarkdownStep(bytes, cur, .phrase, true) else advancePlainPhrase(bytes, cur, true);
    return !bnd.held_phrase and bnd.end > cur;
}

// ── GPU Reveal Transitions (Blur in, Soft edge, Decode, Pixel trail, Rise) ─

fn smoothstep(edge0: f32, edge1: f32, x: f32) f32 {
    const t = std.math.clamp((x - edge0) / @max(0.0001, edge1 - edge0), 0.0, 1.0);
    return t * t * (3.0 - 2.0 * t);
}

fn glyphHash(seed: usize, step: u32) u32 {
    var x: u32 = @truncate(seed *% 2654435761 ^ (@as(usize, step) *% 2246822519));
    x ^= x >> 16;
    x *%= 0x7feb352d;
    x ^= x >> 15;
    x *%= 0x846ca68b;
    x ^= x >> 16;
    return x;
}

fn itemBounds(q: scene.Rect, pad: f32) scene.Box {
    return .{
        .left = @intFromFloat(@floor(q[0] - pad)),
        .top = @intFromFloat(@floor(q[1] - pad)),
        .right = @intFromFloat(@ceil(q[0] + q[2] + pad)),
        .bottom = @intFromFloat(@ceil(q[1] + q[3] + pad)),
    };
}

const narrow_decode_pool = [_]u21{ ':', '/', '-', '+', '=', '~', '*', '#', '0', '1', 'x', '_' };
const wide_decode_pool = [_]u21{ '◇', '◈', '□', '▪', '┼', '·', ':', '+' };

fn applyDecodeGlyph(
    c: *UiContext,
    item: anytype,
    sample: Sample,
    byte_offset: usize,
    spec: text_mod.FontSpec,
    font_px: f32,
) !void {
    const p = sample.progress;
    // Color emoji fall back to crisp alpha fade.
    if (item.i.params[0] != 2) {
        item.i.color[3] *= smoothstep(0.0, 0.75, p);
        return;
    }
    const h0 = glyphHash(byte_offset, 0);
    const lock_p: f32 = 0.56 + 0.16 * (@as(f32, @floatFromInt(h0 & 0xff)) / 255.0);
    const accent = c.palette.accent;
    if (p < lock_p) {
        const step: u32 = @intFromFloat(@floor(p * 13.0));
        const h = glyphHash(byte_offset, step + 1);
        const orig = item.i.rect;
        const wide = orig[2] >= font_px * c.scale * 0.72;
        var sub = if (wide)
            try c.text.glyph(wide_decode_pool[h % wide_decode_pool.len], spec)
        else
            try c.text.glyph(narrow_decode_pool[h % narrow_decode_pool.len], spec);
        if (sub.rect[2] == 0 or sub.rect[3] == 0) {
            sub = try c.text.glyph(narrow_decode_pool[h % narrow_decode_pool.len], spec);
        }
        if (sub.rect[2] > 0 and sub.rect[3] > 0) {
            const sub_w = scene.number(sub.rect[2]) * sub.scale;
            const sub_h = scene.number(sub.rect[3]) * sub.scale;
            const cx = orig[0] + orig[2] * 0.5;
            const cy = orig[1] + orig[3] * 0.5;
            item.i.rect = .{ @round(cx - sub_w * 0.5), @round(cy - sub_h * 0.5), sub_w, sub_h };
            item.i.uv = .{
                scene.number(sub.rect[0]),
                scene.number(sub.rect[1]),
                scene.number(sub.rect[0] + sub.rect[2]),
                scene.number(sub.rect[1] + sub.rect[3]),
            };
            item.area = itemBounds(item.i.rect, 2);
        }
        const base = item.i.color;
        const tinted = theme.mix(base, accent, 0.28);
        item.i.color = .{ tinted[0], tinted[1], tinted[2], base[3] * std.math.clamp(0.26 + p * 0.95, 0.26, 0.88) };
    } else {
        const tail = std.math.clamp((p - lock_p) / @max(0.05, 1.0 - lock_p), 0.0, 1.0);
        const gleam = (1.0 - tail) * (1.0 - tail) * 0.22;
        const base = item.i.color;
        const settled = theme.mix(base, accent, gleam);
        item.i.color = .{ settled[0], settled[1], settled[2], base[3] * (0.90 + 0.10 * tail) };
    }
}

fn appendBlurTaps(
    c: *UiContext,
    original: anytype,
    sample: Sample,
    font_px: f32,
) !void {
    const p = sample.progress;
    const inv = 1.0 - p;
    const blur_k = inv * inv;
    const sigma = blur_k * std.math.clamp(font_px * 0.24, 2.2, 5.2) * c.scale;
    const total_alpha = std.math.clamp(1.0 - inv * inv * inv, 0.0, 1.0);
    if (sigma < 0.35 * c.scale or total_alpha <= 0.005) {
        var settled = original;
        settled.i.color[3] *= total_alpha;
        if (settled.i.color[3] > 0.004) try c.scene.items.append(c.scene.a, settled);
        return;
    }

    const ring_frac = std.math.clamp(sigma / (2.4 * c.scale), 0.0, 1.0);
    const w_center = 1.0 - 0.72 * ring_frac;
    const density_boost: f32 = 1.0 + 0.14 * smoothstep(0.25, 0.85, total_alpha);
    const w_cardinal = 0.112 * ring_frac * density_boost;
    const w_diag = 0.068 * ring_frac * density_boost;
    const d1 = sigma * 0.72;
    const d2 = sigma * 0.94;
    const spread = 1.0 + 0.03 * blur_k;
    const orig_r = original.i.rect;
    const dw = orig_r[2] * (spread - 1.0);
    const dh = orig_r[3] * (spread - 1.0);

    const offsets = [_][3]f32{
        .{ -d2, -d2, w_diag },
        .{ d2, -d2, w_diag },
        .{ -d2, d2, w_diag },
        .{ d2, d2, w_diag },
        .{ -d1, 0, w_cardinal },
        .{ d1, 0, w_cardinal },
        .{ 0, -d1, w_cardinal },
        .{ 0, d1, w_cardinal },
        .{ 0, 0, w_center },
    };

    for (offsets, 0..) |tap, ti| {
        const a = original.i.color[3] * total_alpha * tap[2];
        if (a <= 0.004) continue;
        var q = original;
        if (ti < 8) {
            q.i.rect = .{ orig_r[0] + tap[0] - dw * 0.5, orig_r[1] + tap[1] - dh * 0.5, orig_r[2] + dw, orig_r[3] + dh };
        } else {
            q.i.rect = orig_r;
        }
        q.i.color[3] = a;
        q.area = itemBounds(q.i.rect, 2);
        try c.scene.items.append(c.scene.a, q);
    }
}

fn sampleMaskAvg(pixels: []const u8, atlas_w: u32, atlas_h: u32, x0: u32, y0: u32, x1: u32, y1: u32) f32 {
    if (x1 <= x0 or y1 <= y0 or atlas_w == 0 or atlas_h == 0) return 0;
    const cx0 = @min(x0, atlas_w);
    const cx1 = @min(x1, atlas_w);
    const cy0 = @min(y0, atlas_h);
    const cy1 = @min(y1, atlas_h);
    if (cx1 <= cx0 or cy1 <= cy0) return 0;
    var sum: u64 = 0;
    var count: u64 = 0;
    var y = cy0;
    while (y < cy1) : (y += 1) {
        const row = @as(usize, y) * @as(usize, atlas_w);
        if (row + cx1 > pixels.len) break;
        for (pixels[row + cx0 .. row + cx1]) |v| {
            sum += v;
            count += 1;
        }
    }
    if (count == 0) return 0;
    return @as(f32, @floatFromInt(sum)) / (@as(f32, @floatFromInt(count)) * 255.0);
}

fn appendPixelTrail(
    c: *UiContext,
    original: anytype,
    sample: Sample,
) !void {
    const p = sample.progress;
    const orig_r = original.i.rect;
    const real_alpha = smoothstep(0.38, 0.82, p);
    const mosaic_weight = 1.0 - smoothstep(0.42, 0.84, p);

    if (mosaic_weight > 0.02 and orig_r[2] >= 1.0 and orig_r[3] >= 1.0) {
        const is_mask = original.i.params[0] == 2;
        const mask = &c.text.mask;
        const has_bitmap = is_mask and mask.pixels.len >= @as(usize, mask.width) * @as(usize, mask.height) and mask.width > 0 and mask.height > 0;
        const cell_px: f32 = if (p < 0.44) 3.1 * c.scale else 1.85 * c.scale;
        const cols: usize = @intFromFloat(std.math.clamp(@round(orig_r[2] / @max(1.0, cell_px)), 2.0, 9.0));
        const rows: usize = @intFromFloat(std.math.clamp(@round(orig_r[3] / @max(1.0, cell_px)), 2.0, 11.0));
        const uv = original.i.uv;
        const mu0: f32 = std.math.clamp(uv[0], 0, scene.number(mask.width));
        const mv0: f32 = std.math.clamp(uv[1], 0, scene.number(mask.height));
        const uw: f32 = @max(1.0, std.math.clamp(uv[2], mu0, scene.number(mask.width)) - mu0);
        const vh: f32 = @max(1.0, std.math.clamp(uv[3], mv0, scene.number(mask.height)) - mv0);
        const leading_gleam = (1.0 - smoothstep(0.0, 0.30, p)) * 0.24;
        const base_ink = theme.mix(original.i.color, c.palette.accent, leading_gleam);
        const lead_in = smoothstep(0.0, 0.14, p);

        for (0..rows) |ry| {
            const fy0 = @as(f32, @floatFromInt(ry)) / @as(f32, @floatFromInt(rows));
            const fy1 = @as(f32, @floatFromInt(ry + 1)) / @as(f32, @floatFromInt(rows));
            const sy0: u32 = @intFromFloat(@floor(mv0 + vh * fy0));
            const sy1: u32 = @max(sy0 + 1, @as(u32, @intFromFloat(@ceil(mv0 + vh * fy1))));
            const py0 = @floor(orig_r[1] + orig_r[3] * fy0);
            const py1 = @ceil(orig_r[1] + orig_r[3] * fy1);
            for (0..cols) |rx| {
                const fx0 = @as(f32, @floatFromInt(rx)) / @as(f32, @floatFromInt(cols));
                const fx1 = @as(f32, @floatFromInt(rx + 1)) / @as(f32, @floatFromInt(cols));
                const cov: f32 = if (has_bitmap) blk: {
                    const sx0: u32 = @intFromFloat(@floor(mu0 + uw * fx0));
                    const sx1: u32 = @max(sx0 + 1, @as(u32, @intFromFloat(@ceil(mu0 + uw * fx1))));
                    break :blk sampleMaskAvg(mask.pixels, mask.width, mask.height, sx0, sy0, sx1, sy1);
                } else 0.55;
                if (cov <= 0.14) continue;
                const px0 = @floor(orig_r[0] + orig_r[2] * fx0);
                const px1 = @ceil(orig_r[0] + orig_r[2] * fx1);
                const bw = @max(1.0, px1 - px0);
                const bh = @max(1.0, py1 - py0);
                const alpha = original.i.color[3] * lead_in * mosaic_weight * std.math.clamp(cov * 1.45, 0.25, 1.0);
                if (alpha <= 0.01) continue;
                // Emit a crisp, zero-radius pixel block directly matching the glyph's clip.
                var blk_item = original;
                blk_item.classes = 2;
                blk_item.i.params = .{ 0, 0, 0, 1 };
                blk_item.i.radii = @splat(0);
                blk_item.i.inner = @splat(0);
                blk_item.i.uv = @splat(0);
                blk_item.i.rect = .{ px0, py0, bw, bh };
                blk_item.i.color = .{ base_ink[0], base_ink[1], base_ink[2], alpha };
                blk_item.area = itemBounds(blk_item.i.rect, 1);
                try c.scene.items.append(c.scene.a, blk_item);
            }
        }
    }

    if (real_alpha > 0.01) {
        var sharp = original;
        sharp.i.color[3] *= real_alpha;
        try c.scene.items.append(c.scene.a, sharp);
    }
}

pub const GlyphInfo = struct {
    sample: Sample,
    byte_offset: usize,
};

/// Apply the chosen transition effect to the contiguous range of emitted glyph quads
/// `c.scene.items.items[first_glyph..]`. `infos.len` must match the emitted quad count.
pub fn applyGlyphsReveal(
    c: *UiContext,
    first_glyph: usize,
    infos: []const GlyphInfo,
    effect: Effect,
    spec: text_mod.FontSpec,
    font_px: f32,
) !void {
    const items = c.scene.items.items[first_glyph..];
    if (items.len == 0 or infos.len != items.len) return;

    var any_unsettled = false;
    for (infos) |info| {
        if (!info.sample.settled) {
            any_unsettled = true;
            break;
        }
    }
    if (!any_unsettled) return;

    switch (effect) {
        .rise => {
            for (items, infos) |*item, info| {
                if (info.sample.settled) continue;
                item.i.color[3] *= info.sample.alpha;
                const dy = info.sample.dy * c.scale;
                item.i.rect[1] += dy;
                item.area.top += @intFromFloat(@floor(dy));
                item.area.bottom += @intFromFloat(@ceil(dy));
            }
        },
        .soft_edge => {
            for (items, infos) |*item, info| {
                if (info.sample.settled) continue;
                const lag = info.sample.unit_pos * 0.28;
                const local_p = std.math.clamp((info.sample.progress - lag) / (1.0 - 0.28), 0.0, 1.0);
                const ease = local_p * local_p * (3.0 - 2.0 * local_p);
                const base = item.i.color;
                const soft = theme.mix(base, c.palette.text_muted, (1.0 - ease) * 0.20);
                item.i.color = .{ soft[0], soft[1], soft[2], base[3] * ease };
            }
        },
        .decode => {
            for (items, infos) |*item, info| {
                if (info.sample.settled) continue;
                try applyDecodeGlyph(c, item, info.sample, info.byte_offset, spec, font_px);
            }
        },
        .blur_in => {
            const snapshot = try c.temp().dupe(@TypeOf(items[0]), items);
            c.scene.items.shrinkRetainingCapacity(first_glyph);
            for (snapshot, infos) |orig, info| {
                if (info.sample.settled) {
                    try c.scene.items.append(c.scene.a, orig);
                } else {
                    try appendBlurTaps(c, orig, info.sample, font_px);
                }
            }
        },
        .pixel_trail => {
            const snapshot = try c.temp().dupe(@TypeOf(items[0]), items);
            c.scene.items.shrinkRetainingCapacity(first_glyph);
            for (snapshot, infos) |orig, info| {
                if (info.sample.settled) {
                    try c.scene.items.append(c.scene.a, orig);
                } else {
                    try appendPixelTrail(c, orig, info.sample);
                }
            }
        },
    }
}

/// Apply transition reveal to a `text.Layout` immediately after `layout.emitGlyphs(...)`.
/// Used for tool output streaming (`inspect`) and Settings live preview.
pub fn applyLayoutReveal(
    c: *UiContext,
    layout: *const text_mod.Layout,
    first_glyph: usize,
    track: *const RevealTrack,
    effect: Effect,
    spec: text_mod.FontSpec,
    font_px: f32,
) !void {
    const count = c.scene.items.items.len - first_glyph;
    if (count == 0 or track.len == 0) return;

    var infos = try c.temp().alloc(GlyphInfo, count);
    var gi: usize = 0;
    for (layout.lines.items) |line| {
        for (layout.cells.items[line.first..line.end]) |cell| {
            if (cell.g.rect[2] == 0 or cell.g.rect[3] == 0) continue;
            if (gi >= count) break;
            infos[gi] = .{
                .sample = track.sampleAt(c.now, cell.start),
                .byte_offset = cell.start,
            };
            gi += 1;
        }
        if (line.dots) |g| {
            if (g.rect[2] != 0 and g.rect[3] != 0 and gi < count) {
                const tail_off = if (line.end > line.first) layout.cells.items[line.end - 1].start else 0;
                infos[gi] = .{
                    .sample = track.sampleAt(c.now, tail_off),
                    .byte_offset = tail_off,
                };
                gi += 1;
            }
        }
    }
    if (gi == count) {
        try applyGlyphsReveal(c, first_glyph, infos, effect, spec, font_px);
    }
}

/// Apply matching reveal fade/pose to inline decorations (code capsules, underlines, file icons).
pub fn applyDecorationReveal(
    c: *UiContext,
    first_item: usize,
    first_clip: usize,
    sample: Sample,
    effect: Effect,
) void {
    if (sample.settled) return;
    const dy: f32 = if (effect == .rise) sample.dy * c.scale else 0.0;
    c.scene.applyPoseAndOpacity(first_item, first_clip, 0, dy, 1, 1, 0, 0, sample.alpha);
}

/// Apply a crisp Rise reveal to a short newly-generated title or status range.
pub fn applyRiseToRange(
    c: *UiContext,
    first_item: usize,
    first_clip: usize,
    progress: f32,
) void {
    const p = std.math.clamp(progress, 0.0, 1.0);
    if (p >= 1.0) return;
    const inv = 1.0 - p;
    const rem = inv * inv * inv;
    c.scene.applyPoseAndOpacity(first_item, first_clip, 0, 5.0 * rem * c.scale, 1, 1, 0, 0, 1.0 - rem);
}

// ── The Wait: Waiting Figure (1.5x line height square where answer begins) ─

pub fn waitFigureSide(font_px: f32) f32 {
    const line_h = font_px * 1.64;
    return std.math.clamp(@round(line_h * 1.5), 28.0, 56.0);
}

/// Paints a bespoke geometric waiting figure inside `square` (sized 1.5x line height
/// when waiting where the answer starts, or compact inside inline wait slots).
/// Adapts subtly to the active streaming effect, dark/light theme, and reduced motion.
pub fn paintWaitFigure(c: *UiContext, square: Rect, effect: Effect, active: bool, opacity: f32) !void {
    if (opacity <= 0.01 or square.w < 4 or square.h < 4 or square.intersect(c.layer.clip).isEmpty()) return;
    const moving = active and !c.paused() and !c.scheduler.reduce_motion and !c.instant_transition;
    if (moving) c.animateAmbient();
    const t: f64 = if (!moving) 0.0 else if (c.layer.motion_layer == .overlay) c.now else c.workbench_time;

    const side = @min(square.w, square.h);
    const ox = square.x + (square.w - side) * 0.5;
    const oy = square.y + (square.h - side) * 0.5;
    const pal = c.palette;
    const primary = theme.mix(pal.text, pal.accent, if (pal.dark) 0.62 else 0.58);
    const secondary = theme.mix(pal.text_muted, pal.accent2, 0.45);

    const pad = side * 0.16;
    const inner = @max(4.0, side - pad * 2.0);
    const step = inner / 3.0;
    const base_dot = @max(1.8, step * 0.46);

    for (0..3) |ry| {
        for (0..3) |rx| {
            const fx: f32 = @floatFromInt(rx);
            const fy: f32 = @floatFromInt(ry);
            const cx = ox + pad + (fx + 0.5) * step;
            const cy = oy + pad + (fy + 0.5) * step;

            if (!moving) {
                const dist = @abs(fx - 1.0) + @abs(fy - 1.0);
                const base_a: f32 = if (dist == 0) 0.82 else if (dist == 1) 0.44 else 0.22;
                const static_a = base_a * opacity;
                const d = base_dot * (if (dist == 0) @as(f32, 1.05) else 0.86);
                const r = if (effect == .pixel_trail) @as(f32, 0) else d * 0.5;
                try c.box(rect(cx - d * 0.5, cy - d * 0.5, d, d), r, theme.withAlpha(primary, static_a));
                continue;
            }

            switch (effect) {
                .pixel_trail => {
                    // Crisp 0-radius pixel matrix with stepped diagonal ripple.
                    const phase: f32 = @floatCast(@mod(t * 2.6 - (fx * 0.24 + fy * 0.30), 1.0));
                    const quant = @floor(phase * 4.0) / 4.0;
                    const energy = 0.5 + 0.5 * @cos(quant * 2.0 * std.math.pi);
                    const d = base_dot * (0.72 + 0.44 * energy);
                    const col = theme.mix(secondary, primary, energy);
                    try c.box(rect(@round(cx - d * 0.5), @round(cy - d * 0.5), @max(2.0, @round(d)), @max(2.0, @round(d))), 0, theme.withAlpha(col, (0.20 + 0.78 * energy) * opacity));
                },
                .decode => {
                    // Clean horizontal carrier bars modulating gently in length & luminance.
                    const wave: f32 = @floatCast(0.5 + 0.5 * @sin(t * 3.8 + fx * 1.15 + fy * 1.85));
                    const quant = @floor(wave * 3.5) / 3.5;
                    const bw = base_dot * (0.68 + 0.78 * quant);
                    const bh = @max(1.8, base_dot * 0.62);
                    const col = theme.mix(secondary, primary, quant);
                    try c.box(rect(cx - bw * 0.5, cy - bh * 0.5, bw, bh), 1.0, theme.withAlpha(col, (0.22 + 0.74 * quant) * opacity));
                },
                .soft_edge => {
                    // Smooth left-to-right feathered opacity sweep across columns.
                    const wave: f32 = @floatCast(0.5 + 0.5 * @cos(t * 2.8 - fx * 0.95 - fy * 0.22));
                    const smooth = wave * wave * (3.0 - 2.0 * wave);
                    const bw = base_dot * 1.02;
                    const bh = base_dot * 0.88;
                    const col = theme.mix(pal.text_muted, primary, smooth);
                    try c.box(rect(cx - bw * 0.5, cy - bh * 0.5, bw, bh), bh * 0.5, theme.withAlpha(col, (0.14 + 0.82 * smooth) * opacity));
                },
                .rise => {
                    // Delicate rising ink droplets floating along a staggered harmonic wave.
                    const phase: f32 = @floatCast(t * 3.0 - fx * 0.65 - fy * 0.45);
                    const wave = 0.5 + 0.5 * @sin(phase);
                    const lift = (wave - 0.5) * step * 0.42;
                    const d = base_dot * (0.76 + 0.28 * wave);
                    const col = theme.mix(secondary, primary, wave);
                    try c.box(rect(cx - d * 0.5, cy - d * 0.5 - lift, d, d), d * 0.5, theme.withAlpha(col, (0.22 + 0.74 * wave) * opacity));
                },
                .blur_in => {
                    // Soft optical ink droplets with subtle breathing halo bloom.
                    const wave: f32 = @floatCast(0.5 + 0.5 * @sin(t * 2.7 - (fx * 0.72 + fy * 0.88)));
                    const soft = wave * wave * (3.0 - 2.0 * wave);
                    const halo = base_dot * (1.28 + 0.46 * (1.0 - soft));
                    const core = base_dot * (0.72 + 0.38 * soft);
                    const col = theme.mix(secondary, primary, soft);
                    try c.box(rect(cx - halo * 0.5, cy - halo * 0.5, halo, halo), halo * 0.5, theme.withAlpha(col, (0.08 + 0.14 * soft) * opacity));
                    try c.box(rect(cx - core * 0.5, cy - core * 0.5, core, core), core * 0.5, theme.withAlpha(col, (0.26 + 0.70 * soft) * opacity));
                },
            }
        }
    }
}

// ── Unit Tests ──────────────────────────────────────────────────────────────

test "stream boundaries hold partial syntax, stream open code fences live, and guard numbers/URLs in phrase mode" {
    const prefix = "前文\n\n";
    // Incomplete inline/table/opening-fence syntax is held.
    for ([_][]const u8{
        "[read](file:///C:/a",
        "| A | B |\n| :-- | -",
        "| A | B |",
        "\x60\x60\x60zi",
        "优化了**",
        "\x60partial",
        "[unfinished",
        "\xe4\xb8",
    }, 0..) |tail, i| {
        const src = try std.mem.concat(std.testing.allocator, u8, &.{ prefix, tail });
        defer std.testing.allocator.free(src);
        const expected = prefix.len + (if (i == 4) "优化了".len else @as(usize, 0));
        try std.testing.expectEqual(expected, safeMarkdownStreamEnd(src, true));
        try std.testing.expectEqual(src.len, safeMarkdownStreamEnd(src, false));
    }

    // Open non-mermaid code fence streams live once opening header newline arrives,
    // while holding only a partial closing-fence prefix like "``".
    const open_code = "前文\n\n\x60\x60\x60zig\nconst x = 1;\n";
    try std.testing.expectEqual(open_code.len, safeMarkdownStreamEnd(open_code, true));
    const partial_close = open_code ++ "\x60\x60";
    try std.testing.expectEqual(open_code.len, safeMarkdownStreamEnd(partial_close, true));
    const closed_code = open_code ++ "\x60\x60\x60\n";
    try std.testing.expectEqual(closed_code.len, safeMarkdownStreamEnd(closed_code, true));

    // Phrase mode NEVER splits inside 3.14, 1,000, a.b, or URLs.
    const tricky = "Pi is 3.14 and 1,000 items live at https://a.b/c.zig, right? Next.";
    const p1 = advancePlainPhrase(tricky, 0, true);
    try std.testing.expectEqualStrings("Pi is 3.14 and 1,000 items live at https://a.b/c.zig, ", tricky[0..p1.end]);
    const p2 = advancePlainPhrase(tricky, p1.end, true);
    try std.testing.expectEqualStrings("right? ", tricky[p1.end..p2.end]);
    // Incomplete trailing sentence is held while streaming, released once finished.
    const p3_live = advancePlainPhrase(tricky, p2.end, true);
    try std.testing.expect(p3_live.held_phrase and p3_live.end == p2.end);
    const p3_done = advancePlainPhrase(tricky, p2.end, false);
    try std.testing.expectEqual(tricky.len, p3_done.end);

    // Code context always resolves to letter unit regardless of phrase setting.
    const cfg = Config{ .effect = .blur_in, .unit = .phrase, .smart_context = true };
    try std.testing.expectEqual(Unit.letter, cfg.resolveUnit(.code, 100));
    try std.testing.expectEqual(Effect.decode, cfg.resolveEffect(.code));
    try std.testing.expectEqual(Effect.rise, cfg.resolveEffect(.title));
}

test "adaptive buffer pacer seeds history, glides smoothly, never overflows reveal track, and snaps after stall" {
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
        try std.testing.expect(live.reveal.len <= RevealTrack.max_marks);
        previous = live.shown;
    }
    try std.testing.expectEqual(text.len, live.shown);
    try std.testing.expect(live.active(at));
    live.step(at + 0.361, text, 1, false, false, false);
    try std.testing.expect(!live.active(at + 0.361) and live.reveal.len == 0);

    // High-frequency 500 Hz appends never overflow RevealTrack.
    var track: RevealTrack = .{ .duration = 0.55 };
    for (0..500) |i| track.append(i, i + 1, @as(f64, @floatFromInt(i)) * 0.002);
    try std.testing.expect(track.len > 0 and track.len <= RevealTrack.max_marks);
    const young = track.sampleAt(1.0, 499);
    try std.testing.expect(!young.settled and young.alpha < 0.2);
    track.prune(1.60);
    try std.testing.expect(!track.active(1.60));
}
