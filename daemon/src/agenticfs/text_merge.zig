//! Bounded Myers edit scripts over intact UTF-8 lines. No marker text ever
//! enters the object store. Ambiguous or over-budget inputs remain conflicts.
const std = @import("std");
const eq = @import("path.zig").eq;
const A = std.mem.Allocator;
const Str = []const u8;
const Lines = []const Str;
pub const limit = 1 << 20;
const max_lines = 32768;
const max_distance = 512;
const Edit = struct { start: usize, end: usize, lines: Lines };

fn split(a: A, bytes: Str) !Lines {
    if (bytes.len > limit or std.mem.indexOfScalar(u8, bytes, 0) != null or !std.unicode.utf8ValidateSlice(bytes))
        return error.NotMergeable;
    var lines: std.ArrayList(Str) = .empty;
    var start: usize = 0;
    while (start < bytes.len) {
        if (lines.items.len == max_lines) return error.NotMergeable;
        const end = if (std.mem.indexOfScalarPos(u8, bytes, start, '\n')) |i| i + 1 else bytes.len;
        try lines.append(a, bytes[start..end]);
        start = end;
    }
    return lines.items;
}

// Row d stores only the d+1 reachable diagonals, k = 2*i-d.
// A vertical step takes the element at i in row d-1, a horizontal step i-1.
fn vertical(prev: []const usize, i: usize) bool {
    return i == 0 or (i < prev.len and prev[i - 1] < prev[i]);
}

fn script(a: A, before: Lines, after: Lines) ![]const Edit {
    var start: usize = 0;
    var n = before.len;
    var m = after.len;
    while (start < @min(n, m) and eq(before[start], after[start])) start += 1;
    while (@min(n, m) > start and eq(before[n - 1], after[m - 1])) {
        n -= 1;
        m -= 1;
    }
    if (n == start and m == start) return &.{};
    if (@max(n, m) - @min(n, m) > max_distance) return error.NotMergeable;
    var trace: [max_distance + 1][]usize = undefined;
    var compared: usize = 0;
    var distance: usize = 0;
    search: while (distance <= max_distance) : (distance += 1) {
        const row = try a.alloc(usize, distance + 1);
        trace[distance] = row;
        for (row, 0..) |*last, i| {
            var x = start;
            if (distance > 0) {
                const prev = trace[distance - 1];
                x = if (vertical(prev, i)) prev[i] else prev[i - 1] + 1;
            }
            var y = x + distance - 2 * i;
            while (x < n and y < m) {
                compared += 1 + @min(before[x].len, after[y].len);
                if (compared > 16 * limit) return error.NotMergeable;
                if (!eq(before[x], after[y])) break;
                x += 1;
                y += 1;
            }
            last.* = x;
            if (x == n and y == m) break :search;
        }
    } else return error.NotMergeable;

    var i = (n + distance - m) / 2;
    var edits: std.ArrayList(Edit) = .empty;
    var bx = n;
    var by = m;
    while (distance > 0) {
        distance -= 1;
        const prev = trace[distance];
        const down = vertical(prev, i);
        if (!down) i -= 1;
        const x = prev[i];
        const y = x + distance - 2 * i;
        const next_x = x + @as(usize, @intFromBool(!down));
        const next_y = y + @as(usize, @intFromBool(down));
        // An unchanged diagonal run separates adjacent groups of edits.
        if (next_x < bx) {
            if (bx != n or by != m) try edits.append(a, .{ .start = bx, .end = n, .lines = after[by..m] });
            n = next_x;
            m = next_y;
        }
        bx = x;
        by = y;
    }
    try edits.append(a, .{ .start = bx, .end = n, .lines = after[by..m] });
    std.mem.reverse(Edit, edits.items);
    return edits.items;
}

fn same(x: Edit, y: Edit) bool {
    if (x.start != y.start or x.end != y.end or x.lines.len != y.lines.len) return false;
    for (x.lines, y.lines) |l, r| if (!eq(l, r)) return false;
    return true;
}

fn append(a: A, out: *std.ArrayList(u8), lines: Lines) !void {
    for (lines) |line| try out.appendSlice(a, line);
}

fn combine(a: A, base: Lines, source: Lines, target: Lines) !Str {
    var left = try script(a, base, source);
    var right = try script(a, base, target);
    var out: std.ArrayList(u8) = .empty;
    var cursor: usize = 0;
    while (left.len + right.len != 0) {
        if (left.len == 0 or (right.len != 0 and right[0].start < left[0].start))
            std.mem.swap([]const Edit, &left, &right);
        const e = left[0];
        left = left[1..];
        if (right.len > 0) {
            const r = right[0];
            if (same(e, r)) {
                right = right[1..];
            } else if (e.end > r.start or e.start == r.start or (e.end == r.start and r.start == r.end)) {
                return error.NotMergeable;
            }
        }
        try append(a, &out, base[cursor..e.start]);
        try append(a, &out, e.lines);
        cursor = e.end;
    }
    try append(a, &out, base[cursor..]);
    return out.items;
}

pub fn merge(a: A, base: Str, source: Str, target: Str) !?Str {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const tmp = arena.allocator();
    const result = attempt(tmp, base, source, target) catch |err| switch (err) {
        error.NotMergeable => return null,
        else => return err,
    };
    return try a.dupe(u8, result);
}

fn attempt(a: A, base: Str, source: Str, target: Str) !Str {
    return combine(a, try split(a, base), try split(a, source), try split(a, target));
}

test "agenticFS bounded Myers preserves line endings and separates nonoverlapping edits" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectEqualStrings("A\r\nb\r\nZ", (try merge(a, "a\r\nb\r\nz", "A\r\nb\r\nz", "a\r\nb\r\nZ")).?);
    try t.expectEqualStrings("x\ny\n", (try merge(a, "a\nb\n", "x\nb\n", "a\ny\n")).?);
    try t.expectEqualStrings("1\n3\n4\n6\n", (try merge(a, "1\n2\n3\n4\n5\n", "1\n3\n4\n5\n", "1\n2\n3\n4\n6\n")).?);
    try t.expectEqualStrings("p\nx\ny\nq\n", (try merge(a, "x\ny\n", "p\nx\ny\n", "x\ny\nq\n")).?);
    try t.expectEqualStrings("x\nb\nZ", (try merge(a, "a\nb\nz", "x\nb\nz", "x\nb\nZ")).?);
    try t.expect(try merge(a, "a\n", "x\na\n", "y\na\n") == null);
    try t.expect(try merge(a, "a\n", "b\n", "c\n") == null);
    try t.expect(try merge(a, "a\n", "a\x00", "c\n") == null);
    const many: [max_distance + 1]u8 = @splat('\n');
    try t.expect(try merge(a, "", &many, "") == null);
}

test "agenticFS Myers randomized scripts reproduce arbitrary inputs, shared edits are idempotent" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var rng = std.Random.DefaultPrng.init(0xa65f5);
    const random = rng.random();
    for (0..600) |_| {
        defer _ = arena.reset(.retain_capacity);
        var versions: [2]std.ArrayList(u8) = .{ .empty, .empty };
        for (&versions) |*v| {
            for (0..random.uintLessThan(usize, 32)) |_| try v.appendSlice(a, &.{ 'a' + random.uintLessThan(u8, 5), '\n' });
        }
        const b = versions[0].items;
        const s = versions[1].items;
        try t.expectEqualStrings(s, try attempt(a, b, s, b));
        try t.expectEqualStrings(s, try attempt(a, b, s, s));
    }
}
