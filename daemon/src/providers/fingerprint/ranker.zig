//! Ranking, calibration, sequence-shape gate, and analysis (`sdk/go/ranker.go` + `sdk/go/analysis.go`).
//! MIT License, Ikaleio/dubias.
const std = @import("std");
const types = @import("types.zig");
const feats = @import("features.zig");
const codec = @import("codec.zig");
const Allocator = std.mem.Allocator;

pub const max_safe_integer: usize = (@as(usize, 1) << 53) - 1;

pub const ScoreError = error{
    InvalidOutputs,
    ScoringFailed,
    NonFiniteRanking,
} || Allocator.Error;

fn normalizeAlloc(a: Allocator, v: []const f64) ![]f64 {
    const n = @max(@sqrt(feats.dot(v, v)), 1e-12);
    const out = try a.alloc(f64, v.len);
    for (v, 0..) |x, i| out[i] = x / n;
    return out;
}

fn zscoreAlloc(a: Allocator, v: []const f64) ![]f64 {
    const m = feats.mean(v);
    var variance: f64 = 0.0;
    for (v) |x| variance += (x - m) * (x - m);
    const s = @max(@sqrt(variance / @as(f64, @floatFromInt(v.len))), 1e-12);
    const out = try a.alloc(f64, v.len);
    for (v, 0..) |x, i| out[i] = (x - m) / s;
    return out;
}

fn columnMeanAlloc(a: Allocator, rows: []const []const f64) ![]f64 {
    const cols = rows[0].len;
    const out = try a.alloc(f64, cols);
    const rf: f64 = @floatFromInt(rows.len);
    for (0..cols) |i| {
        var s: f64 = 0.0;
        for (rows) |row| s += row[i];
        out[i] = s / rf;
    }
    return out;
}

fn medianAlloc(a: Allocator, values: []const f64) !f64 {
    const v = try a.dupe(f64, values);
    defer a.free(v);
    std.mem.sort(f64, v, {}, struct {
        fn lt(_: void, x: f64, y: f64) bool {
            return x < y;
        }
    }.lt);
    const i = v.len / 2;
    if (v.len % 2 == 1) return v[i];
    return (v[i - 1] + v[i]) / 2.0;
}

const Blocks = struct {
    h: []f64,
    o: []f64,

    fn deinit(self: Blocks, a: Allocator) void {
        a.free(self.h);
        a.free(self.o);
    }
};

fn blocksAlloc(a: Allocator, numbers: []const i32) !Blocks {
    const counts = feats.countNumbers(numbers);
    const h = try feats.hellingerFeatureAlloc(a, &counts);
    errdefer a.free(h);
    const o = try feats.orderedBlockFeatureAlloc(a, numbers);
    return .{ .h = h, .o = o };
}

const block_scales = [2]f64{ @sqrt(0.75), @sqrt(0.25) };

fn transformAlloc(a: Allocator, b: Blocks, p: []const feats.MeanScale) ![]f64 {
    const slices = [2][]const f64{ b.h, b.o };
    var out = try std.ArrayList(f64).initCapacity(a, b.h.len + b.o.len);
    errdefer out.deinit(a);
    for (slices, 0..) |v, j| {
        const scaled = try a.alloc(f64, v.len);
        defer a.free(scaled);
        for (v, 0..) |x, i| scaled[i] = (x - p[j].mean[i]) / p[j].scale[i];
        const norm = try normalizeAlloc(a, scaled);
        defer a.free(norm);
        for (norm) |x| out.appendAssumeCapacity(x * block_scales[j]);
    }
    return out.toOwnedSlice(a);
}

fn centeredAlloc(a: Allocator, v: []const f64, p: *const codec.FeatureBank) ![]f64 {
    const out = try a.alloc(f64, v.len);
    for (v, 0..) |x, i| out[i] = (x - p.feature_mean[i]) / p.feature_scale[i];
    return out;
}

fn subtractAlloc(a: Allocator, v: []const f64, basis: []const []const f64) ![]f64 {
    const coeffs = try a.alloc(f64, basis.len);
    defer a.free(coeffs);
    for (basis, 0..) |row, j| coeffs[j] = feats.dot(v, row);
    const out = try a.alloc(f64, v.len);
    for (v, 0..) |x, i| {
        var s: f64 = 0.0;
        for (basis, 0..) |row, j| s += coeffs[j] * row[i];
        out[i] = x - s;
    }
    return out;
}

