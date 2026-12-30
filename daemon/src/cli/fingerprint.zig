//! `kephal fingerprint`: detect the underlying language model behind an API endpoint
//! or saved Kephal model provider using the pure-Zig Dubias (`lmfpd`) engine.
const std = @import("std");
const cli = @import("registry.zig");
const args = @import("args.zig");
const fp = @import("../providers/fingerprint/mod.zig");
const Allocator = std.mem.Allocator;

const Flag = args.Flag;

pub const commands = [_]cli.Command{
    .{ .command = "fingerprint", .run = run },
};

pub const subs = [_]args.Sub{
    .{
        .path = "fingerprint",
        .flags = &fingerprint_flags,
        .run = cmdRun,
        .args = "",
        .min_args = 0,
        .max_args = 0,
        .usage = "usage: kephal fingerprint [--provider ID | --base-url URL] --model MODEL [--api API] [--api-key KEY] [--effort LEVEL] [--tier TIER] [--count 1..3] [--strict] [--no-stream] [--data-dir-override DIR] [--json]",
        .help = "Identify the language model behind an API endpoint or saved provider using Dubias (lmfpd) statistical fingerprinting.",
    },
};

pub const fingerprint_flags = [_]Flag{
    .{ .flag = "--provider", .short = "-p", .value = true },
    .{ .flag = "--model", .short = "-m", .value = true },
    .{ .flag = "--base-url", .short = "-b", .value = true },
    .{ .flag = "--api-key", .short = "-k", .value = true },
    .{ .flag = "--api", .value = true },
    .{ .flag = "--effort", .short = "-e", .value = true },
    .{ .flag = "--tier", .value = true },
    .{ .flag = "--count", .short = "-n", .value = true },
    .{ .flag = "--strict" },
    .{ .flag = "--no-stream" },
    .{ .flag = "--data-dir-override", .value = true },
    .{ .flag = "--json" },
};

fn run(ctx: *const cli.Ctx) anyerror!u8 {
    return args.runSub(ctx, subs[0], ctx.args);
}

fn isTerminalPhase(phase: []const u8) bool {
    return std.mem.eql(u8, phase, "done") or
        std.mem.eql(u8, phase, "failed") or
        std.mem.eql(u8, phase, "cancelled");
}

fn printSummary(out: *std.Io.Writer, st: fp.JobStatus) !void {
    try out.print("Model Fingerprint Detection ({s} · {s})\n", .{
        if (st.provider_id.len > 0) st.provider_id else "direct",
        st.model,
    });
    if (st.built_at.len > 0) {
        try out.print("Reference bank: {d} models ({s})\n", .{ st.reference_models, st.built_at });
    }
    try out.print("Phase: {s}", .{st.phase});
    if (st.decision.len > 0) try out.print("  Decision: {s}", .{st.decision});
    try out.writeAll("\n");

    if (st.prediction_name.len > 0) {
        try out.print("Top match: {s} ({s})", .{ st.prediction_name, st.family_prediction_name });
        if (st.probability) |prob| {
            try out.print("  Confidence: {d:.1}%", .{prob * 100.0});
        }
        if (st.ranking_score) |sc| {
            try out.print("  Score: {d:.3}", .{sc});
        }
        try out.writeAll("\n");
    }
    if (st.evidence_reason.len > 0) {
        try out.print("Evidence: {s}\n", .{st.evidence_reason});
    }
    if (st.@"error".len > 0) {
        try out.print("Error: {s}\n", .{st.@"error"});
    }

    if (st.samples.len > 0) {
        try out.writeAll("\nSamples:\n");
        for (st.samples) |s| {
            try out.print("  #{d}  {s:<10}  {d}/{d}", .{ s.index + 1, s.state, s.count, s.expected_count });
            if (s.first_byte_ms) |ttft| try out.print("  ttft={d}ms", .{ttft});
            if (s.response_model.len > 0) try out.print("  response_model={s}", .{s.response_model});
            if (s.@"error".len > 0) try out.print("  err={s}", .{s.@"error"});
            try out.writeAll("\n");
        }
    }

    if (st.candidates.len > 0) {
        try out.writeAll("\nTop candidates:\n");
        const limit = @min(@as(usize, 5), st.candidates.len);
        for (st.candidates[0..limit], 0..) |cand, i| {
            try out.print("  {d}. {s:<28} ({s:<10})  score={d:.3}", .{ i + 1, cand.display_name, cand.family_name, cand.score });
            if (cand.probability) |prob| try out.print("  prob={d:5.1}%", .{prob * 100.0});
            try out.writeAll("\n");
        }
        try out.writeAll("\nNote: Dubias ranks only models in its reference bank; verify across multiple rounds.\n");
    }
}

