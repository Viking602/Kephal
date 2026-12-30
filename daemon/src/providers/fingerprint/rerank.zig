//! Shortlist kernel reranker (`sdk/go/rerank.go`, MIT License, Ikaleio/dubias).
const std = @import("std");
const feats = @import("features.zig");
const seq = @import("rerank_sequence.zig");
const Allocator = std.mem.Allocator;

pub const Error = error{
    InvalidShortlist,
    NonFiniteRanking,
} || Allocator.Error;

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

const FittedBlock = struct {
    center: []f64,
    scale: []f64,
    pooled: [][]f64,
    weight: f64 = 0.0,
    radial: bool = false,

    fn deinit(self: *FittedBlock, a: Allocator) void {
        a.free(self.center);
        a.free(self.scale);
        for (self.pooled) |row| a.free(row);
        a.free(self.pooled);
    }

    fn poolAlloc(self: *const FittedBlock, a: Allocator, values: []const f64) ![]f64 {
        const width = self.center.len;
        const rows = values.len / width;
        const out = try a.alloc(f64, width);
        errdefer a.free(out);
        @memset(out, 0.0);
        const tmp = try a.alloc(f64, width);
        defer a.free(tmp);

        const rows_f: f64 = @floatFromInt(rows);
        for (0..rows) |i| {
            var length: f64 = 0.0;
            const row = values[i * width .. (i + 1) * width];
            for (row, 0..) |x, j| {
                const v = (x - self.center[j]) * self.scale[j];
                tmp[j] = v;
                length += v * v;
            }
            const factor = 1.0 / (@max(@sqrt(length), 1e-12) * rows_f);
            for (tmp, 0..) |v, j| {
                out[j] += v * factor;
            }
        }
        return out;
    }
};

fn fitBlockAlloc(a: Allocator, refs: []const *const seq.Descriptor, index: usize, weights: []const f64) !FittedBlock {
    const rows: usize = if (index == 16) 1 else 3;
    const width = refs[0].blocks[index].len / rows;
    const center = try a.alloc(f64, width);
    errdefer a.free(center);
    @memset(center, 0.0);
    const scale = try a.alloc(f64, width);
    errdefer a.free(scale);
    @memset(scale, 0.0);

    var mass: f64 = 0.0;
    for (refs, 0..) |r, i| {
        const wi = weights[i];
        mass += wi;
        for (0..rows) |k| {
            const slice = r.blocks[index][k * width .. (k + 1) * width];
            for (slice, 0..) |v, j| center[j] += wi * v;
        }
    }
    mass *= @floatFromInt(rows);
    for (center) |*c| c.* /= mass;

    for (refs, 0..) |r, i| {
        const wi = weights[i];
        for (0..rows) |k| {
            const slice = r.blocks[index][k * width .. (k + 1) * width];
            for (slice, 0..) |v, j| {
                const d = v - center[j];
                scale[j] += wi * (d * d);
            }
        }
    }
    for (scale) |*z| {
        const sd = @sqrt(z.* / mass);
        z.* = if (sd >= 1e-10) 1.0 / sd else 1.0;
    }

    var pooled = try a.alloc([]f64, refs.len);
    var built: usize = 0;
    errdefer {
        for (0..built) |i| a.free(pooled[i]);
        a.free(pooled);
    }
    const tmp_block = FittedBlock{ .center = center, .scale = scale, .pooled = &.{} };
    for (refs, 0..) |r, i| {
        pooled[i] = try tmp_block.poolAlloc(a, r.blocks[index]);
        built += 1;
    }
    return .{ .center = center, .scale = scale, .pooled = pooled };
}

fn kernelValue(linear: f64, local: f64, left: f64, right: f64) f64 {
    return 0.75 * linear + 0.25 * @exp(-@max(@as(f64, 0.0), left + right - 2.0 * local));
}