fn nearest(x: []const f64, references: []const []const f64, norms: []const f64, scratch: []f64) f64 {
    const xx = feats.dot(x, x);
    for (references, 0..) |r, i| {
        scratch[i] = @max(@as(f64, 0.0), xx + norms[i] - 2.0 * feats.dot(x, r));
    }
    std.mem.sort(f64, scratch, {}, struct {
        fn lt(_: void, a_val: f64, b_val: f64) bool {
            return a_val < b_val;
        }
    }.lt);
    const k = @min(@as(usize, 7), scratch.len);
    var s: f64 = 0.0;
    for (scratch[0..k]) |d| s += d;
    return s / @as(f64, @floatFromInt(k));
}

fn baselineAlloc(a: Allocator, d: *const codec.DetectorData, b: Blocks) ![]f64 {
    const h = &d.hellinger;
    const o = &d.ordered_blocks;

    const h_cent = try centeredAlloc(a, b.h, h);
    defer a.free(h_cent);
    const h_sub = try subtractAlloc(a, h_cent, h.nuisance_basis);
    defer a.free(h_sub);
    const h_unit = try normalizeAlloc(a, h_sub);
    defer a.free(h_unit);

    const o_cent = try centeredAlloc(a, b.o, o);
    defer a.free(o_cent);
    const raw = try normalizeAlloc(a, o_cent);
    defer a.free(raw);
    const o_sub = try subtractAlloc(a, o_cent, o.nuisance_basis);
    defer a.free(o_sub);
    const projected = try normalizeAlloc(a, o_sub);
    defer a.free(projected);

    const n = o.centroids.len;
    const marginal = try a.alloc(f64, h.centroids.len);
    defer a.free(marginal);
    const templates = try a.alloc(f64, n);
    defer a.free(templates);
    const nuisance = try a.alloc(f64, n);
    defer a.free(nuisance);

    for (h.centroids, 0..) |row, i| marginal[i] = feats.dot(h_unit, row);
    for (o.centroids, 0..) |row, i| {
        var best: f64 = -std.math.inf(f64);
        for (o.environment_centroids) |rows| {
            best = @max(best, feats.dot(raw, rows[i]));
        }
        templates[i] = best;
        nuisance[i] = feats.dot(projected, row);
    }

    const tz = try zscoreAlloc(a, templates);
    defer a.free(tz);
    const nz = try zscoreAlloc(a, nuisance);
    defer a.free(nz);
    const mixed = try a.alloc(f64, n);
    defer a.free(mixed);
    for (0..n) |i| mixed[i] = 0.5 * tz[i] + 0.5 * nz[i];

    const ordered = try zscoreAlloc(a, mixed);
    defer a.free(ordered);
    const mz = try zscoreAlloc(a, marginal);
    defer a.free(mz);

    const out = try a.alloc(f64, mz.len);
    for (mz, 0..) |v, i| out[i] = 0.5 * v + 0.5 * ordered[i];
    return out;
}

