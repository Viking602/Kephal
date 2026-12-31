//! Unified patch reader. Row text and undecorated paths borrow the input, which
//! must outlive the patch. All indices in split rows address the unified array.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Span = struct { start: usize, len: usize };
pub const RowKind = enum { hunk, context, add, del };
pub const FileKind = enum { modified, added, deleted, renamed, copied };
pub const LineRange = struct { start: usize, count: usize };
pub const Hunk = struct { old: LineRange, new: LineRange, section: []const u8 };
pub const UnifiedRow = struct {
    kind: RowKind,
    text: []const u8,
    old_line: ?usize = null,
    new_line: ?usize = null,
    header: ?Hunk = null,
    no_newline: bool = false,
    changes: []const Span = &.{},
};
pub const SplitRow = struct { left: ?usize, right: ?usize };
pub const File = struct {
    old_path: []const u8 = "",
    new_path: []const u8 = "",
    kind: FileKind = .modified,
    binary: bool = false,
    old_mode: []const u8 = "",
    new_mode: []const u8 = "",
    old_oid: []const u8 = "",
    new_oid: []const u8 = "",
    similarity: ?u8 = null,
    unified: Span,
    split: Span,
};
pub const Patch = struct {
    files: []const File,
    unified_rows: []const UnifiedRow,
    split_rows: []const SplitRow,
    arena: std.heap.ArenaAllocator,

    pub fn deinit(self: *Patch) void {
        const a = self.arena.child_allocator;
        a.free(self.unified_rows);
        a.free(self.split_rows);
        self.arena.deinit();
        self.* = undefined;
    }
};

fn prefix(line: []const u8, marker: []const u8) ?[]const u8 {
    return if (std.mem.startsWith(u8, line, marker)) line[marker.len..] else null;
}

fn readRange(text: []const u8, sign: u8) !LineRange {
    if (text.len < 2 or text[0] != sign) return error.InvalidHunk;
    var numbers = std.mem.splitScalar(u8, text[1..], ',');
    const start = std.fmt.parseInt(usize, numbers.next().?, 10) catch return error.InvalidHunk;
    const count = if (numbers.next()) |n| std.fmt.parseInt(usize, n, 10) catch return error.InvalidHunk else 1;
    if (numbers.next() != null or count > std.math.maxInt(usize) - start) return error.InvalidHunk;
    return .{ .start = start, .count = count };
}

fn readHunk(line: []const u8) !Hunk {
    const body = prefix(line, "@@ ") orelse return error.InvalidHunk;
    const end = std.mem.find(u8, body, " @@") orelse return error.InvalidHunk;
    var ranges = std.mem.tokenizeScalar(u8, body[0..end], ' ');
    const old = try readRange(ranges.next() orelse return error.InvalidHunk, '-');
    const new = try readRange(ranges.next() orelse return error.InvalidHunk, '+');
    if (ranges.next() != null) return error.InvalidHunk;
    return .{ .old = old, .new = new, .section = std.mem.trimStart(u8, body[end + 3 ..], " ") };
}

// Git quotes bytes using C escapes and octal UTF-8 bytes. Find the end before
// decoding so spaces and escaped quotes do not split a filename.
fn quotedLen(text: []const u8) !usize {
    var i: usize = 1;
    while (i < text.len) : (i += 1) {
        if (text[i] == '"') return i + 1;
        if (text[i] == '\\') i += 1;
    }
    return error.InvalidPath;
}

