//! Context & overlap features for shortlist reranking (`sdk/go/rerank_context.go`).
const std = @import("std");
const feats = @import("features.zig");
const Allocator = std.mem.Allocator;

pub fn indicator(ok: bool) f64 {
    return if (ok) 1.0 else 0.0;
}

pub fn stddev(x: []const f64) f64 {
    const m = feats.mean(x);
    var v: f64 = 0.0;
    for (x) |a| v += (a - m) * (a - m);
    return @sqrt(v / @as(f64, @floatFromInt(x.len)));
}

pub fn differencesAlloc(a: Allocator, x: []const f64) ![]f64 {
    const out = try a.alloc(f64, x.len - 1);
    for (0..out.len) |i| out[i] = x[i + 1] - x[i];
    return out;
}

pub fn reversalsAlloc(a: Allocator, d: []const f64) ![]f64 {
    const out = try a.alloc(f64, d.len - 1);
    for (0..out.len) |i| out[i] = indicator(d[i] * d[i + 1] < 0.0);
    return out;
}

fn frac(hits: usize, length: usize) f64 {
    return @as(f64, @floatFromInt(hits)) / @as(f64, @floatFromInt(@max(@as(usize, 1), length)));
}

fn sortF64(slice: []f64) void {
    std.mem.sort(f64, slice, {}, struct {
        fn lt(_: void, a: f64, b: f64) bool {
            return a < b;
        }
    }.lt);
}

pub fn shapeAlloc(a: Allocator, x: []const f64) ![]f64 {
    var seen: [356]bool = @splat(false);
    const n = x.len;
    const diff = try differencesAlloc(a, x);
    defer a.free(diff);
    const rev = try reversalsAlloc(a, diff);
    defer a.free(rev);
    for (diff) |*v| v.* = @abs(v.*);

    var le22: usize = 0;
    var ge334: usize = 0;
    var lt100: usize = 0;
    var odd: usize = 0;
    var mod10: usize = 0;
    var mod10_5: usize = 0;
    var repeat_hits: usize = 0;
    for (x) |xv| {
        const iv: usize = @intFromFloat(xv);
        if (xv <= 22.0) le22 += 1;
        if (xv >= 334.0) ge334 += 1;
        if (xv < 100.0) lt100 += 1;
        if (iv % 2 == 1) odd += 1;
        if (iv % 10 == 0) mod10 += 1;
        if (iv % 10 == 5) mod10_5 += 1;
        if (seen[iv]) repeat_hits += 1;
        seen[iv] = true;
    }

    var a_le20: usize = 0;
    var a_ge200: usize = 0;
    var a_ge280: usize = 0;
    var a_mod10: usize = 0;
    var a_even: usize = 0;
    for (diff) |av| {
        const iav: usize = @intFromFloat(av);
        if (av <= 20.0) a_le20 += 1;
        if (av >= 200.0) a_ge200 += 1;
        if (av >= 280.0) a_ge280 += 1;
        if (iav % 10 == 0) a_mod10 += 1;
        if (iav % 2 == 0) a_even += 1;
    }

    var consec_turn: usize = 0;
    if (n >= 3) {
        for (0..n - 3) |i| {
            if (rev[i] * rev[i + 1] > 0.0) consec_turn += 1;
        }
    }

    const out = try a.alloc(f64, 18);
    out[0..18].* = .{
        feats.mean(x),
        stddev(x),
        frac(le22, n),
        frac(ge334, n),
        frac(lt100, n),
        frac(odd, n),
        frac(mod10, n),
        frac(mod10_5, n),
        frac(repeat_hits, n),
        feats.mean(diff),
        stddev(diff),
        frac(a_le20, n - 1),
        frac(a_ge200, n - 1),
        frac(a_ge280, n - 1),
        feats.mean(rev),
        frac(consec_turn, if (n >= 3) n - 3 else 0),
        frac(a_mod10, n - 1),
        frac(a_even, n - 1),
    };
    return out;
}

