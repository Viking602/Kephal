//! Request builder and config validation (`sdk/go/request.go`, MIT License, Ikaleio/dubias).
const std = @import("std");
const types = @import("types.zig");
const Allocator = std.mem.Allocator;

pub const speed_beta = "fast-mode-2026-02-01";

pub const Options = struct {
    base_url: []const u8,
    api_key: []const u8,
    model: []const u8,
    api: types.Api,
    effort: []const u8,
    service_tier: []const u8,
    stream: bool,
    strict: bool,
    count: usize,
    parallel: usize,
    /// Timeout in milliseconds (0 disables timer).
    timeout_ms: u32,
    allow_empty_api_key: bool = false,
    extra_headers: []const types.HeaderPair = &.{},
    anthropic_bearer: bool = false,
    codex_oauth: bool = false,
};

pub const BuiltRequest = struct {
    url: []u8,
    headers: []types.HeaderPair,
    body_json: []u8,
};

pub const ValidationResult = union(enum) {
    ok: Options,
    err: []const u8,
};

fn trim(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r\n");
}

fn isValidGeminiModel(model: []const u8) bool {
    if (model.len == 0) return false;
    const first = model[0];
    if (!std.ascii.isAlphanumeric(first)) return false;
    for (model[1..]) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '.' and c != '-') return false;
    }
    return true;
}

fn isGeminiMethodPath(path: []const u8) bool {
    return std.mem.endsWith(u8, path, ":generateContent") or std.mem.endsWith(u8, path, ":streamGenerateContent");
}

fn isGeminiBudget(s: []const u8) bool {
    if (std.mem.eql(u8, s, "-1")) return true;
    if (s.len == 0) return false;
    for (s) |c| if (!std.ascii.isDigit(c)) return false;
    _ = std.fmt.parseInt(i32, s, 10) catch return false;
    return true;
}

const EndpointResult = union(enum) {
    ok: []u8,
    err: []const u8,
};

/// Validates `DetectConfig` in the Dubias SDK's order and fills defaults.
pub fn validateOptions(ar: Allocator, c: types.DetectConfig) !ValidationResult {
    const base_url = trim(c.base_url);
    const api_key = trim(c.api_key);
    const model = trim(c.model);
    if (base_url.len == 0 or model.len == 0 or (!c.allow_empty_api_key and api_key.len == 0)) {
        return .{ .err = "base_url, api_key, and model are required." };
    }
    const api = types.Api.fromString(c.api) orelse {
        return .{ .err = "api must be responses, chat_completions, messages, or gemini." };
    };
    const tier: []const u8 = if (c.service_tier.len == 0) "default" else c.service_tier;
    if (!std.mem.eql(u8, tier, "flex") and !std.mem.eql(u8, tier, "default") and
        !std.mem.eql(u8, tier, "fast") and !std.mem.eql(u8, tier, "ultrafast"))
    {
        return .{ .err = "service_tier must be flex, default, fast, or ultrafast." };
    }
    const count: usize = if (c.count == 0) 3 else c.count;
    if (count < 1 or count > 3) {
        return .{ .err = "count must be an integer from 1 to 3." };
    }
    var parallel: usize = if (c.parallel == 0) 3 else c.parallel;
    if (parallel < 1 or parallel > 3) {
        return .{ .err = "parallel must be an integer from 1 to 3." };
    }
    var timeout_ms: u32 = 120_000;
    if (c.timeout_ms < 0) {
        timeout_ms = 0;
    } else if (c.timeout_ms > 0) {
        if (c.timeout_ms > 2_147_483_647) {
            return .{ .err = "timeout must be 0 (no timeout) or between 0.001 and 2147483.647 seconds." };
        }
        timeout_ms = @intCast(c.timeout_ms);
    }
    if (c.strict and count != 3) {
        return .{ .err = "strict requires count 3." };
    }
    parallel = @min(parallel, count);

    const opts = Options{
        .base_url = base_url,
        .api_key = api_key,
        .model = model,
        .api = api,
        .effort = c.effort,
        .service_tier = tier,
        .stream = c.codex_oauth or !c.no_stream,
        .codex_oauth = c.codex_oauth,
        .strict = c.strict,
        .count = count,
        .parallel = parallel,
        .timeout_ms = timeout_ms,
        .allow_empty_api_key = c.allow_empty_api_key,
        .extra_headers = c.extra_headers,
        .anthropic_bearer = c.anthropic_bearer,
    };
    switch (try resolveEndpointAlloc(ar, opts)) {
        .ok => return .{ .ok = opts },
        .err => |msg| return .{ .err = msg },
    }
}