const ShortlistFit = struct {
    ids: []usize,
    counts: []usize,
    blocks: []FittedBlock,
    weights: []f64,
    roots: []f64,
    centers: []f64,
    norms: []f64,
    grand: f64 = 0.0,
    /// Flat n*n lower-triangular Cholesky matrix, or empty if singular.
    lower: []f64 = &.{},
    n: usize = 0,

    fn deinit(self: *ShortlistFit, a: Allocator) void {
        a.free(self.ids);
        a.free(self.counts);
        for (self.blocks) |*b| b.deinit(a);
        a.free(self.blocks);
        a.free(self.weights);
        a.free(self.roots);
        a.free(self.centers);
        a.free(self.norms);
        if (self.lower.len > 0) a.free(self.lower);
    }

    fn predictAlloc(self: *const ShortlistFit, a: Allocator, q: *const seq.Descriptor) ![]f64 {
        const n = self.n;
        const linear = try a.alloc(f64, n);
        defer a.free(linear);
        @memset(linear, 0.0);
        const local = try a.alloc(f64, n);
        defer a.free(local);
        @memset(local, 0.0);

        var norm: f64 = 0.0;
        for (self.blocks, 0..) |*b, k| {
            const qa = try b.poolAlloc(a, q.blocks[k]);
            defer a.free(qa);
            const target = if (b.radial) local else linear;
            if (b.radial) norm += b.weight * feats.dot(qa, qa);
            for (b.pooled, 0..) |p, j| {
                target[j] += b.weight * feats.dot(qa, p);
            }
        }
        for (0..n) |i| {
            linear[i] = kernelValue(linear[i], local[i], norm, self.norms[i]);
        }
        const center = feats.dot(linear, self.weights) / @as(f64, @floatFromInt(self.ids.len));
        const rhs = linear;
        for (0..n) |i| {
            const row = self.lower[i * n .. (i + 1) * n];
            const v = (rhs[i] - center - self.centers[i] + self.grand) * self.roots[i];
            rhs[i] = (v - feats.dot(row[0..i], rhs[0..i])) / row[i];
        }
        var i: usize = n;
        while (i > 0) {
            i -= 1;
            const row = self.lower[i * n .. (i + 1) * n];
            rhs[i] /= row[i];
            for (0..i) |j| {
                rhs[j] -= row[j] * rhs[i];
            }
        }
        const out = try a.alloc(f64, self.counts.len);
        var start: usize = 0;
        for (self.counts, 0..) |c, idx| {
            out[idx] = feats.dot(rhs[start .. start + c], self.roots[start .. start + c]);
            start += c;
        }
        return out;
    }
};

