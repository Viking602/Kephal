//! Model Fingerprint Detection (pure-Zig port of Dubias / `lmfpd`, MIT License, Ikaleio/dubias).
//!
//! Provides:
//! - Offline/online reference bank loading & caching (`data.zig`)
//! - Statistical feature extraction, LDA/Hellinger/Positional ranking & shortlist reranking (`features.zig`, `ranker.zig`, `rerank*.zig`)
//! - Concurrent live SSE/JSON sampling against OpenAI Responses, Chat Completions, Anthropic Messages, and Google Gemini (`request.zig`, `sample.zig`)
//! - Kephal provider config resolution & async daemon `JobManager` (`resolveProviderConfigAlloc`, `JobManager`)
const std = @import("std");
const shared = @import("shared");
const catalog = @import("../catalog.zig");
const endpoint = @import("../endpoint.zig");
const oauth = @import("../opencode_oauth.zig");
const providers = @import("../providers.zig");
const Allocator = std.mem.Allocator;

pub const types = @import("types.zig");
pub const features = @import("features.zig");
pub const codec = @import("codec.zig");
pub const rerank_context = @import("rerank_context.zig");
pub const rerank_sequence = @import("rerank_sequence.zig");
pub const rerank = @import("rerank.zig");
pub const ranker = @import("ranker.zig");
pub const challenge = @import("challenge.zig");
pub const data = @import("data.zig");
pub const request = @import("request.zig");
pub const sample = @import("sample.zig");

pub const Detector = data.Detector;

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

pub fn analyzeAlloc(ar: Allocator, det: *Detector, outputs: []const types.Output, strict: bool) !types.Analysis {
    return ranker.analyzeAlloc(ar, &det.bank, det.data, outputs, strict);
}

pub const RoundObserver = struct {
    ctx: *anyopaque,
    on_sample: *const fn (ctx: *anyopaque, index: usize, s: types.Sample) void,
};

