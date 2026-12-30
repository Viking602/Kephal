//! Feature extraction and integer parsing for Dubias (`lmfpd`).
//! Port of `sdk/go/features.go` (MIT License, Ikaleio/dubias).
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const value_min: i32 = 1;
pub const value_max: i32 = 355;
pub const dimension: usize = @intCast(value_max - value_min + 1);
pub const alpha: f64 = 0.5;

pub const MeanScale = struct {
    mean: []const f64,
    scale: []const f64,
};

pub const PositionalHead = struct {
    params: []const MeanScale,
    weights: []const []const f64,
    bias: []const f64,
};

pub fn dot(a: []const f64, b: []const f64) f64 {
    var s: f64 = 0.0;
    for (a, b) |x, y| {
        s += x * y;
    }
    return s;
}

pub fn mean(a: []const f64) f64 {
    var s: f64 = 0.0;
    for (a) |x| s += x;
    return s / @as(f64, @floatFromInt(a.len));
}

pub fn isDigit(c: u8) bool {
    return c >= '0' and c <= '9';
}

/// Reads an ASCII digit run. Returns null when outside 1..355.
pub fn numberValue(digits_in: []const u8) ?i32 {
    const digits = std.mem.trimStart(u8, digits_in, "0");
    if (digits.len == 0 or digits.len > 3) return null;
    const v = std.fmt.parseInt(i32, digits, 10) catch return null;
    if (v < value_min or v > value_max) return null;
    return v;
}