fn path(a: Allocator, raw: []const u8, strip_prefix: bool) ![]const u8 {
    var name = raw;
    if (raw.len > 0 and raw[0] == '"') {
        const end = try quotedLen(raw) - 1;
        var decoded: std.ArrayList(u8) = .empty;
        var i: usize = 1;
        while (i < end) : (i += 1) {
            const byte = raw[i];
            if (byte != '\\') {
                try decoded.append(a, byte);
                continue;
            }
            i += 1;
            const value: u8 = switch (raw[i]) {
                '0'...'3' => oct: {
                    if (i + 3 > end) return error.InvalidPath;
                    const n = std.fmt.parseInt(u8, raw[i..][0..3], 8) catch return error.InvalidPath;
                    i += 2;
                    break :oct n;
                },
                'a' => 7,
                'b' => 8,
                'v' => 11,
                'f' => 12,
                'n' => '\n',
                'r' => '\r',
                't' => '\t',
                '"', '\\' => raw[i],
                else => return error.InvalidPath,
            };
            try decoded.append(a, value);
        }
        name = decoded.items;
    }
    if (strip_prefix and name.len >= 2 and (name[0] == 'a' or name[0] == 'b') and name[1] == '/') return name[2..];
    return name;
}

fn separator(raw: []const u8) !usize {
    if (raw.len == 0) return error.InvalidPath;
    if (raw[0] == '"') return quotedLen(raw);
    // An unquoted name may itself contain " b/". Unchanged names, including
    // those in mode-only patches, appear twice with just the prefix changed.
    const mid = raw.len / 2;
    if (mid >= 2 and std.mem.startsWith(u8, raw, "a/") and std.mem.startsWith(u8, raw[mid..], " b/") and
        std.mem.eql(u8, raw[2..mid], raw[mid + 3 ..])) return mid;
    return std.mem.find(u8, raw, " \"") orelse std.mem.find(u8, raw, " b/") orelse
        std.mem.findScalar(u8, raw, ' ') orelse error.InvalidPath;
}

fn gitPaths(a: Allocator, f: *File, raw: []const u8) !void {
    const split = try separator(raw);
    if (split >= raw.len or raw[split] != ' ') return error.InvalidPath;
    f.old_path = try path(a, raw[0..split], true);
    f.new_path = try path(a, raw[split + 1 ..], true);
}