/// Executes one live detection round (1..3 challenges, up to `parallel` concurrent requests)
/// and scores the replies. Returned slices live inside `ar`.
pub fn detectAlloc(
    ar: Allocator,
    det: *Detector,
    config: types.DetectConfig,
    cancel: ?*const std.atomic.Value(bool),
    observer: ?RoundObserver,
) !types.DetectResult {
    const opts = switch (try request.validateOptions(ar, config)) {
        .ok => |o| o,
        .err => |msg| return .{ .@"error" = msg },
    };

    const challenges = try challenge.generateChallengesAlloc(ar, opts.count);
    const samples = try ar.alloc(types.Sample, challenges.len);
    for (challenges, 0..) |ch, i| {
        samples[i] = .{ .state = "queued", .expected_count = ch.expected_count };
        if (observer) |obs| obs.on_sample(obs.ctx, i, samples[i]);
    }

    const WorkerCtx = struct {
        opts: request.Options,
        challenges: []const types.Challenge,
        samples: []types.Sample,
        arenas: []std.heap.ArenaAllocator,
        cancel: ?*const std.atomic.Value(bool),
        observer: ?RoundObserver,
        next: std.atomic.Value(usize) = .init(0),
        obs_mu: std.Io.Mutex = .init,

        const Self = @This();
        const Forward = struct {
            w: *Self,
            index: usize,

            fn onSample(ctx_ptr: *anyopaque, s: types.Sample) void {
                const f: *@This() = @ptrCast(@alignCast(ctx_ptr));
                if (f.w.observer) |obs| {
                    f.w.obs_mu.lockUncancelable(io());
                    defer f.w.obs_mu.unlock(io());
                    obs.on_sample(obs.ctx, f.index, s);
                }
            }
        };

        fn run(self: *@This()) void {
            while (true) {
                if (self.cancel) |flag| if (flag.load(.acquire)) return;
                const idx = self.next.fetchAdd(1, .acq_rel);
                if (idx >= self.challenges.len) return;
                var fwd = Forward{ .w = self, .index = idx };
                const cb: ?sample.SampleCallback = if (self.observer != null) .{
                    .ctx = &fwd,
                    .on_sample = Forward.onSample,
                } else null;
                const res = sample.requestSampleAlloc(
                    self.arenas[idx].allocator(),
                    self.opts,
                    self.challenges[idx],
                    self.cancel,
                    cb,
                ) catch types.Sample{
                    .state = "failed",
                    .expected_count = self.challenges[idx].expected_count,
                    .@"error" = "Out of memory.",
                };
                self.samples[idx] = res;
            }
        }
    };

    const worker_arenas = try ar.alloc(std.heap.ArenaAllocator, challenges.len);
    for (worker_arenas) |*wa| wa.* = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer for (worker_arenas) |*wa| wa.deinit();

    var wctx = WorkerCtx{
        .opts = opts,
        .challenges = challenges,
        .samples = samples,
        .arenas = worker_arenas,
        .cancel = cancel,
        .observer = observer,
    };

    var threads: [3]?std.Thread = @splat(null);
    const workers = @min(opts.parallel, challenges.len);
    if (workers <= 1) {
        wctx.run();
    } else {
        for (0..workers) |wi| {
            threads[wi] = std.Thread.spawn(.{}, WorkerCtx.run, .{&wctx}) catch null;
        }
        var spawned_any = false;
        for (threads[0..workers]) |maybe_t| {
            if (maybe_t) |th| {
                spawned_any = true;
                th.join();
            }
        }
        if (!spawned_any) wctx.run();
    }

    // Copy sample strings from worker arenas into caller's arena `ar`.
    for (samples) |*s| {
        s.text = try ar.dupe(u8, s.text);
        s.raw_text = try ar.dupe(u8, s.raw_text);
        if (s.response_model) |m| s.response_model = try ar.dupe(u8, m);
        if (s.response_id) |id| s.response_id = try ar.dupe(u8, id);
        if (s.@"error") |e| s.@"error" = try ar.dupe(u8, e);
    }

    var result = types.DetectResult{
        .challenges = challenges,
        .samples = samples,
    };

    if (cancel != null and cancel.?.load(.acquire)) {
        for (samples, 0..) |*s, i| {
            if (std.mem.eql(u8, s.state, "queued")) {
                s.state = "cancelled";
                s.@"error" = "Cancelled before dispatch.";
                if (observer) |obs| obs.on_sample(obs.ctx, i, s.*);
            }
        }
        result.@"error" = "Cancelled. This round was not scored.";
        return result;
    }

    const outputs = try ar.alloc(types.Output, samples.len);
    var accepted: usize = 0;
    for (samples, 0..) |s, i| {
        outputs[i] = .{ .expected_count = s.expected_count };
        if (std.mem.eql(u8, s.state, "complete") or std.mem.eql(u8, s.state, "truncated")) {
            outputs[i].text = s.text;
            accepted += 1;
        }
    }
    if (accepted == 0 or (opts.strict and accepted != 3)) {
        result.@"error" = if (opts.strict)
            try std.fmt.allocPrint(ar, "Strict mode requires 3/3 successful samples; received {d}/3.", .{accepted})
        else
            "No valid samples. This round cannot be scored.";
        return result;
    }

    const analysis = ranker.scoreAlloc(ar, &det.bank, det.data, outputs, opts.strict) catch {
        result.@"error" = "Scoring failed. Check that the reference bank and detector files are valid.";
        return result;
    };
    result.analysis = analysis;
    if (analysis.results.len == 0) {
        result.@"error" = analysis.evidence.reason;
    }
    return result;
}

// ── Kephal Provider Integration ──────────────────────────────────────────────

pub const ProviderRequest = struct {
    provider_id: []const u8 = "",
    api: []const u8 = "",
    base_url: []const u8 = "",
    protocol_urls: ?std.json.ArrayHashMap([]const u8) = null,
    auth_mode: []const u8 = "",
    api_key: []const u8 = "",
    headers: ?std.json.ArrayHashMap([]const u8) = null,
    model: []const u8 = "",
    native_endpoints: ?[]const []const u8 = null,
    effort: []const u8 = "",
    service_tier: []const u8 = "",
    count: usize = 3,
    strict: bool = false,
    no_stream: bool = false,
    /// Optional local reference data directory override (used in tests / offline mode).
    data_dir_override: []const u8 = "",
};

fn trim(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r\n");
}

fn isOfficialAnthropicBase(base_url: []const u8) bool {
    const u = catalog.Url.parse(base_url) orelse return false;
    return std.ascii.eqlIgnoreCase(u.host, "api.anthropic.com");
}