/// Unicode General Category Letter (Lu | Ll | Lt | Lm | Lo) test covering
/// Latin, Greek, Cyrillic, Semitic, Indic, CJK, Kana, Hangul, and Fullwidth/Halfwidth letters
/// while excluding digits (including fullwidth and Arabic-Indic numerals) and punctuation.
pub fn isUnicodeLetter(cp: u21) bool {
    if (cp < 0x80) {
        return (cp >= 'A' and cp <= 'Z') or (cp >= 'a' and cp <= 'z');
    }
    return switch (cp) {
        // Latin-1 Supplement letters (excluding × 0xD7 and ÷ 0xF7)
        0x00AA, 0x00B5, 0x00BA, 0x00C0...0x00D6, 0x00D8...0x00F6, 0x00F8...0x00FF => true,
        // Latin Extended-A/B, IPA, Spacing Modifier Letters
        0x0100...0x02C1, 0x02C6...0x02D1, 0x02E0...0x02E4, 0x02EC, 0x02EE => true,
        // Greek & Coptic
        0x0370...0x0374, 0x0376...0x0377, 0x037A...0x037D, 0x037F, 0x0386, 0x0388...0x038A, 0x038C, 0x038E...0x03A1, 0x03A3...0x03F5, 0x03F7...0x03FF => true,
        // Cyrillic & Cyrillic Supplement
        0x0400...0x0481, 0x048A...0x052F => true,
        // Armenian
        0x0531...0x0556, 0x0559, 0x0560...0x0588 => true,
        // Hebrew
        0x05D0...0x05EA, 0x05EF...0x05F2 => true,
        // Arabic letters (explicitly excluding Arabic-Indic digits 0x0660..0x0669 and Extended 0x06F0..0x06F9)
        0x0620...0x064A, 0x066E...0x066F, 0x0671...0x06D3, 0x06D5, 0x06E5...0x06E6, 0x06EE...0x06EF, 0x06FA...0x06FC, 0x06FF => true,
        // Syriac, Arabic Supplement, Thaana, NKo, Samaritan, Mandaic, Arabic Extended
        0x0710, 0x0712...0x072F, 0x074D...0x07A5, 0x07B1, 0x07CA...0x07EA, 0x07F4...0x07F5, 0x07FA => true,
        0x0800...0x0815, 0x081A, 0x0824, 0x0828, 0x0840...0x0858, 0x0860...0x086A, 0x0870...0x0887, 0x0889...0x088E, 0x08A0...0x08C9 => true,
        // Devanagari .. Malayalam (letters, skipping digits)
        0x0904...0x0939, 0x093D, 0x0950, 0x0958...0x0961, 0x0971...0x0980 => true,
        0x0985...0x098C, 0x098F...0x0990, 0x0993...0x09A8, 0x09AA...0x09B0, 0x09B2, 0x09B6...0x09B9, 0x09BD, 0x09CE, 0x09DC...0x09DD, 0x09DF...0x09E1, 0x09F0...0x09F1 => true,
        // Thai, Lao, Tibetan, Myanmar, Georgian, Hangul Jamo, Ethiopic, Cherokee
        0x0E01...0x0E30, 0x0E32...0x0E33, 0x0E40...0x0E46 => true,
        0x0E81...0x0E82, 0x0E84, 0x0E86...0x0E8A, 0x0E8C...0x0EA3, 0x0EA5, 0x0EA7...0x0EB0, 0x0EB2...0x0EB3, 0x0EBD, 0x0EC0...0x0EC4, 0x0EC6, 0x0EDC...0x0EDF => true,
        0x0F00, 0x0F40...0x0F47, 0x0F49...0x0F6C, 0x0F88...0x0F8C => true,
        0x1000...0x102A, 0x103F, 0x1050...0x1055, 0x105A...0x105D, 0x1061, 0x1065...0x1066, 0x106E...0x1070, 0x1075...0x1081, 0x108E => true,
        0x10A0...0x10C5, 0x10C7, 0x10CD, 0x10D0...0x10FA, 0x10FC...0x1248, 0x124A...0x124D, 0x1250...0x1256, 0x1258, 0x125A...0x125D, 0x1260...0x1288 => true,
        // Latin Extended Additional, Greek Extended
        0x1D00...0x1DBF, 0x1E00...0x1F15, 0x1F18...0x1F1D, 0x1F20...0x1F45, 0x1F48...0x1F4D, 0x1F50...0x1F57, 0x1F59, 0x1F5B, 0x1F5D, 0x1F5F...0x1F7D, 0x1F80...0x1FB4, 0x1FB6...0x1FBC, 0x1FBE, 0x1FC2...0x1FC4, 0x1FC6...0x1FCC, 0x1FD0...0x1FD3, 0x1FD6...0x1FDB, 0x1FE0...0x1FEC, 0x1FF2...0x1FF4, 0x1FF6...0x1FFC => true,
        // Letterlike symbols / Roman / Superscripts
        0x2071, 0x207F, 0x2090...0x209C, 0x2102, 0x2107, 0x210A...0x2113, 0x2115, 0x2119...0x211D, 0x2124, 0x2126, 0x2128, 0x212A...0x212D, 0x212F...0x2139, 0x213C...0x213F, 0x2145...0x2149, 0x214E, 0x2183...0x2184 => true,
        // Hiragana, Katakana, Bopomofo, Hangul Compat Jamo, Kanbun, CJK Extensions & Unified Ideographs
        0x3005...0x3006, 0x3031...0x3035, 0x303B...0x303C => true,
        0x3041...0x3096, 0x309D...0x309F, 0x30A1...0x30FA, 0x30FC...0x30FF => true,
        0x3105...0x312F, 0x3131...0x318E, 0x31A0...0x31BF, 0x31F0...0x31FF => true,
        0x3400...0x4DBF, 0x4E00...0x9FFF => true,
        // Yi, Lisu, Vai, Cyrillic Ext-B, Hangul Syllables, CJK Compatibility Ideographs
        0xA000...0xA48C, 0xA4D0...0xA4FD, 0xA500...0xA60C, 0xA640...0xA66E, 0xA67F...0xA69D => true,
        0xAC00...0xD7A3, 0xF900...0xFA6D, 0xFA70...0xFAD9 => true,
        // Presentation Forms, Fullwidth Latin letters, Halfwidth Katakana & Hangul
        0xFB00...0xFB06, 0xFB13...0xFB17, 0xFB1D, 0xFB1F...0xFB28, 0xFB2A...0xFB36, 0xFB38...0xFB3C, 0xFB3E, 0xFB40...0xFB41, 0xFB43...0xFB44, 0xFB46...0xFBB1, 0xFBD3...0xFD3D, 0xFD50...0xFD8F, 0xFD92...0xFDC7, 0xFDF0...0xFDFB, 0xFE70...0xFE74, 0xFE76...0xFEFC => true,
        0xFF21...0xFF3A, 0xFF41...0xFF5A, 0xFF66...0xFFBE, 0xFFC2...0xFFC7, 0xFFCA...0xFFCF, 0xFFD2...0xFFD7, 0xFFDA...0xFFDC => true,
        // CJK Unified Ideographs Extensions B-I
        0x20000...0x2A6DF, 0x2A700...0x2B739, 0x2B740...0x2B81D, 0x2B820...0x2CEA1, 0x2CEB0...0x2EBE0, 0x2EBF0...0x2EE5D, 0x30000...0x323AF => true,
        else => false,
    };
}