const Reader = struct {
    a: Allocator,
    scratch: Allocator,
    files: std.ArrayList(File) = .empty,
    rows: std.ArrayList(UnifiedRow) = .empty,
    split: std.ArrayList(SplitRow) = .empty,
    current: ?File = null,
    // First unpaired unified row. A change group has deletions followed by additions.
    pending: usize = 0,
    hunk: ?Hunk = null,
    expect_new_path: bool = false,
    git_header: bool = false,

    fn flush(self: *Reader) !void {
        const end = self.rows.items.len;
        var middle = self.pending;
        while (middle < end and self.rows.items[middle].kind == .del) : (middle += 1) {}
        const dels = middle - self.pending;
        const adds = end - middle;
        for (0..@max(dels, adds)) |i| {
            const left = if (i < dels) self.pending + i else null;
            const right = if (i < adds) middle + i else null;
            if (left != null and right != null) {
                const old = &self.rows.items[left.?];
                const new = &self.rows.items[right.?];
                // Most pairs fit in one small workspace. Only the final
                // spans escape this iteration, copied into the patch arena.
                var buffer: [2048]u8 align(@alignOf(Word)) = undefined;
                var local = std.heap.BufferFirstAllocator.init(&buffer, self.scratch);
                const temp = local.allocator();
                var changes = try intraLineDiff(temp, old.text, new.text);
                defer changes.deinit(temp);
                old.changes = try self.a.dupe(Span, changes.old);
                new.changes = try self.a.dupe(Span, changes.new);
            }
            try self.split.append(self.scratch, .{ .left = left, .right = right });
        }
        self.pending = end;
    }

    fn finishFile(self: *Reader) !void {
        if (self.current) |*f| {
            try self.flush();
            f.unified.len = self.rows.items.len - f.unified.start;
            f.split.len = self.split.items.len - f.split.start;
            try self.files.append(self.a, f.*);
        }
        self.current = null;
        self.hunk = null;
        self.expect_new_path = false;
        self.git_header = false;
    }

    fn startFile(self: *Reader) !void {
        try self.finishFile();
        self.current = .{
            .unified = .{ .start = self.rows.items.len, .len = 0 },
            .split = .{ .start = self.split.items.len, .len = 0 },
        };
    }

    fn commonRow(self: *Reader, row: UnifiedRow) !void {
        try self.flush();
        const idx = self.rows.items.len;
        try self.rows.append(self.scratch, row);
        try self.split.append(self.scratch, .{ .left = idx, .right = idx });
        self.pending = idx + 1;
    }

    fn content(self: *Reader, line: []const u8) !bool {
        const h = if (self.hunk) |*h| h else return false;
        if (line.len == 0) return false;
        const kind: RowKind = switch (line[0]) {
            ' ' => .context,
            '-' => .del,
            '+' => .add,
            else => return false,
        };
        var row: UnifiedRow = .{ .kind = kind, .text = line[1..] };
        if (kind != .add) {
            if (h.old.count == 0) return error.InvalidHunk;
            row.old_line = h.old.start;
            h.old.start += 1;
            h.old.count -= 1;
        }
        if (kind != .del) {
            if (h.new.count == 0) return error.InvalidHunk;
            row.new_line = h.new.start;
            h.new.start += 1;
            h.new.count -= 1;
        }
        if (kind == .context) {
            try self.commonRow(row);
        } else {
            if (kind == .del and self.pending < self.rows.items.len and self.rows.items[self.rows.items.len - 1].kind == .add) try self.flush();
            try self.rows.append(self.scratch, row);
        }
        if (h.old.count == 0 and h.new.count == 0) self.hunk = null;
        return true;
    }

    fn readLine(self: *Reader, s: []const u8) !void {
        if (std.mem.eql(u8, s, "\\ No newline at end of file")) {
            if (self.current) |f| {
                if (self.rows.items.len > f.unified.start) self.rows.items[self.rows.items.len - 1].no_newline = true;
            }
            return;
        }
        if (try self.content(s)) return;
        if (prefix(s, "diff --git ")) |rest| {
            try self.startFile();
            try gitPaths(self.a, &self.current.?, rest);
            self.git_header = true;
            return;
        }
        if (prefix(s, "--- ")) |rest| {
            if (!self.git_header) try self.startFile();
            self.git_header = false;
            const end = std.mem.findScalar(u8, rest, '\t') orelse rest.len;
            self.current.?.old_path = try path(self.a, rest[0..end], true);
            if (std.mem.eql(u8, self.current.?.old_path, "/dev/null")) self.current.?.kind = .added;
            self.expect_new_path = true;
            return;
        }
        if (prefix(s, "@@ ")) |_| {
            if (self.current == null) try self.startFile();
            const header = try readHunk(s);
            try self.commonRow(.{ .kind = .hunk, .text = s, .header = header });
            self.hunk = if (header.old.count +| header.new.count > 0) header else null;
            return;
        }
        const f = if (self.current) |*value| value else return;
        if (self.expect_new_path) {
            if (prefix(s, "+++ ")) |rest| {
                const end = std.mem.findScalar(u8, rest, '\t') orelse rest.len;
                f.new_path = try path(self.a, rest[0..end], true);
                if (std.mem.eql(u8, f.new_path, "/dev/null")) f.kind = .deleted;
            }
            self.expect_new_path = false;
        }
        if (prefix(s, "rename from ")) |rest| {
            f.kind = .renamed;
            f.old_path = try path(self.a, rest, false);
        } else if (prefix(s, "rename to ")) |rest| {
            f.new_path = try path(self.a, rest, false);
        } else if (prefix(s, "copy from ")) |rest| {
            f.kind = .copied;
            f.old_path = try path(self.a, rest, false);
        } else if (prefix(s, "copy to ")) |rest| {
            f.new_path = try path(self.a, rest, false);
        } else if (prefix(s, "new file mode ")) |rest| {
            f.kind = .added;
            f.new_mode = rest;
        } else if (prefix(s, "deleted file mode ")) |rest| {
            f.kind = .deleted;
            f.old_mode = rest;
        } else if (prefix(s, "old mode ")) |rest| {
            f.old_mode = rest;
        } else if (prefix(s, "new mode ")) |rest| {
            f.new_mode = rest;
        } else if (prefix(s, "similarity index ")) |rest| {
            if (std.mem.endsWith(u8, rest, "%")) {
                const n = std.fmt.parseInt(u8, rest[0 .. rest.len - 1], 10) catch return;
                if (n <= 100) f.similarity = n;
            }
        } else if (prefix(s, "index ")) |rest| {
            var fields = std.mem.tokenizeScalar(u8, rest, ' ');
            const hashes = fields.next() orelse return;
            const sep = std.mem.find(u8, hashes, "..") orelse return;
            f.old_oid = hashes[0..sep];
            f.new_oid = hashes[sep + 2 ..];
            if (fields.next()) |mode| {
                f.old_mode = mode;
                f.new_mode = mode;
            }
        } else if (std.mem.startsWith(u8, s, "Binary files ") or std.mem.eql(u8, s, "GIT binary patch")) f.binary = true;
    }
};

