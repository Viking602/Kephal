//! Sequence & group descriptor features for shortlist reranking (`sdk/go/rerank_sequence.go`).
const std = @import("std");
const feats = @import("features.zig");
const ctx = @import("rerank_context.zig");
const Allocator = std.mem.Allocator;

pub const Descriptor = struct {
    blocks: [20][]f64 = @splat(&.{}),

    pub fn deinit(self: *Descriptor, a: Allocator) void {
        for (&self.blocks) |*blk| {
            if (blk.len > 0) {
                a.free(blk.*);
                blk.* = &.{};
            }
        }
    }
};

fn frac(hits: usize, length: usize) f64 {
    return @as(f64, @floatFromInt(hits)) / @as(f64, @floatFromInt(@max(@as(usize, 1), length)));
}

fn roundToEven(x: f64) usize {
    const fl = @floor(x);
    const diff = x - fl;
    if (diff > 0.5) return @intFromFloat(fl + 1.0);
    if (diff < 0.5) return @intFromFloat(fl);
    const k: usize = @intFromFloat(fl);
    return if (k % 2 == 0) k else k + 1;
}

const Occurrences = struct {
    n: usize,
    first_repeat: usize,
    count: [356]usize = @splat(0),
    first: [356]usize = @splat(0),
    last: [356]usize = @splat(0),
    distinct: std.ArrayList(usize) = .empty,
    gaps: std.ArrayList(f64) = .empty,
    quarter: [4]f64 = @splat(0.0),

    fn init(a: Allocator, x: []const i32) !Occurrences {
        var o = Occurrences{ .n = x.len, .first_repeat = x.len };
        errdefer o.deinit(a);
        const nf: f64 = @floatFromInt(x.len);
        for (x, 0..) |vi, i| {
            const v: usize = @intCast(vi);
            if (o.count[v] == 0) {
                o.first[v] = i;
            } else {
                o.first_repeat = @min(o.first_repeat, i);
                o.quarter[4 * i / x.len] += 1.0;
                try o.gaps.append(a, @as(f64, @floatFromInt(i - o.last[v])) / nf);
            }
            o.count[v] += 1;
            o.last[v] = i;
        }
        for (o.count, 0..) |c, v| {
            if (c > 0) try o.distinct.append(a, v);
        }
        return o;
    }

    fn deinit(self: *Occurrences, a: Allocator) void {
        self.distinct.deinit(a);
        self.gaps.deinit(a);
    }

    fn ranksAlloc(self: *const Occurrences, a: Allocator, x: []const i32) !struct { rank: []f64, mid: []f64 } {
        var below: [356]usize = @splat(0);
        var seen: [356]usize = @splat(0);
        for (1..below.len) |i| below[i] = below[i - 1] + self.count[i - 1];
        const rank = try a.alloc(f64, x.len);
        errdefer a.free(rank);
        const mid = try a.alloc(f64, x.len);
        errdefer a.free(mid);
        const nf: f64 = @floatFromInt(x.len);
        for (x, 0..) |vi, i| {
            const v: usize = @intCast(vi);
            mid[i] = (@as(f64, @floatFromInt(below[v])) + 0.5 * @as(f64, @floatFromInt(self.count[v]))) / nf;
            rank[i] = (@as(f64, @floatFromInt(below[v] + seen[v])) + 0.5) / nf;
            seen[v] += 1;
        }
        return .{ .rank = rank, .mid = mid };
    }

    fn recurrenceAlloc(self: *const Occurrences, a: Allocator) ![]f64 {
        const nf: f64 = @floatFromInt(self.n);
        var out: std.ArrayList(f64) = .empty;
        errdefer out.deinit(a);
        try out.appendSlice(a, &.{
            @as(f64, @floatFromInt(self.gaps.items.len)) / nf,
            @as(f64, @floatFromInt(self.first_repeat)) / nf,
        });
        var hist: [4]f64 = @splat(0.0);
        var pairs: usize = 0;
        for (self.distinct.items) |v| {
            const c = self.count[v];
            hist[@min(c, 4) - 1] += 1.0;
            pairs += c * (c - 1);
        }
        for (hist) |v| try out.append(a, v / nf);
        for (self.quarter) |v| try out.append(a, v / nf);
        for ([_]f64{ 0.05, 0.1, 0.25, 0.5, 0.75, 1.0 }) |t| {
            var c: f64 = 0.0;
            for (self.gaps.items) |g| c += ctx.indicator(g <= t);
            try out.append(a, c / nf);
        }
        const gap: f64 = if (self.gaps.items.len > 0) feats.mean(self.gaps.items) else 0.0;
        try out.appendSlice(a, &.{ gap, @as(f64, @floatFromInt(pairs)) / nf });
        return out.toOwnedSlice(a);
    }

    fn coverageAlloc(self: *const Occurrences, a: Allocator, x: []const f64) ![]f64 {
        const n = self.n;
        const nf: f64 = @floatFromInt(n);
        const kf: f64 = @floatFromInt(self.distinct.items.len);
        var out: std.ArrayList(f64) = .empty;
        errdefer out.deinit(a);

        for ([_]f64{ 0.125, 0.25, 0.5, 0.75 }) |f| {
            const m = roundToEven(f * nf);
            var used: f64 = 0.0;
            var repeated: f64 = 0.0;
            var hits: usize = 0;
            for (self.distinct.items) |v| {
                if (self.first[v] < m) {
                    used += 1.0;
                    repeated += ctx.indicator(self.count[v] > 1);
                    hits += self.count[v];
                }
            }
            var mod5: usize = 0;
            var mod10: usize = 0;
            var lt100: usize = 0;
            for (x[0..m]) |xv| {
                const iv: usize = @intFromFloat(xv);
                if (iv % 5 == 0) mod5 += 1;
                if (iv % 10 == 0) mod10 += 1;
                if (xv < 100.0) lt100 += 1;
            }
            const hits_minus_m: f64 = @as(f64, @floatFromInt(@as(isize, @intCast(hits)) - @as(isize, @intCast(m))));
            const n_minus_m: f64 = @floatFromInt(n - m);
            try out.appendSlice(a, &.{
                used / kf,
                repeated / kf,
                hits_minus_m / n_minus_m,
                frac(mod5, m),
                frac(mod10, m),
                ctx.stddev(x[0..m]),
                frac(lt100, m),
            });
        }

        for ([_]usize{ 0, 8, 16, 32 }) |shift| {
            var bins: [13]f64 = @splat(0.0);
            for (x) |v| {
                const iv: usize = @intFromFloat(v);
                bins[(iv + shift) / 32] += 1.0;
            }
            var used_buf: [13]f64 = undefined;
            var used_len: usize = 0;
            var largest: f64 = 0.0;
            for (bins) |v| {
                if (v > 0.0) {
                    used_buf[used_len] = v;
                    used_len += 1;
                    largest = @max(largest, v);
                }
            }
            const used_slice = used_buf[0..used_len];
            var diff_sum: f64 = 0.0;
            if (used_len > 1) {
                for (0..used_len - 1) |i| diff_sum += @abs(used_slice[i + 1] - used_slice[i]);
            }
            const d_avg = diff_sum / @as(f64, @floatFromInt(@max(@as(usize, 1), if (used_len > 0) used_len - 1 else 0)));
            try out.appendSlice(a, &.{ ctx.stddev(used_slice), d_avg, largest / nf });
        }
        return out.toOwnedSlice(a);
    }

    fn noveltyAlloc(self: *const Occurrences, a: Allocator) ![]f64 {
        const nf: f64 = @floatFromInt(self.n);
        const kf: f64 = @floatFromInt(self.distinct.items.len);
        var out: std.ArrayList(f64) = .empty;
        errdefer out.deinit(a);

        for (1..8) |eighth| {
            const m = roundToEven(nf * @as(f64, @floatFromInt(eighth)) / 8.0);
            var front: f64 = 0.0;
            var end: f64 = 0.0;
            var repeats: f64 = 0.0;
            var late: f64 = 0.0;
            var both: f64 = 0.0;
            var expected: f64 = 0.0;
            for (self.distinct.items) |v| {
                const p = self.first[v] < m;
                const q = self.last[v] >= self.n - m;
                front += ctx.indicator(p);
                end += ctx.indicator(q);
                repeats += ctx.indicator(p and self.count[v] > 1);
                late += ctx.indicator(q and self.count[v] > 1);
                both += ctx.indicator(p and q);
                var miss: f64 = 1.0;
                for (0..self.count[v]) |i| {
                    const num: usize = if (self.n >= m + i) self.n - m - i else 0;
                    miss = miss * @as(f64, @floatFromInt(num)) / @as(f64, @floatFromInt(self.n - i));
                }
                expected += 1.0 - miss;
            }
            try out.appendSlice(a, &.{
                (front - expected) / nf,
                (end - expected) / nf,
                repeats / kf,
                late / kf,
                both / kf,
                (front - repeats) / kf,
            });
        }

        for ([_]bool{ false, true }) |want_repeated| {
            var totals: [6]f64 = @splat(0.0);
            for (self.distinct.items) |v| {
                if ((self.count[v] > 1) != want_repeated) continue;
                const t = @as(f64, @floatFromInt(self.first[v])) / nf;
                const u = @as(f64, @floatFromInt(@as(isize, @intCast(v)) - 178));
                const vals = [6]f64{ 1.0, @abs(u), ctx.indicator(v % 5 == 0), t, (t - 0.5) * (t - 0.5), u * t };
                for (0..6) |j| totals[j] += vals[j];
            }
            for (totals) |v| try out.append(a, v / nf);
        }
        return out.toOwnedSlice(a);
    }
};