pub fn describeContextAlloc(a: Allocator, x: []const f64) ![]f64 {
    var out: std.ArrayList(f64) = .empty;
    errdefer out.deinit(a);

    const base_shape = try shapeAlloc(a, x);
    defer a.free(base_shape);
    try out.appendSlice(a, base_shape);

    const n = x.len;
    const sorted = try a.dupe(f64, x);
    defer a.free(sorted);
    sortF64(sorted);

    for ([_]f64{ 0.01, 0.025, 0.05, 0.10, 0.25, 0.50, 0.75, 0.90, 0.95, 0.975, 0.99 }) |q| {
        const p = @as(f64, @floatFromInt(n - 1)) * q;
        const lo: usize = @intFromFloat(p);
        const hi: usize = @intFromFloat(@ceil(p));
        const va = sorted[lo];
        try out.append(a, va + (p - @floor(p)) * (sorted[hi] - va));
    }

    for ([_]f64{ 5, 10, 20, 40, 80 }) |k| {
        var lo_hits: usize = 0;
        var hi_hits: usize = 0;
        for (x) |xv| {
            if (xv <= k) lo_hits += 1;
            if (xv > 355.0 - k) hi_hits += 1;
        }
        try out.appendSlice(a, &.{ frac(lo_hits, n), frac(hi_hits, n) });
    }

    var abs178: f64 = 0.0;
    var pow4_178: f64 = 0.0;
    for (x) |xv| {
        const q = xv - 178.0;
        abs178 += @abs(q);
        pow4_178 += q * q * q * q;
    }
    const denom = @as(f64, @floatFromInt(@max(@as(usize, 1), n)));
    try out.appendSlice(a, &.{ stddev(x), abs178 / denom, pow4_178 / denom });

    var window: [33]f64 = undefined;
    for ([_]usize{ 2, 4, 8, 16, 32 }) |w| {
        const count = n - w;
        const nearest = try a.alloc(f64, count);
        defer a.free(nearest);
        const means = try a.alloc(f64, count);
        defer a.free(means);
        var small: f64 = 0.0;
        var large: f64 = 0.0;
        var spread: f64 = 0.0;
        var le2: usize = 0;
        var le10: usize = 0;
        var le20: usize = 0;
        for (0..count) |i| {
            const z = x[i .. i + w + 1];
            var best: f64 = 50.0;
            for (z[0..w]) |v| best = @min(best, @abs(v - z[w]));
            nearest[i] = best;
            if (best <= 2.0) le2 += 1;
            if (best <= 10.0) le10 += 1;
            if (best <= 20.0) le20 += 1;
            means[i] = feats.mean(z);
            spread += stddev(z);
            @memcpy(window[0 .. w + 1], z);
            sortF64(window[0 .. w + 1]);
            var lo: f64 = 355.0;
            var hi: f64 = 0.0;
            for (0..w) |j| {
                const gap = window[j + 1] - window[j];
                lo = @min(lo, gap);
                hi = @max(hi, gap);
            }
            small += lo;
            large += hi;
        }
        const m: f64 = @floatFromInt(count);
        try out.appendSlice(a, &.{
            feats.mean(nearest),
            stddev(nearest),
            frac(le2, count),
            frac(le10, count),
            frac(le20, count),
            small / m,
            large / m,
            spread / m,
            stddev(means),
        });
    }

    var ca: usize = 32;
    var cb: usize = 96;
    var cc: usize = if (n >= 64) n - 64 else 0;
    if (n < 163) {
        const q = n / 4;
        const r = n % 4;
        ca = 1 * q + @min(@as(usize, 1), r);
        cb = 2 * q + @min(@as(usize, 2), r);
        cc = 3 * q + @min(@as(usize, 3), r);
    }
    const pairs = [2][2][]const f64{
        .{ x[0..ca], x[cc..] },
        .{ x[ca..cb], x[cb..cc] },
    };
    for (pairs) |pair| {
        const l = try shapeAlloc(a, pair[0]);
        defer a.free(l);
        const r = try shapeAlloc(a, pair[1]);
        defer a.free(r);
        for (l, r) |lv, rv| try out.append(a, lv - rv);
    }
    return out.toOwnedSlice(a);
}

pub fn overlapAlloc(a: Allocator, left_in: []const i32, right_in: []const i32) ![]f64 {
    var out = try std.ArrayList(f64).initCapacity(a, 5 * 5);
    errdefer out.deinit(a);
    for ([_]usize{ 16, 48, 96, 160, 999 }) |k| {
        const u = left_in[0..@min(k, left_in.len)];
        const v = right_in[0..@min(k, right_in.len)];
        const n = @min(u.len, v.len);
        var left: [356]usize = @splat(0);
        var right: [356]usize = @splat(0);
        for (u) |x| left[@intCast(x)] += 1;
        for (v) |x| right[@intCast(x)] += 1;
        var prod: usize = 0;
        var shared: usize = 0;
        var both: usize = 0;
        var either: usize = 0;
        for (0..356) |j| {
            const l = left[j];
            const r = right[j];
            prod += l * r;
            shared += @min(l, r);
            if (l > 0 and r > 0) both += 1;
            if (l + r > 0) either += 1;
        }
        var eq_hits: usize = 0;
        var close_hits: usize = 0;
        for (0..n) |i| {
            if (u[i] == v[i]) eq_hits += 1;
            if (feats.absI32(u[i] - v[i]) <= 20) close_hits += 1;
        }
        try out.appendSlice(a, &.{
            frac(eq_hits, n),
            frac(close_hits, n),
            @as(f64, @floatFromInt(prod)) / @as(f64, @floatFromInt(u.len * v.len)),
            @as(f64, @floatFromInt(shared)) / @as(f64, @floatFromInt(n)),
            @as(f64, @floatFromInt(both)) / @as(f64, @floatFromInt(either)),
        });
    }
    return out.toOwnedSlice(a);
}