pub fn rankNumbersAlloc(a: Allocator, d: *codec.DetectorData, numbers: []const []const i32) ![]f64 {
    const k_len = numbers.len;
    var ax = try a.alloc([]f64, k_len);
    var lda = try a.alloc([]f64, k_len);
    var baselines = try a.alloc([]f64, k_len);
    var positional = try a.alloc([]f64, k_len);
    var built: usize = 0;
    defer {
        for (0..built) |k| {
            a.free(ax[k]);
            a.free(lda[k]);
            a.free(baselines[k]);
            a.free(positional[k]);
        }
        a.free(ax);
        a.free(lda);
        a.free(baselines);
        a.free(positional);
    }

    for (numbers, 0..) |nums, k| {
        const full = try blocksAlloc(a, nums);
        defer full.deinit(a);
        const ax_k = try transformAlloc(a, full, d.full_params);
        errdefer a.free(ax_k);

        const head_blk = try blocksAlloc(a, nums[0..@min(@as(usize, 128), nums.len)]);
        defer head_blk.deinit(a);
        const hx = try transformAlloc(a, head_blk, d.head_params);
        defer a.free(hx);

        const raw_scores = try a.alloc(f64, d.lda_weights.len);
        defer a.free(raw_scores);
        for (d.lda_weights, 0..) |row, i| raw_scores[i] = feats.dot(row, hx) + d.lda_bias[i];
        const lda_k = try zscoreAlloc(a, raw_scores);
        errdefer a.free(lda_k);

        const base_k = try baselineAlloc(a, d, full);
        errdefer a.free(base_k);

        const pos_raw = try feats.positionalDecisionAlloc(a, nums, &d.positional);
        defer a.free(pos_raw);
        const pos_k = try zscoreAlloc(a, pos_raw);

        ax[k] = ax_k;
        lda[k] = lda_k;
        baselines[k] = base_k;
        positional[k] = pos_k;
        built += 1;
    }

    const lda_mean = try columnMeanAlloc(a, lda);
    defer a.free(lda_mean);
    const l = try zscoreAlloc(a, lda_mean);
    defer a.free(l);

    const near_raw = try a.alloc(f64, d.references.len);
    defer a.free(near_raw);
    const distances = try a.alloc(f64, k_len);
    defer a.free(distances);
    var scratch: std.ArrayList(f64) = .empty;
    defer scratch.deinit(a);
    for (d.references, 0..) |ref, m| {
        try scratch.resize(a, ref.len);
        for (ax, 0..) |x, k| {
            distances[k] = -nearest(x, ref, d.reference_norms[m], scratch.items);
        }
        near_raw[m] = try medianAlloc(a, distances);
    }
    const near = try zscoreAlloc(a, near_raw);
    defer a.free(near);

    const base_mean = try columnMeanAlloc(a, baselines);
    defer a.free(base_mean);
    const base = try zscoreAlloc(a, base_mean);
    defer a.free(base);

    const freq_raw = try a.alloc(f64, l.len);
    defer a.free(freq_raw);
    for (l, 0..) |x, i| freq_raw[i] = 0.5 * x + 0.25 * near[i] + 0.25 * base[i];
    const frequency = try zscoreAlloc(a, freq_raw);
    defer a.free(frequency);

    const pos_mean = try columnMeanAlloc(a, positional);
    defer a.free(pos_mean);
    const pos = try zscoreAlloc(a, pos_mean);
    defer a.free(pos);

    const ranking = try a.alloc(f64, frequency.len);
    errdefer a.free(ranking);
    for (frequency, 0..) |x, i| {
        ranking[i] = (d.blend_frequency * x) + (d.blend_positional * pos[i]);
        if (!std.math.isFinite(ranking[i])) return error.NonFiniteRanking;
    }

    if (d.rerank) |rr| {
        if (numbers.len == 3) {
            rr.adjust(a, ranking, numbers) catch return error.ScoringFailed;
        }
    }
    return ranking;
}

pub fn calibrateAlloc(a: Allocator, d: *const codec.DetectorData, ranking: []const f64) !?[]f64 {
    const head = d.calibration orelse return null;
    const b = head.binding orelse return null;
    if (!std.mem.eql(u8, head.schema, "shared-confidence-v2") or
        !std.mem.eql(u8, head.method, "ranking-temperature") or
        std.math.isNan(head.tau) or head.tau < 0.001 or head.tau > 1000.0 or
        !std.mem.eql(u8, b.base_sha256, d.base_sha256) or
        !std.mem.eql(u8, b.reference_sha256, d.source_reference_sha256) or
        b.model_ids.len != ranking.len or ranking.len != d.model_ids.len)
    {
        return null;
    }
    for (b.model_ids, d.model_ids) |lhs, rhs| {
        if (!std.mem.eql(u8, lhs, rhs)) return null;
    }
    const logits = try a.alloc(f64, ranking.len);
    var maximum: f64 = -std.math.inf(f64);
    for (ranking, 0..) |score, i| {
        logits[i] = head.tau * score;
        maximum = @max(maximum, logits[i]);
    }
    var sum: f64 = 0.0;
    for (logits) |*v| {
        v.* = @exp(v.* - maximum);
        sum += v.*;
    }
    for (logits) |*v| v.* /= sum;
    return logits;
}

fn nearbyPairShare(numbers: []const i32) f64 {
    var close: usize = 0;
    var pairs: usize = 0;
    for (1..4) |lag| {
        for (lag..numbers.len) |i| {
            if (feats.absI32(numbers[i] - numbers[i - lag]) <= 20) close += 1;
            pairs += 1;
        }
    }
    return @as(f64, @floatFromInt(close)) / @as(f64, @floatFromInt(pairs));
}