pub fn resolveEndpointAlloc(ar: Allocator, o: Options) !EndpointResult {
    const uri = std.Uri.parse(o.base_url) catch return .{ .err = "Base URL must be a valid HTTP or HTTPS URL." };
    const scheme = uri.scheme;
    const host_comp = uri.host orelse return .{ .err = "Base URL must be a valid HTTP or HTTPS URL." };
    const host_raw = host_comp.percent_encoded;
    if (scheme.len == 0 or host_raw.len == 0) return .{ .err = "Base URL must be a valid HTTP or HTTPS URL." };

    const is_http = std.ascii.eqlIgnoreCase(scheme, "http");
    const is_https = std.ascii.eqlIgnoreCase(scheme, "https");
    const query_raw = if (uri.query) |q| q.percent_encoded else "";
    if ((!is_http and !is_https) or uri.user != null or uri.password != null or uri.fragment != null or (query_raw.len > 0 and o.api != .gemini)) {
        return .{ .err = "Base URL must use HTTP or HTTPS without credentials, a query, or a fragment." };
    }

    const raw_path = uri.path.percent_encoded;
    var path = std.mem.trimEnd(u8, raw_path, "/");
    var out_query: []const u8 = "";

    const other_endpoint = std.mem.endsWith(u8, path, "/responses") or
        std.mem.endsWith(u8, path, "/messages") or
        std.mem.endsWith(u8, path, "/chat/completions");

    var path_owned: []u8 = &.{};
    if (o.api == .gemini) {
        const model = if (std.mem.startsWith(u8, o.model, "models/")) o.model["models/".len..] else o.model;
        if (!isValidGeminiModel(model)) {
            return .{ .err = "Use a Gemini model ID, optionally prefixed with models/." };
        }
        // Match `^(.*?/models/)([^/]+):(generateContent|streamGenerateContent)$`
        var matched_full = false;
        var prefix_before_models: []const u8 = "";
        var matched_model: []const u8 = "";
        var matched_method: []const u8 = "";
        if (std.mem.lastIndexOf(u8, path, "/models/")) |m_idx| {
            const after = path[m_idx + "/models/".len ..];
            if (std.mem.indexOfScalar(u8, after, '/') == null) {
                if (std.mem.lastIndexOfScalar(u8, after, ':')) |colon| {
                    const meth = after[colon + 1 ..];
                    if (std.mem.eql(u8, meth, "generateContent") or std.mem.eql(u8, meth, "streamGenerateContent")) {
                        matched_full = true;
                        prefix_before_models = path[0 .. m_idx + "/models".len];
                        matched_model = after[0..colon];
                        matched_method = meth;
                    }
                }
            }
        }
        if (query_raw.len > 0 and !(matched_full and std.mem.eql(u8, matched_method, "streamGenerateContent") and std.mem.eql(u8, query_raw, "alt=sse"))) {
            return .{ .err = "Gemini streaming endpoints only accept the query ?alt=sse." };
        }
        if (matched_full) {
            if (!std.mem.eql(u8, matched_model, model)) {
                return .{ .err = "The Gemini endpoint model does not match the configured model." };
            }
            path = prefix_before_models;
        } else if (isGeminiMethodPath(path) or other_endpoint) {
            return .{ .err = "The endpoint does not match the Gemini API." };
        }
        if (path.len == 0) path = "/v1beta";
        if (!std.mem.endsWith(u8, path, "/models")) {
            path_owned = try std.fmt.allocPrint(ar, "{s}/models/{s}:{s}", .{ path, model, if (o.stream) "streamGenerateContent" else "generateContent" });
        } else {
            path_owned = try std.fmt.allocPrint(ar, "{s}/{s}:{s}", .{ path, model, if (o.stream) "streamGenerateContent" else "generateContent" });
        }
        out_query = if (o.stream) "alt=sse" else "";
    } else {
        const suffix: []const u8 = switch (o.api) {
            .responses => "/responses",
            .messages => "/messages",
            .chat_completions => "/chat/completions",
            .gemini => unreachable,
        };
        if (isGeminiMethodPath(path) or (other_endpoint and !std.mem.endsWith(u8, path, suffix))) {
            return .{ .err = "The endpoint in --baseurl does not match --api." };
        }
        if (!std.mem.endsWith(u8, path, suffix)) {
            if (path.len == 0) path = "/v1";
            path_owned = try std.fmt.allocPrint(ar, "{s}{s}", .{ path, suffix });
        } else {
            path_owned = try ar.dupe(u8, path);
        }
    }

    const scheme_low: []const u8 = if (is_https) "https" else "http";
    var url_buf: std.ArrayList(u8) = .empty;
    try url_buf.appendSlice(ar, scheme_low);
    try url_buf.appendSlice(ar, "://");
    try url_buf.appendSlice(ar, host_raw);
    if (uri.port) |port| {
        const default_port: u16 = if (is_https) 443 else 80;
        if (port != default_port) {
            try url_buf.append(ar, ':');
            var pbuf: [8]u8 = undefined;
            const ps = std.fmt.bufPrint(&pbuf, "{d}", .{port}) catch unreachable;
            try url_buf.appendSlice(ar, ps);
        }
    }
    try url_buf.appendSlice(ar, path_owned);
    if (out_query.len > 0) {
        try url_buf.append(ar, '?');
        try url_buf.appendSlice(ar, out_query);
    }
    return .{ .ok = try url_buf.toOwnedSlice(ar) };
}