pub fn parseUnifiedDiff(allocator: Allocator, raw_diff: []const u8) !Patch {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    var reader: Reader = .{ .a = arena.allocator(), .scratch = allocator };
    // Row vectors grow independently of the strings and change spans. Keeping
    // them in that arena pins every superseded backing array for the entire
    // lifetime of a patch. Cap the initial estimate for non-patch input.
    defer reader.rows.deinit(allocator);
    defer reader.split.deinit(allocator);
    if (raw_diff.len >= 32 * 1024) {
        const estimate = @min(std.mem.countScalar(u8, raw_diff, '\n') + 1, raw_diff.len / 16);
        try reader.rows.ensureTotalCapacityPrecise(allocator, estimate);
        try reader.split.ensureTotalCapacityPrecise(allocator, estimate);
    }
    var lines = std.mem.splitScalar(u8, raw_diff, '\n');
    var crlf: ?bool = null;
    while (lines.next()) |line| {
        if (crlf == null and (std.mem.startsWith(u8, line, "diff --git ") or
            std.mem.startsWith(u8, line, "--- ") or std.mem.startsWith(u8, line, "@@ ")))
            crlf = std.mem.endsWith(u8, line, "\r");
        // In a native LF patch, trailing CR bytes are part of the diffed text.
        const strip = crlf == true and std.mem.endsWith(u8, line, "\r");
        try reader.readLine(if (strip) line[0 .. line.len - 1] else line);
    }
    try reader.finishFile();
    const rows = try reader.rows.toOwnedSlice(allocator);
    errdefer allocator.free(rows);
    const split = try reader.split.toOwnedSlice(allocator);
    return .{ .arena = arena, .files = reader.files.items, .unified_rows = rows, .split_rows = split };
}

pub const Changes = struct {
    old: []Span,
    new: []Span,

    pub fn deinit(self: *Changes, a: Allocator) void {
        a.free(self.old);
        a.free(self.new);
        self.* = undefined;
    }
};

const Word = struct { start: usize, bytes: []const u8 };

fn identifier(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}
fn continuation(c: u8) bool {
    return c & 0xc0 == 0x80;
}
const Granularity = enum { token, scalar };

fn words(a: Allocator, s: []const u8, granularity: Granularity) ![]Word {
    var list: std.ArrayList(Word) = .empty;
    errdefer list.deinit(a);
    var i: usize = 0;
    while (i < s.len) {
        const start = i;
        i += 1;
        if (granularity == .token and identifier(s[start])) {
            while (i < s.len and identifier(s[i])) i += 1;
        } else if (granularity == .token and std.ascii.isWhitespace(s[start])) {
            while (i < s.len and std.ascii.isWhitespace(s[i])) i += 1;
        } else if (s[start] >= 0xc0) {
            while (i < s.len and continuation(s[i])) i += 1;
        }
        try list.append(a, .{ .start = start, .bytes = s[start..i] });
    }
    return list.toOwnedSlice(a);
}

fn same(a: Word, b: Word) bool {
    return std.mem.eql(u8, a.bytes, b.bytes);
}