fn directionsAlloc(a: Allocator, x: []const f64) ![]f64 {
    const d = try ctx.differencesAlloc(a, x);
    defer a.free(d);
    const abs_d = try a.alloc(f64, d.len);
    defer a.free(abs_d);
    for (d, 0..) |v, i| abs_d[i] = @abs(v);
    const t = try ctx.reversalsAlloc(a, d);
    defer a.free(t);

    var out: std.ArrayList(f64) = .empty;
    errdefer out.deinit(a);
    const mean_t = feats.mean(t);

    for ([_]usize{ 2, 3, 4, 6, 9 }) |w| {
        const count = t.len - w + 1;
        const runs = try a.alloc(f64, count);
        defer a.free(runs);
        var all1: usize = 0;
        var all0: usize = 0;
        for (0..count) |i| {
            const rv = feats.mean(t[i .. i + w]);
            runs[i] = rv;
            if (rv == 1.0) all1 += 1;
            if (rv == 0.0) all0 += 1;
        }
        const all_f = frac(all1, count);
        try out.appendSlice(a, &.{
            all_f,
            all_f - std.math.pow(f64, mean_t, @floatFromInt(w)),
            frac(all0, count),
            ctx.stddev(runs),
        });
    }

    const m = feats.mean(abs_d);
    for ([_]usize{ 1, 2, 3, 4, 6, 8 }) |lag| {
        const n = d.len - lag;
        var s_prod: f64 = 0.0;
        var a_cov: f64 = 0.0;
        for (0..n) |i| {
            const si = feats.signI32(@intFromFloat(d[i]));
            const sj = feats.signI32(@intFromFloat(d[i + lag]));
            s_prod += @floatFromInt(si * sj);
            a_cov += (abs_d[i] - m) * (abs_d[i + lag] - m);
        }
        const nf: f64 = @floatFromInt(@max(@as(usize, 1), n));
        try out.appendSlice(a, &.{ s_prod / nf, a_cov / nf });
    }

    const bins = [4][2]f64{ .{ 0, 50 }, .{ 50, 100 }, .{ 100, 200 }, .{ 200, 356 } };
    const tf: f64 = @floatFromInt(t.len);
    for (bins) |bin| {
        var hits: f64 = 0.0;
        var turns: f64 = 0.0;
        var small: f64 = 0.0;
        var close: f64 = 0.0;
        for (t, 0..) |tv, i| {
            if (abs_d[i] >= bin[0] and abs_d[i] < bin[1]) {
                hits += 1.0;
                turns += tv;
                small += ctx.indicator(abs_d[i + 1] < bin[1]);
                close += ctx.indicator(@abs(x[i + 2] - x[i]) <= 20.0);
            }
        }
        try out.appendSlice(a, &.{ (turns + 0.5) / (hits + 1.0), small / tf, close / tf });
    }
    return out.toOwnedSlice(a);
}