pub fn hasLetter(s: []const u8) bool {
    var i: usize = 0;
    while (i < s.len) {
        const b = s[i];
        if (b < 0x80) {
            if ((b >= 'A' and b <= 'Z') or (b >= 'a' and b <= 'z')) return true;
            i += 1;
            continue;
        }
        const len = std.unicode.utf8ByteSequenceLength(b) catch {
            i += 1;
            continue;
        };
        if (i + len > s.len) break;
        const cp = std.unicode.utf8Decode(s[i .. i + len]) catch {
            i += 1;
            continue;
        };
        if (isUnicodeLetter(cp)) return true;
        i += len;
    }
    return false;
}

/// Indexes into an append-only answer. A partial digit sequence is counted
/// only when a delimiter arrives or the final answer is accepted.
pub const NumberScanner = struct {
    cursor: usize = 0,
    pending: ?usize = null,
    previous_end: usize = 0,
    first: usize = 0,
    count: usize = 0,
    best_start: usize = 0,
    best_end: usize = 0,
    best_count: usize = 0,

    pub const Run = struct {
        text: []const u8,
        len: usize,

        pub fn valuesAlloc(run: Run, a: Allocator, limit: usize) ![]i32 {
            const out = try a.alloc(i32, @min(run.len, limit));
            var n: usize = 0;
            var i: usize = 0;
            while (i < run.text.len and n < out.len) {
                if (!isDigit(run.text[i])) {
                    i += 1;
                    continue;
                }
                const start = i;
                while (i < run.text.len and isDigit(run.text[i])) : (i += 1) {}
                if (numberValue(run.text[start..i])) |v| {
                    out[n] = v;
                    n += 1;
                }
            }
            std.debug.assert(n == out.len);
            return out;
        }
    };

    fn finishNumber(self: *NumberScanner, text: []const u8) void {
        const start = self.pending orelse return;
        self.pending = null;
        if (self.count > 0 and hasLetter(text[self.previous_end..start])) self.count = 0;
        self.previous_end = self.cursor;
        if (numberValue(text[start..self.cursor]) == null) return;
        if (self.count == 0) self.first = start;
        self.count += 1;
        if (self.count > self.best_count) {
            self.best_start = self.first;
            self.best_end = self.cursor;
            self.best_count = self.count;
        }
    }

    pub fn scan(self: *NumberScanner, text: []const u8, final: bool) Run {
        // A final response can replace the streamed text.
        if (final) self.* = .{};
        while (self.cursor < text.len) : (self.cursor += 1) {
            if (isDigit(text[self.cursor])) {
                if (self.pending == null) self.pending = self.cursor;
            } else self.finishNumber(text);
        }
        if (final) self.finishNumber(text);
        return .{ .text = text[self.best_start..self.best_end], .len = self.best_count };
    }
};

/// Return the first longest run of numbers in 1..355. Letters separate runs.
pub fn parseNumbersAlloc(a: Allocator, text: []const u8) ![]i32 {
    var scanner: NumberScanner = .{};
    const run = scanner.scan(text, true);
    return run.valuesAlloc(a, run.len);
}

test "streaming and final number runs agree across byte splits, ties and replaced answers" {
    const t = std.testing;
    var scanner: NumberScanner = .{};
    const text = "0001, 2, 900, 3中文40 50 60 note: 5 12 7 355";
    for (0..text.len + 1) |end| {
        var cutoff = end;
        while (cutoff > 0 and isDigit(text[cutoff - 1])) cutoff -= 1;
        const whole = try parseNumbersAlloc(t.allocator, text[0..cutoff]);
        defer t.allocator.free(whole);
        const run = scanner.scan(text[0..end], false);
        const partial = try run.valuesAlloc(t.allocator, run.len);
        defer t.allocator.free(partial);
        try t.expectEqualSlices(i32, whole, partial);
    }
    const tie = try scanner.scan(text, false).valuesAlloc(t.allocator, 3);
    defer t.allocator.free(tie);
    try t.expectEqualSlices(i32, &.{ 1, 2, 3 }, tie);
    const final = try scanner.scan(text, true).valuesAlloc(t.allocator, 4);
    defer t.allocator.free(final);
    try t.expectEqualSlices(i32, &.{ 5, 12, 7, 355 }, final);
    const replacement = scanner.scan("9", true);
    try t.expectEqual(1, replacement.len);
    try t.expectEqualStrings("9", replacement.text);
}