/// Resolves a Kephal provider/model selection (including multi-protocol providers,
/// Magpie, OpenCode OAuth, env-var API keys, and custom headers) into a ready-to-run `DetectConfig`.
pub fn resolveProviderConfigAlloc(ar: Allocator, data_dir: []const u8, p: ProviderRequest) !types.DetectConfig {
    // The RPC arena goes away before a background sampler finishes.
    const model = try ar.dupe(u8, trim(p.model));
    if (model.len == 0) return error.MissingModel;

    // Special case: shared Codex OAuth (`provider_id == "codex_oauth"` or `"openai-codex"` with empty base_url).
    if ((std.ascii.eqlIgnoreCase(p.provider_id, "codex_oauth") or std.ascii.eqlIgnoreCase(p.provider_id, "openai-codex")) and trim(p.base_url).len == 0) {
        const auth = (try providers.readCodexHostOAuthForAccountAlloc(ar, null, null)) orelse return error.CodexOAuthNotSignedIn;
        var extra: std.ArrayList(types.HeaderPair) = .empty;
        try extra.append(ar, .{ .name = "originator", .value = "codex_cli_rs" });
        if (auth.account_id.len > 0) try extra.append(ar, .{ .name = "ChatGPT-Account-Id", .value = auth.account_id });
        return .{
            .base_url = providers.default_codex_oauth_upstream ++ "/codex/responses",
            .codex_oauth = true,
            .api_key = auth.access_token,
            .model = model,
            .api = "responses",
            .effort = try ar.dupe(u8, p.effort),
            .service_tier = try ar.dupe(u8, p.service_tier),
            .no_stream = p.no_stream,
            .strict = p.strict,
            .count = if (p.count == 0) 3 else p.count,
            .parallel = if (p.count == 0) 3 else p.count,
            .extra_headers = try extra.toOwnedSlice(ar),
        };
    }

    const is_magpie = catalog.isMagpieProvider(p.provider_id, p.api);
    const norm_api = catalog.normalizeApi(p.api);
    if (norm_api == .jev) return error.UnsupportedProviderProtocol;

    // Construct temporary JSON objects so we reuse `endpoint.resolve` 1:1.
    var prov_obj = std.json.ObjectMap.empty;
    try prov_obj.put(ar, "id", .{ .string = p.provider_id });
    try prov_obj.put(ar, "api", .{ .string = if (p.api.len > 0) p.api else "openai-completions" });
    try prov_obj.put(ar, "base_url", .{ .string = p.base_url });
    if (p.protocol_urls) |pu| {
        var pu_obj = std.json.ObjectMap.empty;
        var it = pu.map.iterator();
        while (it.next()) |kv| try pu_obj.put(ar, kv.key_ptr.*, .{ .string = kv.value_ptr.* });
        try prov_obj.put(ar, "protocol_urls", .{ .object = pu_obj });
    }
    var model_obj = std.json.ObjectMap.empty;
    try model_obj.put(ar, "id", .{ .string = model });
    if (p.native_endpoints) |eps| {
        var arr: std.json.Array = .empty;
        for (eps) |ep| try arr.append(ar, .{ .string = ep });
        try model_obj.put(ar, "native_endpoints", .{ .array = arr });
    }

    const resolved = (try endpoint.resolve(ar, prov_obj, model_obj, .dim)) orelse return error.InvalidEndpoint;
    const dubias_api: []const u8 = switch (resolved.wire) {
        .responses => "responses",
        .completions => "chat_completions",
        .anthropic => "messages",
        .google => "gemini",
    };

    var extra: std.ArrayList(types.HeaderPair) = .empty;
    const is_oauth = catalog.isOAuthMode(p.auth_mode);
    var api_key: []const u8 = "";

    if (is_oauth) {
        if (data_dir.len == 0 or std.mem.eql(u8, data_dir, ":memory:")) return error.OAuthNotSignedIn;
        const mgr = try oauth.forDataDir(data_dir);
        const bearer = try mgr.resolveBearer(ar, p.provider_id, p.base_url, "");
        api_key = bearer.access;
        if (bearer.org_id.len > 0) try extra.append(ar, .{ .name = "x-opencode-org-id", .value = bearer.org_id });
    } else {
        api_key = try catalog.resolveKeyRefAlloc(ar, p.api_key);
        if (is_magpie) api_key = catalog.magpieToken(api_key);
    }

    if (catalog.Url.parse(resolved.url)) |u| {
        if (catalog.isOpenCodeHost(u.host)) {
            try extra.append(ar, .{ .name = "User-Agent", .value = catalog.user_agent });
            var rnd: [8]u8 = undefined;
            io().randomSecure(&rnd) catch @memset(&rnd, 0x55);
            const hex = std.fmt.bytesToHex(rnd, .lower);
            try extra.append(ar, .{ .name = "x-opencode-session", .value = try std.fmt.allocPrint(ar, "ses_fp_{s}", .{hex}) });
        }
    }

    if (p.headers) |hdrs| {
        var it = hdrs.map.iterator();
        while (it.next()) |kv| {
            const k = trim(kv.key_ptr.*);
            const v = trim(kv.value_ptr.*);
            if (k.len == 0 or v.len == 0) continue;
            if (is_oauth and (std.ascii.eqlIgnoreCase(k, "authorization") or std.ascii.eqlIgnoreCase(k, "x-opencode-org-id"))) continue;
            try extra.append(ar, .{ .name = try ar.dupe(u8, k), .value = try ar.dupe(u8, v) });
        }
    }

    return .{
        .base_url = try ar.dupe(u8, resolved.url),
        .api_key = try ar.dupe(u8, api_key),
        .model = model,
        .api = dubias_api,
        .effort = try ar.dupe(u8, p.effort),
        .service_tier = try ar.dupe(u8, p.service_tier),
        .no_stream = p.no_stream,
        .strict = p.strict,
        .count = if (p.count == 0) 3 else p.count,
        .parallel = if (p.count == 0) 3 else p.count,
        .allow_empty_api_key = true,
        .extra_headers = try extra.toOwnedSlice(ar),
        .anthropic_bearer = resolved.wire == .anthropic and !isOfficialAnthropicBase(resolved.url) and (is_oauth or is_magpie),
    };
}