fn rankFeaturesAlloc(a: Allocator, v: []const f64) ![]f64 {
    var out: std.ArrayList(f64) = .empty;
    errdefer out.deinit(a);

    for ([_]usize{ 1, 2, 3, 4, 5, 8, 10, 16 }) |lag| {
        const n = v.len - lag;
        const d = try a.alloc(f64, n);
        defer a.free(d);
        var lt05: usize = 0;
        var gt5: usize = 0;
        var gt8: usize = 0;
        for (0..n) |i| {
            const dv = @abs(v[i] - v[i + lag]);
            d[i] = dv;
            if (dv < 0.05) lt05 += 1;
            if (dv > 0.5) gt5 += 1;
            if (dv > 0.8) gt8 += 1;
        }
        try out.appendSlice(a, &.{ feats.mean(d), ctx.stddev(d), frac(lt05, n), frac(gt5, n), frac(gt8, n) });
    }

    for ([_]usize{ 4, 8, 16, 32 }) |w| {
        const n = v.len - w + 1;
        const means = try a.alloc(f64, n);
        defer a.free(means);
        const ranges = try a.alloc(f64, n);
        defer a.free(ranges);
        const devs = try a.alloc(f64, n);
        defer a.free(devs);
        for (0..n) |i| {
            const z = v[i .. i + w];
            var lo: f64 = 1.0;
            var hi: f64 = 0.0;
            for (z) |zv| {
                lo = @min(lo, zv);
                hi = @max(hi, zv);
            }
            means[i] = feats.mean(z);
            ranges[i] = hi - lo;
            devs[i] = ctx.stddev(z);
        }
        try out.appendSlice(a, &.{ ctx.stddev(means), feats.mean(ranges), ctx.stddev(devs), ctx.stddev(ranges) });
    }
    return out.toOwnedSlice(a);
}