fn fitShortlistAlloc(a: Allocator, ids: []const usize, counts: []const usize, refs: []const *const seq.Descriptor, transitions: bool) !*ShortlistFit {
    const n = refs.len;
    const f = try a.create(ShortlistFit);
    errdefer a.destroy(f);

    const ids_copy = try a.dupe(usize, ids);
    errdefer a.free(ids_copy);
    const counts_copy = try a.dupe(usize, counts);
    errdefer a.free(counts_copy);
    const weights = try a.alloc(f64, n);
    errdefer a.free(weights);
    const roots = try a.alloc(f64, n);
    errdefer a.free(roots);
    const normalization = try a.alloc(f64, n);
    defer a.free(normalization);
    const centers = try a.alloc(f64, n);
    errdefer a.free(centers);
    const norms = try a.alloc(f64, n);
    errdefer a.free(norms);

    var pos: usize = 0;
    for (counts) |c| {
        const w = 1.0 / @as(f64, @floatFromInt(c));
        const r = @sqrt(w);
        for (0..c) |_| {
            weights[pos] = w;
            roots[pos] = r;
            normalization[pos] = if (transitions) w else 1.0;
            pos += 1;
        }
    }

    const linear = try a.alloc(f64, n * n);
    errdefer a.free(linear);
    @memset(linear, 0.0);
    const local = try a.alloc(f64, n * n);
    defer a.free(local);
    @memset(local, 0.0);

    const context_blocks: usize = if (transitions) 10 else 7;
    const total_blocks = 10 + context_blocks;
    const blocks = try a.alloc(FittedBlock, total_blocks);
    var built_blocks: usize = 0;
    errdefer {
        for (0..built_blocks) |bi| blocks[bi].deinit(a);
        a.free(blocks);
    }

    const base_w = [5]f64{ 0.48, 0.12, 0.1, 0.1, 0.2 };
    for (0..total_blocks) |index| {
        var block = try fitBlockAlloc(a, refs, index, normalization);
        var target = linear;
        if (index < 5) {
            block.weight = 0.6 * base_w[index];
        } else if (index >= 10 and index <= 14) {
            block.weight = 0.2;
            block.radial = true;
            target = local;
        } else {
            block.weight = 0.4 / @as(f64, @floatFromInt(context_blocks));
        }
        for (block.pooled, 0..) |x, i| {
            for (block.pooled[0 .. i + 1], 0..) |y, j| {
                target[i * n + j] += block.weight * feats.dot(x, y);
            }
        }
        blocks[index] = block;
        built_blocks += 1;
    }

    for (0..n) |i| {
        norms[i] = local[i * n + i];
        for (0..i + 1) |j| {
            const v = kernelValue(linear[i * n + j], local[i * n + j], norms[i], norms[j]);
            linear[i * n + j] = v;
            linear[j * n + i] = v;
        }
    }

    const classes: f64 = @floatFromInt(ids.len);
    for (0..n) |i| {
        centers[i] = feats.dot(linear[i * n .. (i + 1) * n], weights) / classes;
    }
    const grand = feats.dot(centers, weights) / classes;

    var trace: f64 = 0.0;
    for (0..n) |i| {
        for (0..i + 1) |j| {
            linear[i * n + j] = (linear[i * n + j] - centers[i] - centers[j] + grand) * roots[i] * roots[j];
        }
        trace += linear[i * n + i];
    }

    const penalty = 0.1 * trace / @as(f64, @floatFromInt(n));
    var cholesky_ok = true;
    outer: for (0..n) |i| {
        linear[i * n + i] += penalty;
        for (0..i + 1) |j| {
            const v = linear[i * n + j] - feats.dot(linear[i * n .. i * n + j], linear[j * n .. j * n + j]);
            if (i == j) {
                if (v <= 0.0) {
                    cholesky_ok = false;
                    break :outer;
                }
                linear[i * n + j] = @sqrt(v);
            } else {
                linear[i * n + j] = v / linear[j * n + j];
            }
        }
    }

    var lower_out: []f64 = linear;
    if (!cholesky_ok) {
        a.free(linear);
        lower_out = &.{};
    }

    f.* = .{
        .ids = ids_copy,
        .counts = counts_copy,
        .blocks = blocks,
        .weights = weights,
        .roots = roots,
        .centers = centers,
        .norms = norms,
        .grand = grand,
        .lower = lower_out,
        .n = n,
    };
    return f;
}

fn unpackGroupsAlloc(a: Allocator, words_in: []const f64, transitions: bool) Error![]seq.Descriptor {
    var words = words_in;
    if (words.len == 0 or words[0] < 1.0 or words[0] > 1024.0 or @trunc(words[0]) != words[0]) {
        return error.InvalidShortlist;
    }
    const group_count: usize = @intFromFloat(words[0]);
    words = words[1..];

    const groups = try a.alloc(seq.Descriptor, group_count);
    var built: usize = 0;
    errdefer {
        for (0..built) |gi| groups[gi].deinit(a);
        a.free(groups);
    }

    var ans_buf: [3]std.ArrayList(i32) = @splat(.empty);
    defer for (&ans_buf) |*ab| ab.deinit(a);

    for (0..group_count) |i| {
        for (0..3) |j| {
            if (words.len == 0 or words[0] < 80.0 or words[0] > @as(f64, @floatFromInt(words.len - 1)) or @trunc(words[0]) != words[0]) {
                return error.InvalidShortlist;
            }
            const n: usize = @intFromFloat(words[0]);
            words = words[1..];
            ans_buf[j].clearRetainingCapacity();
            try ans_buf[j].ensureTotalCapacity(a, n);
            for (words[0..n]) |x| {
                if (x < 1.0 or x > 355.0 or @trunc(x) != x) return error.InvalidShortlist;
                ans_buf[j].appendAssumeCapacity(@intFromFloat(x));
            }
            words = words[n..];
        }
        const slices = [3][]const i32{ ans_buf[0].items, ans_buf[1].items, ans_buf[2].items };
        groups[i] = try seq.describeGroupAlloc(a, &slices, transitions);
        built += 1;
    }
    if (words.len != 0) return error.InvalidShortlist;
    return groups;
}

