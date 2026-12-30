//! Pure-Zig port of Dubias (`Ikaleio/dubias` / `lmfpd`, MIT License).
//! Canonical data structures shared across scoring, sampling, daemon RPC, and CLI.
const std = @import("std");

pub const Str = []const u8;

pub const Output = struct {
    text: Str = "",
    expected_count: usize = 0,
};

pub const Challenge = struct {
    id: Str = "",
    expected_count: usize = 0,
    prompt: Str = "",
};

pub const Api = enum {
    responses,
    chat_completions,
    messages,
    gemini,

    pub fn fromString(raw: Str) ?Api {
        const t = std.mem.trim(u8, raw, " \t\r\n");
        if (t.len == 0 or std.ascii.eqlIgnoreCase(t, "responses") or std.ascii.eqlIgnoreCase(t, "openai-responses")) return .responses;
        if (std.ascii.eqlIgnoreCase(t, "chat_completions") or std.ascii.eqlIgnoreCase(t, "chat-completions") or std.ascii.eqlIgnoreCase(t, "openai-completions") or std.ascii.eqlIgnoreCase(t, "openai")) return .chat_completions;
        if (std.ascii.eqlIgnoreCase(t, "messages") or std.ascii.eqlIgnoreCase(t, "anthropic") or std.ascii.eqlIgnoreCase(t, "anthropic-messages")) return .messages;
        if (std.ascii.eqlIgnoreCase(t, "gemini") or std.ascii.eqlIgnoreCase(t, "google") or std.ascii.eqlIgnoreCase(t, "google-generative-ai")) return .gemini;
        return null;
    }

    pub fn toWireName(self: Api) Str {
        return switch (self) {
            .responses => "responses",
            .chat_completions => "chat_completions",
            .messages => "messages",
            .gemini => "gemini",
        };
    }
};

pub const HeaderPair = struct {
    name: Str,
    value: Str,
};

pub const DetectConfig = struct {
    base_url: Str = "",
    api_key: Str = "",
    model: Str = "",
    /// Canonical Dubias API name: "responses", "chat_completions", "messages", "gemini" (empty => responses).
    api: Str = "",
    effort: Str = "",
    service_tier: Str = "",
    no_stream: bool = false,
    strict: bool = false,
    count: usize = 3,
    parallel: usize = 3,
    /// Timeout in milliseconds (0 => 120_000 ms default; negative => disable timeout).
    timeout_ms: i64 = 0,
    /// Kephal extension: allow empty api_key (for local gateways such as Magpie/Ollama/vLLM).
    allow_empty_api_key: bool = false,
    /// Kephal extension: extra HTTP headers from custom provider / OAuth org / OpenCode session.
    extra_headers: []const HeaderPair = &.{},
    /// Kephal extension: use `Authorization: Bearer` instead of `x-api-key` on Anthropic non-official bases if needed.
    anthropic_bearer: bool = false,
    codex_oauth: bool = false,
};

pub const AnalysisResult = struct {
    model: Str = "",
    display_name: Str = "",
    family: Str = "",
    family_name: Str = "",
    score: f64 = 0,
    probability: ?f64 = null,
};

pub const Diagnostic = struct {
    index: usize = 0,
    parsed_numbers: usize = 0,
    minimum_numbers: usize = 0,
    accepted: bool = false,
    raw_out_of_range_count: usize = 0,
};

pub const Sequence = struct {
    autocorrelation: f64 = 0,
    small_step_share: f64 = 0,
    model_like: bool = false,
};

pub const Calibration = struct {
    method: Str = "",
    run: Str = "",
    tau: f64 = 0,
    sha256: ?Str = null,
};

pub const ModelVersion = struct {
    base_sha256: Str = "",
};

pub const Evidence = struct {
    insufficient: bool = true,
    label: Str = "",
    reason: Str = "",
    threshold: ?f64 = null,
    method: Str = "",
};

pub const Analysis = struct {
    /// "scored", "partial", "unscorable", or "not_model"
    decision: Str = "",
    prediction: Str = "",
    prediction_name: Str = "",
    family_prediction: Str = "",
    family_prediction_name: Str = "",
    results: []const AnalysisResult = &.{},
    ranking_score: ?f64 = null,
    probability: ?f64 = null,
    probability_status: Str = "unavailable",
    probability_scope: ?Str = null,
    calibration: ?Calibration = null,
    used_outputs: usize = 0,
    diagnostics: []const Diagnostic = &.{},
    sequence: ?Sequence = null,
    method: Str = "shared-detector-v2",
    model_version: ModelVersion = .{},
    evidence: Evidence = .{},
};

pub const Sample = struct {
    /// "queued", "waiting", "streaming", "complete", "truncated", "failed", "cancelled"
    state: Str = "queued",
    text: Str = "",
    raw_text: Str = "",
    count: usize = 0,
    expected_count: usize = 0,
    first_byte_ms: ?i64 = null,
    response_model: ?Str = null,
    response_id: ?Str = null,
    @"error": ?Str = null,
};

pub const DetectResult = struct {
    challenges: []const Challenge = &.{},
    samples: []const Sample = &.{},
    analysis: ?Analysis = null,
    @"error": ?Str = null,
};

pub const BankModel = struct {
    id: Str = "",
    display_name: Str = "",
    family: Str = "",
    family_name: Str = "",
    response_count: f64 = 0,
};

pub const Bank = struct {
    built_at: Str = "",
    models: []const BankModel = &.{},
};

pub const DownloadProgress = struct {
    downloaded_bytes: u64 = 0,
    total_bytes: u64 = 0,
    part_index: usize = 0,
    part_count: usize = 0,
};