fn placementAlloc(a: Allocator, x: []const i32) ![]f64 {
    const out = try a.alloc(f64, 712);
    @memset(out, 0.0);
    const denom: f64 = @floatFromInt(x.len - 1);
    for (x, 0..) |vi, i| {
        const v: usize = @intCast(vi);
        const t = 2.0 * @as(f64, @floatFromInt(i)) / denom - 1.0;
        out[v] += t;
        out[356 + v] += 1.5 * t * t - 0.5;
    }
    return out;
}

fn arithmeticAlloc(a: Allocator, x: []const i32) ![]f64 {
    const n = x.len;
    const delta = try a.alloc(i32, n - 1);
    defer a.free(delta);
    for (0..n - 1) |i| delta[i] = feats.absI32(x[i + 1] - x[i]);

    var out: std.ArrayList(f64) = .empty;
    errdefer out.deinit(a);
    for ([_]i32{ 2, 3, 5, 7, 10, 20, 25, 50, 100 }) |m| {
        var h0: usize = 0;
        var h1: usize = 0;
        var h2: usize = 0;
        var h3: usize = 0;
        for (0..n - 1) |i| {
            if (@mod(delta[i], m) == 0) h0 += 1;
            if (@mod(x[i] + x[i + 1], m) == 0) h1 += 1;
        }
        for (0..n) |i| {
            if (@mod(x[i], m) == 0) h2 += 1;
        }
        for (0..n - 2) |i| {
            if (@mod(feats.absI32(delta[i] - delta[i + 1]), m) == 0) h3 += 1;
        }
        try out.appendSlice(a, &.{ frac(h0, n - 1), frac(h1, n - 1), frac(h2, n), frac(h3, n - 2) });
    }

    for ([_]usize{ 1, 2, 3, 5, 10 }) |lag| {
        for ([_]i32{ 10, 100 }) |m| {
            var hits: usize = 0;
            for (0..n - lag) |i| {
                if (@divTrunc(x[i], m) == @divTrunc(x[i + lag], m)) hits += 1;
            }
            try out.append(a, frac(hits, n - lag));
        }
        for ([_]i32{ 10, 100 }) |m| {
            var hits: usize = 0;
            for (0..n - lag) |i| {
                if (@mod(x[i], m) == @mod(x[i + lag], m)) hits += 1;
            }
            try out.append(a, frac(hits, n - lag));
        }
    }
    return out.toOwnedSlice(a);
}