/// Counts `-?[0-9]+` matches below 1 or above 355.
pub fn rawOutOfRange(text: []const u8) usize {
    var count: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const negative = text[i] == '-' and i + 1 < text.len and isDigit(text[i + 1]);
        if (!negative and !isDigit(text[i])) {
            i += 1;
            continue;
        }
        if (negative) i += 1;
        const start = i;
        while (i < text.len and isDigit(text[i])) : (i += 1) {}
        if (negative or numberValue(text[start..i]) == null) {
            count += 1;
        }
    }
    return count;
}

pub fn joinNumbersAlloc(a: Allocator, numbers: []const i32) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var buf: [16]u8 = undefined;
    for (numbers, 0..) |n, idx| {
        if (idx > 0) try out.appendSlice(a, ", ");
        const s = std.fmt.bufPrint(&buf, "{d}", .{n}) catch unreachable;
        try out.appendSlice(a, s);
    }
    return out.toOwnedSlice(a);
}

pub fn minimumNumbers(expected: usize) usize {
    const ceil_val: usize = @intFromFloat(@ceil(@as(f64, @floatFromInt(expected)) * 0.55));
    return @max(@as(usize, 80), ceil_val);
}

pub fn requestedNumbers(numbers: []const i32, expected: usize) []const i32 {
    if (expected > 0 and numbers.len > expected) return numbers[0..expected];
    return numbers;
}

pub fn countNumbers(numbers: []const i32) [dimension]f64 {
    var counts: [dimension]f64 = @splat(0.0);
    for (numbers) |n| {
        counts[@intCast(n - value_min)] += 1.0;
    }
    return counts;
}

pub fn hellingerFeatureAlloc(a: Allocator, counts: *const [dimension]f64) ![]f64 {
    var total: f64 = 0.0;
    for (counts) |v| total += v;
    total += alpha * @as(f64, @floatFromInt(dimension));
    const out = try a.alloc(f64, dimension);
    for (counts, 0..) |v, i| {
        out[i] = @sqrt((v + alpha) / total);
    }
    return out;
}

fn splitIntoFour(values: []const i32) [4][]const i32 {
    const base = values.len / 4;
    const rem = values.len % 4;
    var chunks: [4][]const i32 = undefined;
    var start: usize = 0;
    for (0..4) |i| {
        const size = base + @as(usize, if (i < rem) 1 else 0);
        chunks[i] = values[start .. start + size];
        start += size;
    }
    return chunks;
}

fn appendSqrtShares(a: Allocator, out: *std.ArrayList(f64), bins: []const f64) !void {
    var total: f64 = 0.0;
    for (bins) |v| total += v;
    for (bins) |v| {
        try out.append(a, @sqrt(v / total));
    }
}

pub fn orderedBlockFeatureAlloc(a: Allocator, numbers: []const i32) ![]f64 {
    var out = try std.ArrayList(f64).initCapacity(a, 4 * 16 + 10);
    errdefer out.deinit(a);
    var bins: [16]f64 = undefined;
    for (splitIntoFour(numbers)) |chunk| {
        @memset(&bins, 0.5);
        for (chunk) |v| {
            const idx: usize = @min(@as(usize, 15), @as(usize, @intFromFloat(@floor(@as(f64, @floatFromInt(v - 1)) / 355.0 * 16.0))));
            bins[idx] += 1.0;
        }
        try appendSqrtShares(a, &out, &bins);
    }
    var last: [10]f64 = undefined;
    @memset(&last, 0.5);
    for (numbers) |v| {
        last[@intCast(@mod(v, 10))] += 1.0;
    }
    try appendSqrtShares(a, &out, &last);
    return out.toOwnedSlice(a);
}

const positional_weights = [4]f64{ 0.6, 0.15, 0.125, 0.125 };
const positional_scales = [4]f64{
    @sqrt(positional_weights[0]),
    @sqrt(positional_weights[1]),
    @sqrt(positional_weights[2]),
    @sqrt(positional_weights[3]),
};

const centres: [24]f64 = blk: {
    var c: [24]f64 = undefined;
    for (0..24) |i| {
        c[i] = 1.0 + @as(f64, @floatFromInt(i)) * 354.0 / 23.0;
    }
    break :blk c;
};

const lags = [_]usize{ 1, 2, 3, 5, 8, 13, 21, 34 };

pub fn signI32(v: i32) i32 {
    if (v > 0) return 1;
    if (v < 0) return -1;
    return 0;
}