// ── Async Daemon Job Manager ─────────────────────────────────────────────────

pub const JobCandidate = struct {
    model: []const u8 = "",
    display_name: []const u8 = "",
    family: []const u8 = "",
    family_name: []const u8 = "",
    score: f64 = 0,
    probability: ?f64 = null,
};

pub const JobSample = struct {
    index: usize = 0,
    state: []const u8 = "queued",
    count: usize = 0,
    expected_count: usize = 0,
    first_byte_ms: ?i64 = null,
    response_model: []const u8 = "",
    @"error": []const u8 = "",
};

pub const JobStatus = struct {
    job_id: []const u8 = "",
    /// "idle", "loading_data", "sampling", "done", "failed", "cancelled"
    phase: []const u8 = "idle",
    provider_id: []const u8 = "",
    model: []const u8 = "",
    api: []const u8 = "",
    built_at: []const u8 = "",
    reference_models: usize = 0,
    downloaded_bytes: u64 = 0,
    total_bytes: u64 = 0,
    samples: []const JobSample = &.{},
    decision: []const u8 = "",
    prediction: []const u8 = "",
    prediction_name: []const u8 = "",
    family_prediction: []const u8 = "",
    family_prediction_name: []const u8 = "",
    ranking_score: ?f64 = null,
    probability: ?f64 = null,
    probability_status: []const u8 = "",
    used_outputs: usize = 0,
    evidence_label: []const u8 = "",
    evidence_reason: []const u8 = "",
    candidates: []const JobCandidate = &.{},
    @"error": []const u8 = "",
};

pub const NotifyFn = *const fn (ctx: *anyopaque, job_id: []const u8) void;