pub const BuildResult = union(enum) {
    ok: BuiltRequest,
    err: []const u8,
};

fn putHeader(ar: Allocator, list: *std.ArrayList(types.HeaderPair), name: []const u8, value: []const u8) !void {
    for (list.items) |*h| {
        if (std.ascii.eqlIgnoreCase(h.name, name)) {
            h.value = value;
            return;
        }
    }
    try list.append(ar, .{ .name = name, .value = value });
}

fn jsonStringValue(s: []const u8) std.json.Value {
    return .{ .string = s };
}

pub fn buildRequestAlloc(ar: Allocator, o: Options, prompt: []const u8) !BuildResult {
    const endpoint = switch (try resolveEndpointAlloc(ar, o)) {
        .ok => |u| u,
        .err => |e| return .{ .err = e },
    };

    var headers: std.ArrayList(types.HeaderPair) = .empty;
    try putHeader(ar, &headers, "Content-Type", "application/json");
    try putHeader(ar, &headers, "Accept", if (o.stream) "text/event-stream" else "application/json");

    var body_obj = std.json.ObjectMap.empty;
    const sends_tier = !std.mem.eql(u8, o.service_tier, "default");
    const sets_effort = o.effort.len > 0 and !std.mem.eql(u8, o.effort, "default");

    if (o.api == .gemini) {
        if (o.api_key.len > 0) try putHeader(ar, &headers, "x-goog-api-key", o.api_key);
        var part = std.json.ObjectMap.empty;
        try part.put(ar, "text", jsonStringValue(prompt));
        var parts: std.json.Array = .empty;
        try parts.append(ar, .{ .object = part });
        var content = std.json.ObjectMap.empty;
        try content.put(ar, "role", jsonStringValue("user"));
        try content.put(ar, "parts", .{ .array = parts });
        var contents: std.json.Array = .empty;
        try contents.append(ar, .{ .object = content });
        try body_obj.put(ar, "contents", .{ .array = contents });

        const eff_low = try std.ascii.allocLowerString(ar, trim(o.effort));
        if (eff_low.len > 0 and !std.mem.eql(u8, eff_low, "default")) {
            var thinking = std.json.ObjectMap.empty;
            if (std.mem.eql(u8, eff_low, "minimal") or std.mem.eql(u8, eff_low, "low") or
                std.mem.eql(u8, eff_low, "medium") or std.mem.eql(u8, eff_low, "high") or
                std.mem.eql(u8, eff_low, "xhigh"))
            {
                const eff_up = try std.ascii.allocUpperString(ar, eff_low);
                try thinking.put(ar, "thinkingLevel", jsonStringValue(eff_up));
            } else if (std.mem.eql(u8, eff_low, "none")) {
                try thinking.put(ar, "thinkingBudget", .{ .integer = 0 });
            } else if (isGeminiBudget(eff_low)) {
                const budget = std.fmt.parseInt(i64, eff_low, 10) catch unreachable;
                try thinking.put(ar, "thinkingBudget", .{ .integer = budget });
            } else {
                return .{ .err = "Use a Gemini thinking level (minimal, low, medium, high, xhigh) or a numeric thinking budget." };
            }
            var gen_cfg = std.json.ObjectMap.empty;
            try gen_cfg.put(ar, "thinkingConfig", .{ .object = thinking });
            try body_obj.put(ar, "generationConfig", .{ .object = gen_cfg });
        }

        if (std.mem.eql(u8, o.service_tier, "flex")) {
            try body_obj.put(ar, "service_tier", jsonStringValue("flex"));
        } else if (std.mem.eql(u8, o.service_tier, "fast")) {
            try body_obj.put(ar, "service_tier", jsonStringValue("priority"));
        } else if (std.mem.eql(u8, o.service_tier, "ultrafast")) {
            return .{ .err = "Gemini API service tiers are default, flex, and priority (fast)." };
        }
    } else {
        if (o.api == .messages) {
            if (o.api_key.len > 0) {
                if (o.anthropic_bearer) {
                    try putHeader(ar, &headers, "Authorization", try std.fmt.allocPrint(ar, "Bearer {s}", .{o.api_key}));
                } else {
                    try putHeader(ar, &headers, "x-api-key", o.api_key);
                }
            }
            try putHeader(ar, &headers, "anthropic-version", "2023-06-01");
            if (sends_tier) try putHeader(ar, &headers, "anthropic-beta", speed_beta);
        } else if (o.api_key.len > 0) {
            try putHeader(ar, &headers, "Authorization", try std.fmt.allocPrint(ar, "Bearer {s}", .{o.api_key}));
        }

        var msg = std.json.ObjectMap.empty;
        try msg.put(ar, "role", jsonStringValue("user"));
        if (o.codex_oauth) {
            // The native Codex route expects a streamed Responses request
            // with instructions. Keep the challenge in one user text part.
            try body_obj.put(ar, "instructions", jsonStringValue("Follow the user's instructions exactly."));
            try msg.put(ar, "type", jsonStringValue("message"));
            var part = std.json.ObjectMap.empty;
            try part.put(ar, "type", jsonStringValue("input_text"));
            try part.put(ar, "text", jsonStringValue(prompt));
            var content: std.json.Array = .empty;
            try content.append(ar, .{ .object = part });
            try msg.put(ar, "content", .{ .array = content });
        } else {
            try msg.put(ar, "content", jsonStringValue(prompt));
        }
        var messages: std.json.Array = .empty;
        try messages.append(ar, .{ .object = msg });

        switch (o.api) {
            .messages => {
                try body_obj.put(ar, "model", jsonStringValue(o.model));
                try body_obj.put(ar, "messages", .{ .array = messages });
                try body_obj.put(ar, "max_tokens", .{ .integer = 8192 });
                try body_obj.put(ar, "stream", .{ .bool = o.stream });
                if (std.mem.eql(u8, o.effort, "none")) {
                    var th = std.json.ObjectMap.empty;
                    try th.put(ar, "type", jsonStringValue("disabled"));
                    try body_obj.put(ar, "thinking", .{ .object = th });
                } else if (sets_effort) {
                    var th = std.json.ObjectMap.empty;
                    try th.put(ar, "type", jsonStringValue("adaptive"));
                    try body_obj.put(ar, "thinking", .{ .object = th });
                    var oc = std.json.ObjectMap.empty;
                    try oc.put(ar, "effort", jsonStringValue(o.effort));
                    try body_obj.put(ar, "output_config", .{ .object = oc });
                }
                if (sends_tier) try body_obj.put(ar, "speed", jsonStringValue(o.service_tier));
            },
            .responses => {
                try body_obj.put(ar, "model", jsonStringValue(o.model));
                try body_obj.put(ar, "input", .{ .array = messages });
                try body_obj.put(ar, "stream", .{ .bool = o.stream });
                try body_obj.put(ar, "store", .{ .bool = false });
                if (sets_effort) {
                    var r = std.json.ObjectMap.empty;
                    try r.put(ar, "effort", jsonStringValue(o.effort));
                    try body_obj.put(ar, "reasoning", .{ .object = r });
                }
                if (sends_tier) try body_obj.put(ar, "service_tier", jsonStringValue(o.service_tier));
            },
            .chat_completions => {
                try body_obj.put(ar, "model", jsonStringValue(o.model));
                try body_obj.put(ar, "messages", .{ .array = messages });
                try body_obj.put(ar, "stream", .{ .bool = o.stream });
                if (sets_effort) try body_obj.put(ar, "reasoning_effort", jsonStringValue(o.effort));
                if (sends_tier) try body_obj.put(ar, "service_tier", jsonStringValue(o.service_tier));
                if (o.stream) {
                    var so = std.json.ObjectMap.empty;
                    try so.put(ar, "include_usage", .{ .bool = true });
                    try body_obj.put(ar, "stream_options", .{ .object = so });
                }
            },
            .gemini => unreachable,
        }
    }

    for (o.extra_headers) |eh| {
        const k = trim(eh.name);
        const v = trim(eh.value);
        if (k.len == 0 or v.len == 0) continue;
        try putHeader(ar, &headers, k, v);
    }

    const body_json = try std.json.Stringify.valueAlloc(ar, std.json.Value{ .object = body_obj }, .{});
    return .{ .ok = .{
        .url = endpoint,
        .headers = try headers.toOwnedSlice(ar),
        .body_json = body_json,
    } };
}