const ClassSlot = struct {
    loaded: bool = false,
    failed: bool = false,
    groups: []seq.Descriptor = &.{},
};

pub const Shortlist = struct {
    a: Allocator,
    packed_refs: []const []const f64,
    transitions: bool,
    mu: std.Io.Mutex = .init,
    slots: []ClassSlot,
    last: ?*ShortlistFit = null,

    pub fn init(a: Allocator, packed_refs: []const []const f64, transitions: bool) !*Shortlist {
        const s = try a.create(Shortlist);
        errdefer a.destroy(s);
        const slots = try a.alloc(ClassSlot, packed_refs.len);
        @memset(slots, .{});
        s.* = .{
            .a = a,
            .packed_refs = packed_refs,
            .transitions = transitions,
            .slots = slots,
        };
        return s;
    }

    pub fn deinit(self: *Shortlist) void {
        if (self.last) |fit| {
            fit.deinit(self.a);
            self.a.destroy(fit);
        }
        for (self.slots) |*slot| {
            if (slot.loaded) {
                for (slot.groups) |*g| g.deinit(self.a);
                self.a.free(slot.groups);
            }
        }
        self.a.free(self.slots);
        self.a.destroy(self);
    }

    fn ensureClassLocked(self: *Shortlist, id: usize) Error![]const seq.Descriptor {
        const slot = &self.slots[id];
        if (slot.loaded) return slot.groups;
        if (slot.failed) return error.InvalidShortlist;
        slot.groups = unpackGroupsAlloc(self.a, self.packed_refs[id], self.transitions) catch |err| {
            if (err == error.InvalidShortlist) slot.failed = true;
            return err;
        };
        slot.loaded = true;
        return slot.groups;
    }

    pub fn adjust(self: *Shortlist, work_a: Allocator, scores: []f64, answers: []const []const i32) Error!void {
        for (answers) |ans| {
            if (ans.len < 80) return;
        }
        if (scores.len < 2) return error.InvalidShortlist;

        const order = try work_a.alloc(usize, scores.len);
        defer work_a.free(order);
        for (order, 0..) |*o, i| o.* = i;
        std.mem.sort(usize, order, scores, struct {
            fn gt(sc: []const f64, a_idx: usize, b_idx: usize) bool {
                if (sc[a_idx] != sc[b_idx]) return sc[a_idx] > sc[b_idx];
                return a_idx < b_idx;
            }
        }.gt);
        const top = order[0..@min(@as(usize, 4), order.len)];

        // Compute query descriptor outside the lock.
        var query_desc = try seq.describeGroupAlloc(work_a, answers, self.transitions);
        defer query_desc.deinit(work_a);

        self.mu.lockUncancelable(io());
        defer self.mu.unlock(io());

        const cache_hit = if (self.last) |fit| std.mem.eql(usize, fit.ids, top) else false;
        if (!cache_hit) {
            var counts: [4]usize = undefined;
            var total_refs: usize = 0;
            for (top, 0..) |id, i| {
                const groups = try self.ensureClassLocked(id);
                counts[i] = groups.len;
                total_refs += groups.len;
            }
            if (total_refs > 1024) return error.InvalidShortlist;

            const refs = try work_a.alloc(*const seq.Descriptor, total_refs);
            defer work_a.free(refs);
            var pos: usize = 0;
            for (top) |id| {
                for (self.slots[id].groups) |*g| {
                    refs[pos] = g;
                    pos += 1;
                }
            }
            const next_fit = try fitShortlistAlloc(self.a, top, counts[0..top.len], refs, self.transitions);
            if (self.last) |old| {
                old.deinit(self.a);
                self.a.destroy(old);
            }
            self.last = next_fit;
        }

        const fit = self.last.?;
        if (fit.lower.len == 0) return;

        const delta = try fit.predictAlloc(work_a, &query_desc);
        defer work_a.free(delta);
        for (top, 0..) |id, i| {
            scores[id] += delta[i];
            if (!std.math.isFinite(scores[id])) return error.NonFiniteRanking;
        }
    }
};