const Job = struct {
    a: Allocator,
    id: []u8,
    data_dir: []u8,
    data_dir_override: []u8,
    config_arena: std.heap.ArenaAllocator,
    config: types.DetectConfig,
    cancel: std.atomic.Value(bool) = .init(false),
    mu: std.Io.Mutex = .init,
    status_arena: std.heap.ArenaAllocator,
    status: JobStatus,
    notify_ctx: ?*anyopaque = null,
    notify_fn: ?NotifyFn = null,
    manager: *JobManager,
    done: std.atomic.Value(bool) = .init(false),
    ref_count: std.atomic.Value(usize) = .init(2), // 1 for manager map, 1 for worker thread

    fn release(self: *Job) void {
        if (self.ref_count.fetchSub(1, .acq_rel) == 1) {
            self.status_arena.deinit();
            self.config_arena.deinit();
            self.a.destroy(self);
        }
    }

    fn emit(self: *Job) void {
        if (self.notify_fn) |f| {
            if (self.notify_ctx) |c| f(c, self.id);
        }
    }

    fn snapshotJsonAlloc(self: *Job, out_a: Allocator) ![]u8 {
        self.mu.lockUncancelable(io());
        defer self.mu.unlock(io());
        return std.json.Stringify.valueAlloc(out_a, self.status, .{});
    }

    fn onDownloadProgress(ctx_ptr: *anyopaque, prog: types.DownloadProgress) void {
        const self: *Job = @ptrCast(@alignCast(ctx_ptr));
        self.mu.lockUncancelable(io());
        self.status.phase = "loading_data";
        self.status.downloaded_bytes = prog.downloaded_bytes;
        self.status.total_bytes = prog.total_bytes;
        self.mu.unlock(io());
        self.emit();
    }

    fn onSampleProgress(ctx_ptr: *anyopaque, index: usize, s: types.Sample) void {
        const self: *Job = @ptrCast(@alignCast(ctx_ptr));
        var should_emit = false;
        self.mu.lockUncancelable(io());
        if (index < self.status.samples.len) {
            const dst: [*]JobSample = @constCast(self.status.samples.ptr);
            const old = dst[index];
            const ar = self.status_arena.allocator();
            const model = s.response_model orelse "";
            const err_text = s.@"error" orelse "";
            const changed = !std.mem.eql(u8, old.state, s.state);
            dst[index] = .{
                .index = index,
                .state = if (changed) ar.dupe(u8, s.state) catch old.state else old.state,
                .count = s.count,
                .expected_count = s.expected_count,
                .first_byte_ms = s.first_byte_ms,
                .response_model = if (std.mem.eql(u8, old.response_model, model)) old.response_model else ar.dupe(u8, model) catch "",
                .@"error" = if (std.mem.eql(u8, old.@"error", err_text)) old.@"error" else ar.dupe(u8, err_text) catch "",
            };
            // Small deltas must also notify when a 15-number interval is crossed.
            should_emit = changed or s.count / 15 > old.count / 15 or
                (s.count == s.expected_count and s.count != old.count);
        }
        self.mu.unlock(io());
        if (should_emit) self.emit();
    }

    fn run(self: *Job) void {
        defer {
            self.done.store(true, .release);
            self.emit();
            self.release();
        }

        const det = self.manager.getOrLoadDetector(
            self.data_dir,
            self.data_dir_override,
            &self.cancel,
            .{ .ctx = self, .on_progress = onDownloadProgress },
        ) catch |err| {
            self.mu.lockUncancelable(io());
            if (self.cancel.load(.acquire)) {
                self.status.phase = "cancelled";
                self.status.@"error" = "Cancelled.";
            } else {
                self.status.phase = "failed";
                self.status.@"error" = self.status_arena.allocator().dupe(u8, @errorName(err)) catch "Failed to load reference bank.";
            }
            self.mu.unlock(io());
            return;
        };

        defer det.deinit();
        self.mu.lockUncancelable(io());
        const ar = self.status_arena.allocator();
        self.status.phase = "sampling";
        self.status.built_at = ar.dupe(u8, det.builtAt()) catch "";
        self.status.reference_models = det.modelCount();
        self.mu.unlock(io());
        self.emit();

        var round_arena = std.heap.ArenaAllocator.init(self.a);
        defer round_arena.deinit();
        const res = detectAlloc(
            round_arena.allocator(),
            det,
            self.config,
            &self.cancel,
            .{ .ctx = self, .on_sample = onSampleProgress },
        ) catch |err| {
            self.mu.lockUncancelable(io());
            self.status.phase = "failed";
            self.status.@"error" = self.status_arena.allocator().dupe(u8, @errorName(err)) catch "Detection failed.";
            self.mu.unlock(io());
            return;
        };

        self.mu.lockUncancelable(io());
        defer self.mu.unlock(io());
        const sar = self.status_arena.allocator();
        if (sar.alloc(JobSample, res.samples.len)) |final_samples| {
            for (res.samples, 0..) |s, i| {
                final_samples[i] = .{
                    .index = i,
                    .state = sar.dupe(u8, s.state) catch "",
                    .count = s.count,
                    .expected_count = s.expected_count,
                    .first_byte_ms = s.first_byte_ms,
                    .response_model = if (s.response_model) |m| (sar.dupe(u8, m) catch "") else "",
                    .@"error" = if (s.@"error") |e| (sar.dupe(u8, e) catch "") else "",
                };
            }
            self.status.samples = final_samples;
        } else |_| {}

        if (res.analysis) |an| {
            self.status.decision = sar.dupe(u8, an.decision) catch "";
            self.status.prediction = sar.dupe(u8, an.prediction) catch "";
            self.status.prediction_name = sar.dupe(u8, an.prediction_name) catch "";
            self.status.family_prediction = sar.dupe(u8, an.family_prediction) catch "";
            self.status.family_prediction_name = sar.dupe(u8, an.family_prediction_name) catch "";
            self.status.ranking_score = an.ranking_score;
            self.status.probability = an.probability;
            self.status.probability_status = sar.dupe(u8, an.probability_status) catch "";
            self.status.used_outputs = an.used_outputs;
            self.status.evidence_label = sar.dupe(u8, an.evidence.label) catch "";
            self.status.evidence_reason = sar.dupe(u8, an.evidence.reason) catch "";
            const top_n = @min(@as(usize, 8), an.results.len);
            if (sar.alloc(JobCandidate, top_n)) |cands| {
                for (an.results[0..top_n], 0..) |cand, i| {
                    cands[i] = .{
                        .model = sar.dupe(u8, cand.model) catch "",
                        .display_name = sar.dupe(u8, cand.display_name) catch "",
                        .family = sar.dupe(u8, cand.family) catch "",
                        .family_name = sar.dupe(u8, cand.family_name) catch "",
                        .score = cand.score,
                        .probability = cand.probability,
                    };
                }
                self.status.candidates = cands;
            } else |_| {}
        }

        if (self.cancel.load(.acquire)) {
            self.status.phase = "cancelled";
            self.status.@"error" = if (res.@"error") |e| (sar.dupe(u8, e) catch "Cancelled.") else "Cancelled.";
        } else if (res.@"error") |e| {
            self.status.phase = if (res.analysis != null) "done" else "failed";
            self.status.@"error" = sar.dupe(u8, e) catch "";
        } else {
            self.status.phase = "done";
            self.status.@"error" = "";
        }
    }
};