pub fn absI32(v: i32) i32 {
    return if (v < 0) -v else v;
}

pub fn positionKernelAlloc(a: Allocator, x: []const i32) ![]f64 {
    const n: f64 = @floatFromInt(x.len);
    const out = try a.alloc(f64, 34 * 3);
    @memset(out, 0.0);
    var feats: [34]f64 = undefined;
    for (x, 0..) |value, position| {
        const t = (@as(f64, @floatFromInt(position)) + 0.5) * 2.0 / n - 1.0;
        const t2 = t * t;
        const t3 = std.math.pow(f64, t, 3.0);
        const basis = [3]f64{ t, 0.5 * (3.0 * t2 - 1.0), 0.5 * (5.0 * t3 - 3.0 * t) };
        const v: f64 = @floatFromInt(value);
        for (centres, 0..) |centre, k| {
            const d = (v - centre) / 20.0;
            feats[k] = @exp(-0.5 * (d * d));
        }
        const mod10: usize = @intCast(@mod(value, 10));
        for (0..10) |digit| {
            feats[24 + digit] = if (digit == mod10) 1.0 else 0.0;
        }
        for (feats, 0..) |weight, k| {
            for (basis, 0..) |b, j| {
                out[k * 3 + j] += weight * b / n;
            }
        }
    }
    return out;
}

fn centredTransitions(a: Allocator, out: *std.ArrayList(f64), symbols: []const usize, bins: usize) !void {
    const joint = try a.alloc(f64, bins * bins);
    defer a.free(joint);
    @memset(joint, 0.5);
    const total = @as(f64, @floatFromInt(symbols.len - 1)) + 0.5 * @as(f64, @floatFromInt(bins * bins));
    for (1..symbols.len) |i| {
        joint[symbols[i - 1] * bins + symbols[i]] += 1.0;
    }
    for (joint) |*v| v.* /= total;

    const rows = try a.alloc(f64, bins);
    defer a.free(rows);
    for (0..bins) |r| {
        var s: f64 = 0.0;
        for (joint[r * bins .. r * bins + bins]) |v| s += v;
        rows[r] = s;
    }
    const cols = try a.alloc(f64, bins);
    defer a.free(cols);
    for (0..bins) |col| {
        var s: f64 = 0.0;
        for (0..bins) |r| s += joint[r * bins + col];
        cols[col] = s;
    }
    for (joint, 0..) |v, i| {
        try out.append(a, v - (rows[i / bins] * cols[i % bins]));
    }
}