// One row of the LCS table. Hirschberg's split can be reconstructed using
// two of these rows regardless of the number of tokens on the old line.
fn scores(a: []const Word, b: []const Word, row: []usize, reverse: bool) void {
    @memset(row[0 .. b.len + 1], 0);
    for (0..a.len) |i| {
        const lhs = a[if (reverse) a.len - 1 - i else i];
        var diagonal: usize = 0;
        for (0..b.len) |j| {
            const previous = row[j + 1];
            const rhs = b[if (reverse) b.len - 1 - j else j];
            row[j + 1] = if (same(lhs, rhs)) diagonal + 1 else @max(previous, row[j]);
            diagonal = previous;
        }
    }
}

const Alignment = struct {
    allocator: Allocator,
    granularity: Granularity,
    forward: []usize,
    backward: []usize,
    old: []const u8,
    new: []const u8,
    old_pos: usize = 0,
    new_pos: usize = 0,
    left: std.ArrayList(Span) = .empty,
    right: std.ArrayList(Span) = .empty,

    // Narrow a changed token to its changed bytes, preserving UTF-8 boundaries.
    fn gap(self: *Alignment, old_end: usize, new_end: usize) Allocator.Error!void {
        const a = self.old[self.old_pos..old_end];
        const b = self.new[self.new_pos..new_end];
        const shortest = @min(a.len, b.len);
        var head: usize = 0;
        while (head < shortest and a[head] == b[head]) head += 1;
        while (head > 0 and ((head < a.len and continuation(a[head])) or (head < b.len and continuation(b[head])))) head -= 1;
        var tail: usize = 0;
        while (tail < shortest - head and a[a.len - tail - 1] == b[b.len - tail - 1]) tail += 1;
        while (tail > 0 and (continuation(a[a.len - tail]) or continuation(b[b.len - tail]))) tail -= 1;
        const left = a[head .. a.len - tail];
        const right = b[head .. b.len - tail];
        const old_start = self.old_pos + head;
        const new_start = self.new_pos + head;
        // Token anchors keep identifiers in source order. Within a replacement
        // identifier, preserve interior matches such as the "Size" in
        // oldSizeSmall -> newSizeLarge.
        if (self.granularity == .token and left.len > 1 and right.len > 1 and
            wholeIdentifier(left) and wholeIdentifier(right) and shareByte(left, right))
        {
            var inner = try compare(self.allocator, left, right, .scalar);
            defer inner.deinit(self.allocator);
            for (inner.old) |s| try self.left.append(self.allocator, .{ .start = old_start + s.start, .len = s.len });
            for (inner.new) |s| try self.right.append(self.allocator, .{ .start = new_start + s.start, .len = s.len });
            return;
        }
        if (left.len > 0) try self.left.append(self.allocator, .{ .start = old_start, .len = left.len });
        if (right.len > 0) try self.right.append(self.allocator, .{ .start = new_start, .len = right.len });
    }

    fn match(self: *Alignment, a: Word, b: Word) !void {
        try self.gap(a.start, b.start);
        self.old_pos = a.start + a.bytes.len;
        self.new_pos = b.start + b.bytes.len;
    }

    fn alignWords(self: *Alignment, a: []const Word, b: []const Word) Allocator.Error!void {
        var prefix_len: usize = 0;
        while (prefix_len < @min(a.len, b.len) and same(a[prefix_len], b[prefix_len])) : (prefix_len += 1)
            try self.match(a[prefix_len], b[prefix_len]);
        var suffix: usize = 0;
        while (suffix < @min(a.len, b.len) - prefix_len and same(a[a.len - suffix - 1], b[b.len - suffix - 1])) suffix += 1;
        const lhs = a[prefix_len .. a.len - suffix];
        const rhs = b[prefix_len .. b.len - suffix];
        if (lhs.len == 1) {
            for (rhs) |word| {
                if (same(lhs[0], word)) {
                    try self.match(lhs[0], word);
                    break;
                }
            }
        } else if (lhs.len > 1 and rhs.len != 0) {
            const mid = lhs.len / 2;
            scores(lhs[0..mid], rhs, self.forward, false);
            scores(lhs[mid..], rhs, self.backward, true);
            var split: usize = 0;
            var best: usize = 0;
            for (0..rhs.len + 1) |i| {
                const total = self.forward[i] + self.backward[rhs.len - i];
                if (total > best) {
                    best = total;
                    split = i;
                }
            }
            if (best > 0) {
                try self.alignWords(lhs[0..mid], rhs[0..split]);
                try self.alignWords(lhs[mid..], rhs[split..]);
            }
        }
        for (a[a.len - suffix ..], b[b.len - suffix ..]) |l, r| try self.match(l, r);
    }
};