pub fn sequenceShapeAlloc(a: Allocator, numbers: []const []const i32, has_rerank: bool) !types.Sequence {
    const autocorr_lim: f64 = -0.23;
    const small_step_lim: f64 = 0.05;
    const nearby_lim: f64 = if (has_rerank) 0.085 else 0.07;

    const autocorrs = try a.alloc(f64, numbers.len);
    defer a.free(autocorrs);
    const small_steps = try a.alloc(f64, numbers.len);
    defer a.free(small_steps);
    const nearby_pairs = try a.alloc(f64, numbers.len);
    defer a.free(nearby_pairs);

    for (numbers, 0..) |n, k| {
        nearby_pairs[k] = nearbyPairShare(n);
        const values = try a.alloc(f64, n.len);
        defer a.free(values);
        for (n, 0..) |v, i| values[i] = @floatFromInt(v);
        const m = feats.mean(values);
        var variance: f64 = 0.0;
        for (values) |x| variance += (x - m) * (x - m);
        variance /= @as(f64, @floatFromInt(values.len));

        const steps = n.len - 1;
        const sf: f64 = @floatFromInt(steps);
        var cov: f64 = 0.0;
        var small: f64 = 0.0;
        for (0..steps) |i| {
            cov += (values[i + 1] - m) * (values[i] - m);
            if (feats.absI32(n[i + 1] - n[i]) <= 20) small += 1.0;
        }
        autocorrs[k] = if (variance != 0.0) cov / sf / variance else 1.0;
        small_steps[k] = small / sf;
    }

    const ac = try medianAlloc(a, autocorrs);
    const ss = try medianAlloc(a, small_steps);
    const np = try medianAlloc(a, nearby_pairs);
    return .{
        .autocorrelation = ac,
        .small_step_share = ss,
        .model_like = ac <= autocorr_lim or ss <= small_step_lim or np <= nearby_lim,
    };
}

/// Scores prepared outputs into `ar` (caller owns the arena).
pub fn scoreAlloc(ar: Allocator, bank: *const types.Bank, det: *codec.DetectorData, outputs: []const types.Output, strict: bool) ScoreError!types.Analysis {
    const models = bank.models;
    const scored = try ar.alloc([]const i32, outputs.len);
    const diagnostics = try ar.alloc(types.Diagnostic, outputs.len);
    var accepted: std.ArrayList([]const i32) = .empty;

    for (outputs, 0..) |output, i| {
        const parsed = try feats.parseNumbersAlloc(ar, output.text);
        const minimum = feats.minimumNumbers(output.expected_count);
        const ok = parsed.len >= minimum;
        diagnostics[i] = .{
            .index = i,
            .parsed_numbers = parsed.len,
            .minimum_numbers = minimum,
            .accepted = ok,
            .raw_out_of_range_count = feats.rawOutOfRange(output.text),
        };
        scored[i] = feats.requestedNumbers(parsed, output.expected_count);
        if (ok) try accepted.append(ar, scored[i]);
    }

    const used = accepted.items.len;
    var out = types.Analysis{
        .results = &.{},
        .probability_status = "unavailable",
        .used_outputs = used,
        .diagnostics = diagnostics,
        .method = "shared-detector-v2",
        .model_version = .{ .base_sha256 = det.base_sha256 },
        .evidence = .{ .insufficient = true },
    };
    if (used > 0) {
        out.sequence = try sequenceShapeAlloc(ar, accepted.items, det.rerank != null);
    }

    if (!strict and used > 0 and used < 3 and outputs.len <= 3) {
        if (!out.sequence.?.model_like) {
            setNotModel(&out);
            return out;
        }
        out.decision = "partial";
        out.method = "shared-ranker-partial-v1";
        try fillRanking(ar, &out, det, models, accepted.items);
        out.evidence.label = "Partial sample ranking";
        out.evidence.reason = try std.fmt.allocPrint(ar, "Ranked {d} valid sample{s}. Confidence requires three valid samples.", .{ used, if (used == 1) "" else "s" });
        out.evidence.method = "partial-sample-ranking";
        return out;
    }

    if (outputs.len != 3 or used != 3) {
        out.decision = "unscorable";
        out.prediction_name = "Not scored";
        out.evidence.label = "Not enough valid samples";
        out.evidence.reason = try std.fmt.allocPrint(ar, "Received {d}/3 valid samples. Three valid samples are required.", .{used});
        out.evidence.method = "complete-three-answers";
        return out;
    }

    if (!out.sequence.?.model_like) {
        setNotModel(&out);
        return out;
    }

    out.decision = "scored";
    try fillRanking(ar, &out, det, models, scored);
    if (out.calibration != null) {
        out.evidence.label = "Calibrated ranking";
        out.evidence.reason = "Confidence is a closed-set probability within the reference bank.";
        out.evidence.method = "reference-calibrated-ranking";
    } else {
        out.evidence.label = "Uncalibrated ranking";
        out.evidence.reason = "The confidence calibration does not match this detector. Confidence is unavailable.";
        out.evidence.method = "uncalibrated-ranking";
    }
    return out;
}