fn motionAlloc(a: Allocator, x: []const f64, mid: []const f64) ![]f64 {
    const scaled = try a.alloc(f64, x.len);
    defer a.free(scaled);
    for (x, 0..) |xv, i| scaled[i] = (xv - 1.0) / 354.0;

    const n = x.len - 2;
    const nf: f64 = @floatFromInt(@max(@as(usize, 1), n));
    var out: std.ArrayList(f64) = .empty;
    errdefer out.deinit(a);

    const r = try a.alloc(f64, n);
    defer a.free(r);
    const s = try a.alloc(f64, n);
    defer a.free(s);

    for ([_][]const f64{ mid, scaled }) |v| {
        const d = try ctx.differencesAlloc(a, v);
        defer a.free(d);
        const turns = try ctx.reversalsAlloc(a, d);
        defer a.free(turns);

        for (0..n) |i| {
            r[i] = if (d[i] > 0.0) turns[i] - v[i + 1] else turns[i] - (1.0 - v[i + 1]);
            const b = v[i + 1];
            s[i] = @abs(d[i + 1]) - (0.5 - b + b * b);
        }
        for ([_][]const f64{ r, s }) |z| {
            var c0: f64 = 0.0;
            var c1: f64 = 0.0;
            var c2: f64 = 0.0;
            var c3: f64 = 0.0;
            var c4: f64 = 0.0;
            for (0..n) |i| {
                c0 += z[i] * @abs(d[i]);
                c1 += z[i] * @abs(v[i + 1] - 0.5);
                c2 += z[i] * ctx.indicator(d[i] > 0.0);
                c3 += z[i] * v[i + 1];
                c4 += z[i] * ctx.indicator(@abs(d[i]) < 0.25);
            }
            try out.appendSlice(a, &.{ feats.mean(z), ctx.stddev(z), c0 / nf, c1 / nf, c2 / nf, c3 / nf, c4 / nf });
        }

        var closer_hits: usize = 0;
        var a0: f64 = 0.0;
        var a1: f64 = 0.0;
        var a2: f64 = 0.0;
        var a3: f64 = 0.0;
        var a4: f64 = 0.0;
        for (0..n) |i| {
            if (@abs(v[i + 2] - v[i]) < @abs(d[i])) closer_hits += 1;
            if (d[i] != 0.0) {
                const cs: f64 = if (d[i] < 0.0) -1.0 else 1.0;
                a0 += (v[i] - v[i + 2]) * cs;
            }
            a1 += turns[i] * @abs(d[i + 1]);
            a2 += (1.0 - turns[i]) * @abs(d[i + 1]);
            a3 += @abs(d[i + 1] + d[i]);
            a4 += @abs(d[i + 1]) - @abs(d[i]) * turns[i];
        }
        try out.appendSlice(a, &.{ frac(closer_hits, n), a0 / nf, a1 / nf, a2 / nf, a3 / nf, a4 / nf });

        for ([_]usize{ 1, 2, 3, 5, 10 }) |lag| {
            const denom: f64 = @floatFromInt(n - lag);
            try out.append(a, feats.dot(r[lag..], r[0 .. n - lag]) / denom);
            try out.append(a, feats.dot(s[lag..], s[0 .. n - lag]) / denom);
            try out.append(a, feats.dot(s[lag..], r[0 .. n - lag]) / denom);
        }
    }
    return out.toOwnedSlice(a);
}