fn cmdRun(c: *args.Call) anyerror!u8 {
    const ctx = c.ctx;
    const a = ctx.a;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();

    const provider_id = c.p.get("--provider");
    const model = c.p.get("--model");
    const base_url = c.p.get("--base-url");
    const api_key = c.p.get("--api-key");
    const api = c.p.get("--api");
    const effort = c.p.get("--effort");
    const tier = c.p.get("--tier");
    const count_str = c.p.get("--count");
    const strict = c.p.has("--strict");
    const no_stream = c.p.has("--no-stream");
    const data_override = c.p.get("--data-dir-override");
    const as_json = c.p.has("--json");

    if (model.len == 0) args.fail("--model is required", .{});
    if (provider_id.len == 0 and base_url.len == 0) args.fail("either --provider or --base-url is required", .{});

    var count: usize = 3;
    if (count_str.len > 0) {
        count = std.fmt.parseInt(usize, count_str, 10) catch args.fail("--count must be 1..3", .{});
        if (count < 1 or count > 3) args.fail("--count must be 1..3", .{});
    }

    // Direct local execution when --base-url is specified without --provider (no daemon needed).
    if (provider_id.len == 0 and base_url.len > 0) {
        const det = fp.data.load(a, .{
            .sources = if (data_override.len > 0) &.{data_override} else &.{},
            .data_dir = ctx.data_dir,
            .allow_background_refresh = false,
        }) catch |err| args.fail("load fingerprint reference bank: {s}", .{@errorName(err)});
        defer det.deinit();

        const res = try fp.detectAlloc(ar, det, .{
            .base_url = base_url,
            .api_key = api_key,
            .model = model,
            .api = api,
            .effort = effort,
            .service_tier = tier,
            .no_stream = no_stream,
            .strict = strict,
            .count = count,
            .parallel = count,
            .allow_empty_api_key = api_key.len == 0,
        }, null, null);

        if (as_json) {
            const raw = try std.json.Stringify.valueAlloc(ar, res, .{});
            try args.printJson(a, ctx.out, raw);
        } else {
            var samples = try ar.alloc(fp.JobSample, res.samples.len);
            for (res.samples, 0..) |s, i| {
                samples[i] = .{
                    .index = i,
                    .state = s.state,
                    .count = s.count,
                    .expected_count = s.expected_count,
                    .first_byte_ms = s.first_byte_ms,
                    .response_model = s.response_model orelse "",
                    .@"error" = s.@"error" orelse "",
                };
            }
            var st = fp.JobStatus{
                .phase = if (res.@"error" != null and res.analysis == null) "failed" else "done",
                .model = model,
                .api = if (api.len > 0) api else "responses",
                .built_at = det.builtAt(),
                .reference_models = det.modelCount(),
                .samples = samples,
                .@"error" = res.@"error" orelse "",
            };
            if (res.analysis) |an| {
                st.decision = an.decision;
                st.prediction = an.prediction;
                st.prediction_name = an.prediction_name;
                st.family_prediction = an.family_prediction;
                st.family_prediction_name = an.family_prediction_name;
                st.ranking_score = an.ranking_score;
                st.probability = an.probability;
                st.probability_status = an.probability_status;
                st.used_outputs = an.used_outputs;
                st.evidence_label = an.evidence.label;
                st.evidence_reason = an.evidence.reason;
                const top_n = @min(@as(usize, 8), an.results.len);
                const cands = try ar.alloc(fp.JobCandidate, top_n);
                for (an.results[0..top_n], 0..) |cand, i| {
                    cands[i] = .{
                        .model = cand.model,
                        .display_name = cand.display_name,
                        .family = cand.family,
                        .family_name = cand.family_name,
                        .score = cand.score,
                        .probability = cand.probability,
                    };
                }
                st.candidates = cands;
            }
            try printSummary(ctx.out, st);
        }
        return if (res.@"error" != null and res.analysis == null) args.exit_error else args.exit_ok;
    }

    // Daemon-backed run (resolves saved provider credentials, OAuth, headers, and app proxy).
    const payload = try std.json.Stringify.valueAlloc(ar, .{
        .provider_id = provider_id,
        .model = model,
        .base_url = base_url,
        .api_key = api_key,
        .api = api,
        .effort = effort,
        .service_tier = tier,
        .count = count,
        .strict = strict,
        .no_stream = no_stream,
        .data_dir_override = data_override,
    }, .{});
    const start_body = args.callOrExit(ctx, "providers.fingerprint.start", payload);
    defer a.free(start_body);

    const parsed_start = std.json.parseFromSliceLeaky(fp.JobStatus, ar, start_body, .{ .ignore_unknown_fields = true }) catch
        args.fail("invalid start response from daemon", .{});
    const job_id = parsed_start.job_id;
    const poll_params = try std.json.Stringify.valueAlloc(ar, .{ .job_id = job_id }, .{});

    var last_raw: []const u8 = try ar.dupe(u8, start_body);
    var last_st = parsed_start;
    const io = std.Io.Threaded.global_single_threaded.io();
    while (!isTerminalPhase(last_st.phase)) {
        std.Io.sleep(io, .fromMilliseconds(250), .awake) catch {};
        const next_body = args.callOrExit(ctx, "providers.fingerprint.status", poll_params);
        defer a.free(next_body);
        last_raw = try ar.dupe(u8, next_body);
        last_st = std.json.parseFromSliceLeaky(fp.JobStatus, ar, last_raw, .{ .ignore_unknown_fields = true }) catch break;
    }

    if (as_json) {
        try args.printJson(a, ctx.out, last_raw);
    } else {
        try printSummary(ctx.out, last_st);
    }
    return if (std.mem.eql(u8, last_st.phase, "done")) args.exit_ok else args.exit_error;
}