/// Offsets are relative to each input line. An insertion or deletion has an
/// empty span list on its unaffected side.
pub fn intraLineDiff(allocator: Allocator, old: []const u8, new: []const u8) !Changes {
    return compare(allocator, old, new, .token);
}

fn wholeIdentifier(s: []const u8) bool {
    for (s) |b| if (!identifier(b)) return false;
    return true;
}

fn shareByte(a: []const u8, b: []const u8) bool {
    var seen: std.bit_set.IntegerBitSet(256) = .empty;
    for (a) |c| seen.set(c);
    for (b) |c| if (seen.isSet(c)) return true;
    return false;
}

fn compare(allocator: Allocator, old: []const u8, new: []const u8, granularity: Granularity) Allocator.Error!Changes {
    if (std.mem.eql(u8, old, new)) return .{ .old = &.{}, .new = &.{} };
    const lhs = try words(allocator, old, granularity);
    defer allocator.free(lhs);
    const rhs = try words(allocator, new, granularity);
    defer allocator.free(rhs);
    const fwd = try allocator.alloc(usize, rhs.len + 1);
    defer allocator.free(fwd);
    const rev = try allocator.alloc(usize, rhs.len + 1);
    defer allocator.free(rev);
    var alignment: Alignment = .{ .allocator = allocator, .granularity = granularity, .forward = fwd, .backward = rev, .old = old, .new = new };
    defer alignment.left.deinit(allocator);
    defer alignment.right.deinit(allocator);
    try alignment.alignWords(lhs, rhs);
    try alignment.gap(old.len, new.len);
    const left = try alignment.left.toOwnedSlice(allocator);
    errdefer allocator.free(left);
    return .{ .old = left, .new = try alignment.right.toOwnedSlice(allocator) };
}

const EditKind = enum { equal, del, add };
const EditOp = struct { kind: EditKind, line: []const u8 };

fn splitLines(a: Allocator, text: []const u8) ![]const []const u8 {
    if (text.len == 0) return &.{};
    const trimmed = if (text[text.len - 1] == '\n') text[0 .. text.len - 1] else text;
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(a);
    var it = std.mem.splitScalar(u8, trimmed, '\n');
    while (it.next()) |line| {
        try out.append(a, std.mem.trimEnd(u8, line, "\r"));
    }
    return try out.toOwnedSlice(a);
}