fn neighborhoodAlloc(a: Allocator, x: []const f64) ![]f64 {
    var out: std.ArrayList(f64) = .empty;
    errdefer out.deinit(a);

    for ([_]usize{ 3, 6, 12, 24, 48 }) |w| {
        var stats: [11]f64 = @splat(0.0);
        const count = x.len - w;
        const ranks = try a.alloc(f64, count);
        defer a.free(ranks);
        const wf: f64 = @floatFromInt(w);
        for (0..count) |i| {
            const prev = x[i .. i + w];
            const y = x[i + w];
            var lo = y;
            var hi = 356.0 - y;
            var below: usize = 0;
            var seen = false;
            for (prev) |v| {
                if (v < y) {
                    lo = @min(lo, y - v);
                    below += 1;
                } else if (v > y) {
                    hi = @min(hi, v - y);
                } else {
                    seen = true;
                }
            }
            const rank = @as(f64, @floatFromInt(below)) / wf;
            ranks[i] = rank;
            const p = lo / (lo + hi);
            const dev = @abs(y - feats.mean(prev)) / @max(ctx.stddev(prev), 1.0);
            const vals = [11]f64{
                ctx.indicator(rank == 0.0),
                ctx.indicator(rank == 1.0),
                @abs(rank - 0.5),
                @abs(p - 0.5),
                ctx.indicator(p < 0.1),
                ctx.indicator(p > 0.9),
                (lo + hi) * wf / 355.0,
                @min(lo, hi) * wf / 355.0,
                ctx.indicator(seen),
                dev,
                ctx.indicator(dev > 1.0),
            };
            for (0..11) |j| stats[j] += vals[j];
        }
        try out.append(a, ctx.stddev(ranks));
        const cf: f64 = @floatFromInt(count);
        for (stats) |v| try out.append(a, v / cf);
    }
    return out.toOwnedSlice(a);
}

fn variationAlloc(a: Allocator, x: []const f64) ![]f64 {
    var out: std.ArrayList(f64) = .empty;
    errdefer out.deinit(a);

    for ([_]usize{ 16, 48 }) |w| {
        const n = (x.len - w) / 4 + 1;
        var columns: [7][]f64 = undefined;
        var init_cols: usize = 0;
        errdefer for (0..init_cols) |j| a.free(columns[j]);
        for (0..7) |j| {
            columns[j] = try a.alloc(f64, n);
            init_cols += 1;
        }
        defer for (columns) |col| a.free(col);

        const wf: f64 = @floatFromInt(w);
        const wm1: f64 = @floatFromInt(w - 1);
        const wm2: f64 = @floatFromInt(w - 2);
        for (0..n) |i| {
            const z = x[4 * i .. 4 * i + w];
            var jump: f64 = 0.0;
            var small: f64 = 0.0;
            var turn: f64 = 0.0;
            var round: f64 = 0.0;
            var low: f64 = 0.0;
            var edge: f64 = 0.0;
            for (z, 0..) |v, j| {
                if (j > 0) {
                    const d = @abs(v - z[j - 1]);
                    jump += d;
                    small += ctx.indicator(d <= 20.0);
                }
                if (j > 1) {
                    turn += ctx.indicator((v - z[j - 1]) * (z[j - 1] - z[j - 2]) < 0.0);
                }
                const iv: usize = @intFromFloat(v);
                round += ctx.indicator(iv % 5 == 0);
                low += ctx.indicator(v < 100.0);
                edge += ctx.indicator(v <= 22.0 or v >= 334.0);
            }
            const vals = [7]f64{ ctx.stddev(z), jump / wm1, small / wm1, turn / wm2, round / wf, low / wf, edge / wf };
            for (0..7) |j| columns[j][i] = vals[j];
        }

        const nm1: f64 = @floatFromInt(n - 1);
        for (0..7) |i| {
            const col = columns[i];
            const m = feats.mean(col);
            try out.appendSlice(a, &.{
                m,
                ctx.stddev(col),
                col[n - 1] - col[0],
                feats.mean(col[n / 2 ..]) - feats.mean(col[0 .. n / 2]),
            });
            for (columns[i + 1 ..]) |b_col| {
                const u = feats.mean(b_col);
                var cov: f64 = 0.0;
                for (col, b_col) |cv, bv| cov += (cv - m) * (bv - u);
                try out.append(a, cov / nm1);
            }
        }
    }
    return out.toOwnedSlice(a);
}