pub fn sequenceFeaturesAlloc(a: Allocator, x: []const i32) ![]f64 {
    const n = x.len;
    const nf: f64 = @floatFromInt(n);
    const xf = try a.alloc(f64, n);
    defer a.free(xf);
    for (x, 0..) |v, i| xf[i] = @floatFromInt(v);

    const m = mean(xf);
    var variance: f64 = 0.0;
    for (xf) |v| variance += (v - m) * (v - m);
    const sd = @max(@sqrt(variance / nf), 1.0);
    const s = try a.alloc(f64, n);
    defer a.free(s);
    for (xf, 0..) |v, i| s[i] = (v - m) / sd;

    var out = try std.ArrayList(f64).initCapacity(a, lags.len * 6 + 64 + 100 + 5 + 3);
    errdefer out.deinit(a);
    const d_buf = try a.alloc(i32, n);
    defer a.free(d_buf);

    for (lags) |lag| {
        const count = n - lag;
        const cf: f64 = @floatFromInt(count);
        const denom: f64 = @floatFromInt(@max(@as(usize, 1), count));
        const d = d_buf[0..count];
        for (0..count) |i| d[i] = x[i + lag] - x[i];
        var products: f64 = 0.0;
        var absolute: f64 = 0.0;
        var pos_hits: usize = 0;
        var zero_hits: usize = 0;
        var le5_hits: usize = 0;
        var le20_hits: usize = 0;
        for (0..count) |i| {
            products += s[i + lag] * s[i];
            const dv = d[i];
            const adv = absI32(dv);
            absolute += @floatFromInt(adv);
            if (dv > 0) pos_hits += 1;
            if (dv == 0) zero_hits += 1;
            if (adv <= 5) le5_hits += 1;
            if (adv <= 20) le20_hits += 1;
        }
        try out.appendSlice(a, &.{
            products / cf,
            absolute / cf / 355.0,
            @as(f64, @floatFromInt(pos_hits)) / denom,
            @as(f64, @floatFromInt(zero_hits)) / denom,
            @as(f64, @floatFromInt(le5_hits)) / denom,
            @as(f64, @floatFromInt(le20_hits)) / denom,
        });
    }

    const symbols = try a.alloc(usize, n);
    defer a.free(symbols);
    for (x, 0..) |v, i| symbols[i] = @min(@as(usize, 7), @as(usize, @intCast(@divTrunc((v - 1) * 8, 355))));
    try centredTransitions(a, &out, symbols, 8);
    for (x, 0..) |v, i| symbols[i] = @intCast(@mod(v, 10));
    try centredTransitions(a, &out, symbols, 10);

    const diff = d_buf[0 .. n - 1];
    const z_step = try a.alloc(f64, n - 1);
    defer a.free(z_step);
    for (0..n - 1) |i| {
        diff[i] = x[i + 1] - x[i];
        z_step[i] = @abs(s[i + 1] - s[i]);
    }
    var same_sign: usize = 0;
    var same_diff: usize = 0;
    for (0..n - 2) |i| {
        if (signI32(diff[i + 1]) == signI32(diff[i])) same_sign += 1;
        if (diff[i + 1] == diff[i]) same_diff += 1;
    }
    var same_mod10: usize = 0;
    var z_gt1: usize = 0;
    var z_gt2: usize = 0;
    for (0..n - 1) |i| {
        if (@mod(x[i], 10) == @mod(x[i + 1], 10)) same_mod10 += 1;
        if (z_step[i] > 1.0) z_gt1 += 1;
        if (z_step[i] > 2.0) z_gt2 += 1;
    }
    const nm2: f64 = @floatFromInt(@max(@as(usize, 1), n - 2));
    const nm1: f64 = @floatFromInt(@max(@as(usize, 1), n - 1));
    try out.appendSlice(a, &.{
        @as(f64, @floatFromInt(same_sign)) / nm2,
        @as(f64, @floatFromInt(same_diff)) / nm2,
        @as(f64, @floatFromInt(same_mod10)) / nm1,
        @as(f64, @floatFromInt(z_gt1)) / nm1,
        @as(f64, @floatFromInt(z_gt2)) / nm1,
    });

    for (x, 0..) |v, i| symbols[i] = @min(@as(usize, 15), @as(usize, @intCast(@divTrunc((v - 1) * 16, 355))));
    for ([_]usize{ 4, 8, 16 }) |width| {
        var sum: f64 = 0.0;
        const wf: f64 = @floatFromInt(width);
        var i: usize = 0;
        while (i + width <= n) : (i += 1) {
            var seen: u16 = 0;
            for (symbols[i .. i + width]) |b| seen |= (@as(u16, 1) << @intCast(b));
            sum += @as(f64, @floatFromInt(@popCount(seen))) / wf;
        }
        try out.append(a, sum / @as(f64, @floatFromInt(n - width + 1)));
    }
    return out.toOwnedSlice(a);
}

pub fn positionalDecisionAlloc(a: Allocator, numbers: []const i32, head: *const PositionalHead) ![]f64 {
    const counts = countNumbers(numbers);
    const p0 = try hellingerFeatureAlloc(a, &counts);
    defer a.free(p0);
    const p1 = try orderedBlockFeatureAlloc(a, numbers);
    defer a.free(p1);
    const p2 = try positionKernelAlloc(a, numbers);
    defer a.free(p2);
    const p3 = try sequenceFeaturesAlloc(a, numbers);
    defer a.free(p3);
    const parts = [4][]const f64{ p0, p1, p2, p3 };

    var total_size: usize = 0;
    for (parts) |blk| total_size += blk.len;
    var x = try std.ArrayList(f64).initCapacity(a, total_size);
    defer x.deinit(a);

    for (parts, 0..) |blk, j| {
        const p = head.params[j];
        const start = x.items.len;
        var sum_sq: f64 = 0.0;
        for (blk, 0..) |v, i| {
            const scaled = (v - p.mean[i]) / p.scale[i];
            sum_sq += scaled * scaled;
            x.appendAssumeCapacity(scaled);
        }
        const length = @max(@sqrt(sum_sq), 1e-12);
        for (x.items[start..]) |*xv| {
            xv.* = xv.* / length * positional_scales[j];
        }
    }

    const out = try a.alloc(f64, head.weights.len);
    for (head.weights, 0..) |row, k| {
        var s = head.bias[k];
        for (row, 0..) |w, i| s += w * x.items[i];
        out[k] = s;
    }
    return out;
}