fn myersOps(a: Allocator, old_lines: []const []const u8, new_lines: []const []const u8) ![]EditOp {
    var ops: std.ArrayList(EditOp) = .empty;
    errdefer ops.deinit(a);

    var prefix_len: usize = 0;
    while (prefix_len < old_lines.len and prefix_len < new_lines.len and std.mem.eql(u8, old_lines[prefix_len], new_lines[prefix_len])) : (prefix_len += 1) {}
    var suffix_len: usize = 0;
    while (suffix_len < old_lines.len - prefix_len and suffix_len < new_lines.len - prefix_len and
        std.mem.eql(u8, old_lines[old_lines.len - 1 - suffix_len], new_lines[new_lines.len - 1 - suffix_len])) : (suffix_len += 1)
    {}

    for (old_lines[0..prefix_len]) |l| try ops.append(a, .{ .kind = .equal, .line = l });

    const mid_old = old_lines[prefix_len .. old_lines.len - suffix_len];
    const mid_new = new_lines[prefix_len .. new_lines.len - suffix_len];
    const n = mid_old.len;
    const m = mid_new.len;

    if (n == 0) {
        for (mid_new) |l| try ops.append(a, .{ .kind = .add, .line = l });
    } else if (m == 0) {
        for (mid_old) |l| try ops.append(a, .{ .kind = .del, .line = l });
    } else if (n + m > 6000) {
        // Guard memory on extreme generated files: fall back to clean block replacement.
        for (mid_old) |l| try ops.append(a, .{ .kind = .del, .line = l });
        for (mid_new) |l| try ops.append(a, .{ .kind = .add, .line = l });
    } else {
        const max_d = n + m;
        const offset: isize = @intCast(max_d);
        const v_len = 2 * max_d + 1;
        var v = try a.alloc(isize, v_len);
        defer a.free(v);
        @memset(v, 0);

        var trace: std.ArrayList([]isize) = .empty;
        defer {
            for (trace.items) |snap| a.free(snap);
            trace.deinit(a);
        }

        var found_d: usize = max_d;
        outer: for (0..max_d + 1) |d_u| {
            const d: isize = @intCast(d_u);
            try trace.append(a, try a.dupe(isize, v));
            var k: isize = -d;
            while (k <= d) : (k += 2) {
                const idx: usize = @intCast(k + offset);
                var x: isize = if (k == -d or (k != d and v[idx - 1] < v[idx + 1]))
                    v[idx + 1]
                else
                    v[idx - 1] + 1;
                var y: isize = x - k;
                while (x < @as(isize, @intCast(n)) and y < @as(isize, @intCast(m)) and
                    std.mem.eql(u8, mid_old[@intCast(x)], mid_new[@intCast(y)]))
                {
                    x += 1;
                    y += 1;
                }
                v[idx] = x;
                if (x >= @as(isize, @intCast(n)) and y >= @as(isize, @intCast(m))) {
                    found_d = d_u;
                    break :outer;
                }
            }
        }

        var rev: std.ArrayList(EditOp) = .empty;
        defer rev.deinit(a);
        var x: isize = @intCast(n);
        var y: isize = @intCast(m);
        var d_i: isize = @intCast(found_d);
        while (d_i > 0) : (d_i -= 1) {
            const snap = trace.items[@intCast(d_i)];
            const k = x - y;
            const idx: usize = @intCast(k + offset);
            const prev_k = if (k == -d_i or (k != d_i and snap[idx - 1] < snap[idx + 1])) k + 1 else k - 1;
            const prev_x = snap[@intCast(prev_k + offset)];
            const prev_y = prev_x - prev_k;
            while (x > prev_x and y > prev_y) {
                x -= 1;
                y -= 1;
                try rev.append(a, .{ .kind = .equal, .line = mid_old[@intCast(x)] });
            }
            if (x == prev_x) {
                y -= 1;
                try rev.append(a, .{ .kind = .add, .line = mid_new[@intCast(y)] });
            } else {
                x -= 1;
                try rev.append(a, .{ .kind = .del, .line = mid_old[@intCast(x)] });
            }
        }
        while (x > 0 and y > 0) {
            x -= 1;
            y -= 1;
            try rev.append(a, .{ .kind = .equal, .line = mid_old[@intCast(x)] });
        }
        std.mem.reverse(EditOp, rev.items);
        try ops.appendSlice(a, rev.items);
    }

    for (old_lines[old_lines.len - suffix_len ..]) |l| try ops.append(a, .{ .kind = .equal, .line = l });
    return try ops.toOwnedSlice(a);
}