fn transitionFeaturesAlloc(a: Allocator, x: []const i32) ![3][]f64 {
    const bins = try a.alloc(usize, x.len);
    defer a.free(bins);
    for (x, 0..) |v, i| bins[i] = @intCast(@divTrunc(v - 1, 71));

    const pairs = try a.alloc(f64, 100);
    errdefer a.free(pairs);
    @memset(pairs, 0.0);
    const triples = try a.alloc(f64, 125);
    errdefer a.free(triples);
    @memset(triples, 0.0);
    const moves = try a.alloc(f64, 24);
    errdefer a.free(moves);
    @memset(moves, 0.0);

    for (2..6) |lag| {
        const w = 1.0 / @as(f64, @floatFromInt(x.len - lag));
        for (lag..x.len) |i| {
            pairs[25 * (lag - 2) + 5 * bins[i - lag] + bins[i]] += w;
        }
    }
    const weight = 1.0 / @as(f64, @floatFromInt(x.len - 2));
    for (2..x.len) |i| {
        triples[25 * bins[i - 2] + 5 * bins[i - 1] + bins[i]] += weight;
        const da = x[i - 1] - x[i - 2];
        const db = x[i] - x[i - 1];
        var index: usize = 6 * @as(usize, @intCast(@divTrunc(feats.absI32(da) * 4, 355))) +
            @as(usize, @intCast(@divTrunc(feats.absI32(db) * 3, 355)));
        if (da * db < 0) index += 3;
        moves[index] += weight;
    }
    return .{ pairs, triples, moves };
}

fn summaryAlloc(a: Allocator, x: []const f64) ![]f64 {
    const n = x.len;
    const u = try a.alloc(f64, n);
    defer a.free(u);
    const q = try a.alloc(f64, n);
    defer a.free(q);
    for (x, 0..) |xv, i| {
        u[i] = (xv - 178.0) / 177.0;
        q[i] = @abs(u[i]);
    }
    const d = try ctx.differencesAlloc(a, x);
    defer a.free(d);
    const t = try ctx.reversalsAlloc(a, d);
    defer a.free(t);

    var q3_sum: f64 = 0.0;
    var q6_sum: f64 = 0.0;
    var gt75: usize = 0;
    var gt90: usize = 0;
    var odd: usize = 0;
    var mod5: usize = 0;
    var mod10: usize = 0;
    for (0..n) |i| {
        const q3 = q[i] * q[i] * q[i];
        q3_sum += q3;
        q6_sum += q3 * q3;
        if (q[i] > 0.75) gt75 += 1;
        if (q[i] > 0.9) gt90 += 1;
        const iv: usize = @intFromFloat(x[i]);
        if (iv % 2 == 1) odd += 1;
        if (iv % 5 == 0) mod5 += 1;
        if (iv % 10 == 0) mod10 += 1;
    }
    var consec_turn: usize = 0;
    for (0..t.len - 1) |i| {
        if (t[i] * t[i + 1] > 0.0) consec_turn += 1;
    }
    var abs_d_sum: f64 = 0.0;
    var le20: usize = 0;
    var gt200: usize = 0;
    var gt280: usize = 0;
    for (d) |dv| {
        const adv = @abs(dv);
        abs_d_sum += adv;
        if (adv <= 20.0) le20 += 1;
        if (adv > 200.0) gt200 += 1;
        if (adv > 280.0) gt280 += 1;
    }
    const nf: f64 = @floatFromInt(@max(@as(usize, 1), n));
    const nm1: f64 = @floatFromInt(@max(@as(usize, 1), n - 1));
    const out = try a.alloc(f64, 16);
    out[0..16].* = .{
        feats.mean(u),
        ctx.stddev(u),
        feats.mean(q),
        q3_sum / nf,
        q6_sum / nf,
        frac(gt75, n),
        frac(gt90, n),
        frac(odd, n),
        frac(mod5, n),
        frac(mod10, n),
        feats.mean(t),
        frac(consec_turn, t.len - 1),
        abs_d_sum / nm1 / 355.0,
        frac(le20, n - 1),
        frac(gt200, n - 1),
        frac(gt280, n - 1),
    };
    return out;
}