pub const JobManager = struct {
    a: Allocator,
    mu: std.Io.Mutex = .init,
    load_mu: std.Io.Mutex = .init,
    cached_detector: ?*Detector = null,
    cached_key: []u8 = &.{},
    jobs: std.StringHashMapUnmanaged(*Job) = .empty,
    latest_id: []u8 = &.{},

    pub fn init(a: Allocator) JobManager {
        return .{ .a = a };
    }

    pub fn deinit(self: *JobManager) void {
        self.mu.lockUncancelable(io());
        var it = self.jobs.valueIterator();
        while (it.next()) |jp| {
            jp.*.cancel.store(true, .release);
            jp.*.release();
        }
        self.jobs.deinit(self.a);
        if (self.latest_id.len > 0) self.a.free(self.latest_id);
        self.mu.unlock(io());

        self.load_mu.lockUncancelable(io());
        if (self.cached_detector) |det| det.deinit();
        if (self.cached_key.len > 0) self.a.free(self.cached_key);
        self.load_mu.unlock(io());
    }

    fn getOrLoadDetector(
        self: *JobManager,
        data_dir: []const u8,
        data_dir_override: []const u8,
        cancel: ?*const std.atomic.Value(bool),
        progress: ?data.ProgressCallback,
    ) !*Detector {
        const key = if (data_dir_override.len > 0) data_dir_override else data_dir;
        self.load_mu.lockUncancelable(io());
        defer self.load_mu.unlock(io());
        if (self.cached_detector) |det| {
            if (std.mem.eql(u8, self.cached_key, key)) return det.retain();
        }
        const sources: []const []const u8 = if (data_dir_override.len > 0) &.{data_dir_override} else &.{};
        const det = try data.load(self.a, .{
            .sources = sources,
            .data_dir = data_dir,
            .cancel = cancel,
            .progress = progress,
            .allow_background_refresh = data_dir_override.len == 0,
        });
        errdefer det.deinit();
        const owned_key = try self.a.dupe(u8, key);
        if (self.cached_detector) |old| old.deinit();
        if (self.cached_key.len > 0) self.a.free(self.cached_key);
        self.cached_detector = det;
        self.cached_key = owned_key;
        return det.retain();
    }

    /// Starts an asynchronous fingerprint job and returns its initial status JSON.
    pub fn startJsonAlloc(
        self: *JobManager,
        out_a: Allocator,
        data_dir: []const u8,
        req: ProviderRequest,
        notify_ctx: ?*anyopaque,
        notify_fn: ?NotifyFn,
    ) ![]u8 {
        var cfg_arena = std.heap.ArenaAllocator.init(self.a);
        errdefer cfg_arena.deinit();
        const cfg = try resolveProviderConfigAlloc(cfg_arena.allocator(), data_dir, req);
        // Validate config synchronously before spawning the background thread.
        switch (try request.validateOptions(cfg_arena.allocator(), cfg)) {
            .ok => {},
            .err => return error.InvalidFingerprintConfig,
        }

        var rnd: [8]u8 = undefined;
        try io().randomSecure(&rnd);
        const id_hex = std.fmt.bytesToHex(rnd, .lower);
        const job_id = try std.fmt.allocPrint(cfg_arena.allocator(), "fp_{s}", .{id_hex});

        const job = try self.a.create(Job);
        errdefer self.a.destroy(job);
        const count: usize = if (cfg.count == 0) 3 else cfg.count;
        var st_arena = std.heap.ArenaAllocator.init(self.a);
        errdefer st_arena.deinit();
        const sar = st_arena.allocator();
        const init_samples = try sar.alloc(JobSample, count);
        for (init_samples, 0..) |*s, i| s.* = .{ .index = i, .state = "queued" };

        const status: JobStatus = .{
            .job_id = job_id,
            .phase = "loading_data",
            .provider_id = try sar.dupe(u8, req.provider_id),
            .model = try sar.dupe(u8, req.model),
            .api = try sar.dupe(u8, cfg.api),
            .samples = init_samples,
        };
        const job_dir = try cfg_arena.allocator().dupe(u8, data_dir);
        const override = try cfg_arena.allocator().dupe(u8, req.data_dir_override);
        // Only move arenas into the job after completing all their allocations.
        job.* = .{
            .a = self.a,
            .id = job_id,
            .data_dir = job_dir,
            .data_dir_override = override,
            .config_arena = cfg_arena,
            .config = cfg,
            .status_arena = st_arena,
            .status = status,
            .notify_ctx = notify_ctx,
            .notify_fn = notify_fn,
            .manager = self,
        };

        const snap = try job.snapshotJsonAlloc(out_a);
        errdefer out_a.free(snap);
        const latest = try self.a.dupe(u8, job.id);
        errdefer self.a.free(latest);
        self.mu.lockUncancelable(io());
        defer self.mu.unlock(io());
        if (self.jobs.contains(job.id)) return error.DuplicateJobId;
        try self.jobs.ensureUnusedCapacity(self.a, 1);
        // Publish only after spawn succeeds. No fallible operation may remove
        // the manager's reference while the worker is running.
        const th = try std.Thread.spawn(.{}, Job.run, .{job});
        // Prune finished old jobs beyond 8 entries.
        if (self.jobs.count() >= 8) {
            var to_remove: std.ArrayList([]const u8) = .empty;
            defer to_remove.deinit(self.a);
            var it = self.jobs.iterator();
            while (it.next()) |kv| {
                if (kv.value_ptr.*.done.load(.acquire)) to_remove.append(self.a, kv.key_ptr.*) catch break;
            }
            for (to_remove.items) |k| {
                if (self.jobs.fetchRemove(k)) |removed| removed.value.release();
            }
        }
        self.jobs.putAssumeCapacity(job.id, job);
        if (self.latest_id.len > 0) self.a.free(self.latest_id);
        self.latest_id = latest;
        th.detach();
        return snap;
    }

    pub fn statusJsonAlloc(self: *JobManager, out_a: Allocator, job_id: []const u8) ![]u8 {
        self.mu.lockUncancelable(io());
        const key = if (job_id.len > 0) job_id else self.latest_id;
        const job = if (key.len > 0) self.jobs.get(key) else null;
        if (job) |j| _ = j.ref_count.fetchAdd(1, .acq_rel);
        self.mu.unlock(io());

        if (job) |j| {
            defer j.release();
            return j.snapshotJsonAlloc(out_a);
        }
        return std.json.Stringify.valueAlloc(out_a, JobStatus{}, .{});
    }

    pub fn cancelJsonAlloc(self: *JobManager, out_a: Allocator, job_id: []const u8) ![]u8 {
        self.mu.lockUncancelable(io());
        const key = if (job_id.len > 0) job_id else self.latest_id;
        const job = if (key.len > 0) self.jobs.get(key) else null;
        if (job) |j| {
            _ = j.ref_count.fetchAdd(1, .acq_rel);
            j.cancel.store(true, .release);
        }
        self.mu.unlock(io());

        if (job) |j| {
            defer j.release();
            j.emit();
            return j.snapshotJsonAlloc(out_a);
        }
        return std.json.Stringify.valueAlloc(out_a, JobStatus{}, .{});
    }
};