fn setNotModel(out: *types.Analysis) void {
    out.decision = "not_model";
    out.prediction_name = "Not a model reply";
    out.evidence.label = "Not like a language model reply";
    out.evidence.reason = "Consecutive numbers change differently from the language-model replies in the reference bank. Program-generated, sorted or shuffled numbers often do this. No ranking was produced.";
    out.evidence.method = "sequence-shape";
}

fn fillRanking(
    ar: Allocator,
    out: *types.Analysis,
    det: *codec.DetectorData,
    models: []const types.BankModel,
    numbers: []const []const i32,
) ScoreError!void {
    const ranking = rankNumbersAlloc(ar, det, numbers) catch return error.ScoringFailed;
    const probabilities = if (std.mem.eql(u8, out.decision, "scored"))
        try calibrateAlloc(ar, det, ranking)
    else
        null;

    const order = try ar.alloc(usize, det.model_ids.len);
    for (order, 0..) |*o, i| o.* = i;
    std.mem.sort(usize, order, ranking, struct {
        fn gt(rk: []const f64, x: usize, y: usize) bool {
            if (rk[x] != rk[y]) return rk[x] > rk[y];
            return x < y;
        }
    }.gt);

    const results = try ar.alloc(types.AnalysisResult, order.len);
    for (order, 0..) |idx, k| {
        const m = models[idx];
        results[k] = .{
            .model = det.model_ids[idx],
            .display_name = m.display_name,
            .family = m.family,
            .family_name = m.family_name,
            .score = ranking[idx],
            .probability = if (probabilities) |probs| probs[idx] else null,
        };
    }
    out.results = results;
    const first = order[0];
    out.prediction = results[0].model;
    out.prediction_name = results[0].display_name;
    out.family_prediction = models[first].family;
    out.family_prediction_name = models[first].family_name;
    out.ranking_score = ranking[first];
    if (probabilities != null) {
        const c = det.calibration.?;
        out.probability = results[0].probability;
        out.probability_status = "reference_calibrated";
        out.probability_scope = "reference-closed-set";
        out.calibration = .{
            .method = c.method,
            .run = c.calibration_run,
            .tau = c.tau,
            .sha256 = det.calibration_sha256,
        };
    }
}

/// Public Analyze entry matching `sdk/go/lmfpd.go` `(*Detector).Analyze`.
pub fn analyzeAlloc(ar: Allocator, bank: *const types.Bank, det: *codec.DetectorData, outputs: []const types.Output, strict: bool) ScoreError!types.Analysis {
    if (outputs.len < 1 or outputs.len > 3) return error.InvalidOutputs;
    const prepared = try ar.alloc(types.Output, outputs.len);
    for (outputs, 0..) |output, i| {
        if (output.expected_count == 0 or output.expected_count > max_safe_integer) return error.InvalidOutputs;
        const numbers = try feats.parseNumbersAlloc(ar, output.text);
        var text = output.text;
        if (!strict and numbers.len > output.expected_count) {
            text = try feats.joinNumbersAlloc(ar, numbers[0..output.expected_count]);
        }
        if (numbers.len < feats.minimumNumbers(output.expected_count)) {
            text = "";
        }
        prepared[i] = .{ .text = text, .expected_count = output.expected_count };
    }
    return scoreAlloc(ar, bank, det, prepared, strict);
}