/// Generate a genuine Myers unified diff with 3 lines of surrounding context
/// and proper `@@ -old,len +new,len @@` hunks.
pub fn generateUnifiedDiff(a: Allocator, file_path: []const u8, before: []const u8, after: []const u8) ![]u8 {
    var result: std.Io.Writer.Allocating = .init(a);
    errdefer result.deinit();
    const out = &result.writer;

    const old_lines = try splitLines(a, before);
    defer a.free(old_lines);
    const new_lines = try splitLines(a, after);
    defer a.free(new_lines);

    const ops = try myersOps(a, old_lines, new_lines);
    defer a.free(ops);

    // Check if there are any actual edits.
    var has_change = false;
    for (ops) |op| {
        if (op.kind != .equal) {
            has_change = true;
            break;
        }
    }
    if (!has_change) return try result.toOwnedSlice();

    const old_header = if (old_lines.len == 0) "/dev/null" else file_path;
    const new_header = if (new_lines.len == 0) "/dev/null" else file_path;
    if (old_lines.len == 0) {
        try out.print("--- /dev/null\n+++ b/{s}\n", .{new_header});
    } else if (new_lines.len == 0) {
        try out.print("--- a/{s}\n+++ /dev/null\n", .{old_header});
    } else {
        try out.print("--- a/{s}\n+++ b/{s}\n", .{ old_header, new_header });
    }

    const context: usize = 3;
    // Track 1-based line numbers at each op index.
    const old_nums = try a.alloc(usize, ops.len + 1);
    defer a.free(old_nums);
    const new_nums = try a.alloc(usize, ops.len + 1);
    defer a.free(new_nums);
    var oi: usize = 1;
    var ni: usize = 1;
    for (ops, 0..) |op, idx| {
        old_nums[idx] = oi;
        new_nums[idx] = ni;
        if (op.kind != .add) oi += 1;
        if (op.kind != .del) ni += 1;
    }
    old_nums[ops.len] = oi;
    new_nums[ops.len] = ni;

    var i: usize = 0;
    while (i < ops.len) {
        while (i < ops.len and ops[i].kind == .equal) : (i += 1) {}
        if (i >= ops.len) break;
        const hunk_start = i -| context;
        var hunk_end = i;
        while (hunk_end < ops.len) {
            while (hunk_end < ops.len and ops[hunk_end].kind != .equal) : (hunk_end += 1) {}
            var eq_run: usize = 0;
            while (hunk_end + eq_run < ops.len and ops[hunk_end + eq_run].kind == .equal) : (eq_run += 1) {}
            if (hunk_end + eq_run >= ops.len) {
                hunk_end = @min(ops.len, hunk_end + context);
                break;
            }
            if (eq_run > context * 2) {
                hunk_end += context;
                break;
            }
            hunk_end += eq_run;
        }
        var old_count: usize = 0;
        var new_count: usize = 0;
        for (ops[hunk_start..hunk_end]) |op| {
            if (op.kind != .add) old_count += 1;
            if (op.kind != .del) new_count += 1;
        }
        const old_start = if (old_count == 0) old_nums[hunk_start] -| 1 else old_nums[hunk_start];
        const new_start = if (new_count == 0) new_nums[hunk_start] -| 1 else new_nums[hunk_start];
        try out.print("@@ -{d},{d} +{d},{d} @@\n", .{ old_start, old_count, new_start, new_count });
        for (ops[hunk_start..hunk_end]) |op| {
            const sigil: u8 = switch (op.kind) {
                .equal => ' ',
                .del => '-',
                .add => '+',
            };
            try out.print("{c}{s}\n", .{ sigil, op.line });
        }
        i = hunk_end;
    }
    return try result.toOwnedSlice();
}

test "generateUnifiedDiff produces minimal Myers hunks with context" {
    const a = std.testing.allocator;
    const before = "line1\nline2\nline3\nline4\nline5\nline6\nline7\nline8\nline9\nline10\n";
    const after = "line1\nline2\nline3\nline4_edit\nline5\nline6\nline7\nline8\nline9\nline10\n";
    const diff_text = try generateUnifiedDiff(a, "sample.txt", before, after);
    defer a.free(diff_text);
    var parsed = try parseUnifiedDiff(a, diff_text);
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 1), parsed.files.len);
    var adds: usize = 0;
    var dels: usize = 0;
    var ctx: usize = 0;
    for (parsed.unified_rows) |row| switch (row.kind) {
        .add => adds += 1,
        .del => dels += 1,
        .context => ctx += 1,
        .hunk => {},
    };
    try std.testing.expectEqual(@as(usize, 1), adds);
    try std.testing.expectEqual(@as(usize, 1), dels);
    try std.testing.expectEqual(@as(usize, 6), ctx);
}