var global_manager: ?JobManager = null;
var global_manager_mu: std.Io.Mutex = .init;

pub fn sharedManager() *JobManager {
    global_manager_mu.lockUncancelable(io());
    defer global_manager_mu.unlock(io());
    if (global_manager == null) {
        global_manager = JobManager.init(std.heap.smp_allocator);
    }
    return &global_manager.?;
}

// ── Unit Tests ───────────────────────────────────────────────────────────────

const t = std.testing;

test "fingerprint config owns request strings after RPC cleanup" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var input = std.heap.ArenaAllocator.init(t.allocator);
    defer input.deinit();
    const req = try std.json.parseFromSliceLeaky(ProviderRequest, input.allocator(),
        \\{"base_url":"https://example.org/v1","api":"openai-completions","api_key":"test-key",
        \\ "model":"example-model","effort":"low","service_tier":"fast","headers":{"X-Tag":"example"}}
    , .{ .allocate = .alloc_always });
    const cfg = try resolveProviderConfigAlloc(arena.allocator(), "", req);
    _ = input.reset(.free_all);
    try t.expect(std.mem.startsWith(u8, cfg.base_url, "https://example.org/v1"));
    try t.expectEqualStrings("test-key", cfg.api_key);
    try t.expectEqualStrings("example-model", cfg.model);
    try t.expectEqualStrings("low", cfg.effort);
    try t.expectEqualStrings("fast", cfg.service_tier);
    try t.expectEqualStrings("X-Tag", cfg.extra_headers[0].name);
    try t.expectEqualStrings("example", cfg.extra_headers[0].value);
}