/// Builds the 20-block group descriptor from 3 answers (`sdk/go/rerank_sequence.go`).
pub fn describeGroupAlloc(a: Allocator, answers: []const []const i32, transitions: bool) !Descriptor {
    var lists: [20]std.ArrayList(f64) = @splat(.empty);
    errdefer for (&lists) |*l| l.deinit(a);

    var descriptions: [3][]f64 = @splat(&.{});
    defer for (descriptions) |desc| if (desc.len > 0) a.free(desc);

    for (answers, 0..) |x, i| {
        const v = try a.alloc(f64, x.len);
        defer a.free(v);
        for (x, 0..) |xi, j| v[j] = @floatFromInt(xi);

        descriptions[i] = try ctx.describeContextAlloc(a, v);
        var occ = try Occurrences.init(a, x);
        defer occ.deinit(a);
        const rm = try occ.ranksAlloc(a, x);
        defer a.free(rm.rank);
        defer a.free(rm.mid);

        const counts = feats.countNumbers(x);
        const parts = [15][]f64{
            try feats.hellingerFeatureAlloc(a, &counts),
            try feats.orderedBlockFeatureAlloc(a, x),
            try feats.positionKernelAlloc(a, x),
            try feats.sequenceFeaturesAlloc(a, x),
            try occ.recurrenceAlloc(a),
            try directionsAlloc(a, v),
            try rankFeaturesAlloc(a, rm.rank),
            try occ.coverageAlloc(a, v),
            try placementAlloc(a, x),
            try arithmeticAlloc(a, x),
            try motionAlloc(a, v, rm.mid),
            try neighborhoodAlloc(a, v),
            try occ.noveltyAlloc(a),
            try variationAlloc(a, v),
            try summaryAlloc(a, v),
        };
        defer for (parts) |part| a.free(part);
        for (parts, 0..) |row, j| try lists[j].appendSlice(a, row);

        if (transitions) {
            const tr = try transitionFeaturesAlloc(a, x);
            defer for (tr) |row| a.free(row);
            for (tr, 0..) |row, j| try lists[17 + j].appendSlice(a, row);
        }
    }

    const pairs = [3][2]usize{ .{ 0, 1 }, .{ 0, 2 }, .{ 1, 2 } };
    for (pairs) |pair| {
        const ov = try ctx.overlapAlloc(a, answers[pair[0]], answers[pair[1]]);
        defer a.free(ov);
        try lists[15].appendSlice(a, ov);
    }

    const dlen = descriptions[0].len;
    try lists[16].ensureTotalCapacity(a, dlen);
    for (0..dlen) |i| {
        const vals = [3]f64{ descriptions[0][i], descriptions[1][i], descriptions[2][i] };
        lists[16].appendAssumeCapacity(ctx.stddev(&vals));
    }

    var out: Descriptor = .{};
    errdefer out.deinit(a);
    for (&lists, 0..) |*l, j| {
        out.blocks[j] = try l.toOwnedSlice(a);
    }
    return out;
}