test "fingerprint failed initial snapshot leaves the manager usable and no job published" {
    var manager = JobManager.init(t.allocator);
    try t.expectError(error.OutOfMemory, manager.startJsonAlloc(t.failing_allocator, "", .{
        .base_url = "https://example.org/v1",
        .model = "example-model",
        .api_key = "test-key",
    }, null, null));
    try t.expect(manager.mu.tryLock());
    manager.mu.unlock(io());
    defer manager.deinit();
    try t.expectEqual(0, manager.jobs.count());
    try t.expectEqualStrings("", manager.latest_id);
    const snapshot = try manager.statusJsonAlloc(t.allocator, "");
    defer t.allocator.free(snapshot);
}

test "parseNumbers matches Dubias unicode, out-of-range, and run-splitting cases" {
    const Case = struct { text: []const u8, expected: []const i32 };
    const cases = [_]Case{
        .{ .text = "12, 13, 14", .expected = &.{ 12, 13, 14 } },
        .{ .text = "abc 12, 13 def 9", .expected = &.{ 12, 13 } },
        .{ .text = "-5, 007, 3.5, 99999, 400, 355, 0, 1", .expected = &.{ 5, 7, 3, 5, 355, 1 } },
        .{ .text = "1、2、3。４５ 6", .expected = &.{ 1, 2, 3, 6 } },
        .{ .text = "中12，13文14 15", .expected = &.{ 12, 13 } },
        .{ .text = "été 1 2 3 x 4 5", .expected = &.{ 1, 2, 3 } },
        .{ .text = "1\n2\r\n3\t4", .expected = &.{ 1, 2, 3, 4 } },
        .{ .text = "", .expected = &.{} },
        .{ .text = "ｱ1 2", .expected = &.{ 1, 2 } },
        .{ .text = "1e5 2 3", .expected = &.{ 5, 2, 3 } },
        .{ .text = "١٢٣ 5 6", .expected = &.{ 5, 6 } },
    };
    for (cases) |c| {
        const got = try features.parseNumbersAlloc(t.allocator, c.text);
        defer t.allocator.free(got);
        try t.expectEqualSlices(i32, c.expected, got);
    }
}

test "generateChallenges produces 3 distinct lengths in 292..332" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const list = try challenge.generateChallengesAlloc(arena.allocator(), 3);
    try t.expectEqual(@as(usize, 3), list.len);
    for (list) |ch| {
        try t.expect(ch.expected_count >= 292 and ch.expected_count <= 332);
        try t.expect(ch.prompt.len > 20);
        try t.expect(std.mem.startsWith(u8, ch.id, "probe-"));
    }
    try t.expect(list[0].expected_count != list[1].expected_count);
    try t.expect(list[1].expected_count != list[2].expected_count);
    try t.expect(list[0].expected_count != list[2].expected_count);
}

test "buildRequest resolves OpenAI Responses, Chat Completions, Anthropic, and Gemini endpoints" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const ar = arena.allocator();

    {
        const o = (try request.validateOptions(ar, .{
            .base_url = "https://api.example.com",
            .api_key = "sk-test",
            .model = "gpt-5",
            .api = "responses",
            .effort = "high",
            .service_tier = "fast",
        })).ok;
        const r = (try request.buildRequestAlloc(ar, o, "hi")).ok;
        try t.expectEqualStrings("https://api.example.com/v1/responses", r.url);
        try t.expect(std.mem.indexOf(u8, r.body_json, "\"store\":false") != null);
        try t.expect(std.mem.indexOf(u8, r.body_json, "\"effort\":\"high\"") != null);
        try t.expect(std.mem.indexOf(u8, r.body_json, "\"service_tier\":\"fast\"") != null);
    }
    {
        const o = (try request.validateOptions(ar, .{
            .base_url = "https://generativelanguage.googleapis.com/v1beta",
            .api_key = "g-key",
            .model = "models/gemini-2.5-pro",
            .api = "gemini",
            .effort = "low",
        })).ok;
        const r = (try request.buildRequestAlloc(ar, o, "hi")).ok;
        try t.expectEqualStrings("https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-pro:streamGenerateContent?alt=sse", r.url);
        try t.expect(std.mem.indexOf(u8, r.body_json, "\"thinkingLevel\":\"LOW\"") != null);
    }
}

test "cleanError redacts API key and strips ANSI & control chars" {
    const cleaned = try sample.cleanErrorAlloc(t.allocator, "\x1b[31mError with sk-secret-123\nline2\x1b[0m", "sk-secret-123");
    defer t.allocator.free(cleaned);
    try t.expectEqualStrings("Error with [REDACTED] line2", cleaned);
}

test {
    _ = @import("conformance_test.zig");
}
