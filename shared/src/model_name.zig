//! Human-readable display name resolution for raw provider/model IDs.
//! Shared by both the daemon (runtime discovery, provider catalog fetch)
//! and the GUI (Model Studio cards, Workbench model picker, settings selectors)
//! so raw IDs like `opencode/deepseek-v4.1-flash-free` never leak as titles.
const std = @import("std");
const Allocator = std.mem.Allocator;

/// Returns the model slug after the final `/` namespace prefix (if any).
pub fn stripNamespace(raw: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (std.mem.lastIndexOfScalar(u8, trimmed, '/')) |slash| {
        if (slash + 1 < trimmed.len) return trimmed[slash + 1 ..];
    }
    return trimmed;
}

/// Returns true when `name` looks like an unformatted raw model ID rather than
/// a human-readable display name.
pub fn looksLikeRawId(raw_name: []const u8, raw_id: []const u8) bool {
    const name = std.mem.trim(u8, raw_name, " \t\r\n");
    const id = std.mem.trim(u8, raw_id, " \t\r\n");
    if (name.len == 0) return true;
    if (std.mem.indexOfScalar(u8, name, ' ') != null) return false;
    // Namespace-qualified slug with no spaces (e.g. "opencode/big-pickle", "openai/gpt-5.4").
    if (std.mem.indexOfScalar(u8, name, '/') != null) return true;

    var has_upper = false;
    for (name) |ch| {
        if (std.ascii.isUpper(ch)) {
            has_upper = true;
            break;
        }
    }
    if (has_upper) return false;

    // Lowercase hyphen/underscore/colon slug (e.g. "deepseek-v4.1-flash-free", "gpt-5.4-mini").
    if (std.mem.indexOfAny(u8, name, "-_:") != null) return true;

    // Single all-lowercase token that verbatim matches the model ID (e.g. "sonnet", "opus", "hy4").
    if (id.len > 0) {
        if (std.mem.eql(u8, name, id)) return true;
        const bare_id = stripNamespace(id);
        if (bare_id.len > 0 and std.mem.eql(u8, name, bare_id)) return true;
    }
    return false;
}

/// Resolves a clean display name for `(raw_name, raw_id)`.
/// If `raw_name` is already a proper display name (e.g. `"DeepSeek V4.1 Flash 1214 Free"`,
/// `"MiMo-V2.6-Flash Free"`, `"GLM-5.4"`), it returns a trimmed slice referencing `raw_name`
/// (zero allocation). Otherwise it allocates and formats a clean human-readable name.
pub fn resolveDisplayName(a: Allocator, raw_name: []const u8, raw_id: []const u8) ![]const u8 {
    const name = std.mem.trim(u8, raw_name, " \t\r\n");
    const id = std.mem.trim(u8, raw_id, " \t\r\n");
    if (!looksLikeRawId(name, id)) return name;
    const source = if (id.len > 0) id else name;
    if (source.len == 0) return "";
    return try formatModelIdAlloc(a, source);
}

/// Like `resolveDisplayName`, but always returns an owned allocation in `a`.
pub fn resolveDisplayNameAlloc(a: Allocator, raw_name: []const u8, raw_id: []const u8) ![]u8 {
    const name = std.mem.trim(u8, raw_name, " \t\r\n");
    const id = std.mem.trim(u8, raw_id, " \t\r\n");
    if (!looksLikeRawId(name, id)) return try a.dupe(u8, name);
    const source = if (id.len > 0) id else name;
    if (source.len == 0) return try a.dupe(u8, "");
    return try formatModelIdAlloc(a, source);
}

const brand_map = [_][2][]const u8{
    .{ "gpt", "GPT" },
    .{ "chatgpt", "ChatGPT" },
    .{ "openai", "OpenAI" },
    .{ "codex", "Codex" },
    .{ "claude", "Claude" },
    .{ "gemini", "Gemini" },
    .{ "deepseek", "DeepSeek" },
    .{ "mimo", "MiMo" },
    .{ "minimax", "MiniMax" },
    .{ "glm", "GLM" },
    .{ "qwen", "Qwen" },
    .{ "qwq", "QwQ" },
    .{ "qvq", "QvQ" },
    .{ "longcat", "LongCat" },
    .{ "subq", "SubQ" },
    .{ "nemotron", "Nemotron" },
    .{ "kimi", "Kimi" },
    .{ "grok", "Grok" },
    .{ "llama", "Llama" },
    .{ "mistral", "Mistral" },
    .{ "mixtral", "Mixtral" },
    .{ "codestral", "Codestral" },
    .{ "devstral", "Devstral" },
    .{ "pixtral", "Pixtral" },
    .{ "doubao", "Doubao" },
    .{ "ernie", "ERNIE" },
    .{ "hunyuan", "Hunyuan" },
    .{ "gemma", "Gemma" },
    .{ "phi", "Phi" },
    .{ "yi", "Yi" },
    .{ "step", "Step" },
    .{ "vl", "VL" },
    .{ "ai", "AI" },
    .{ "it", "IT" },
    .{ "moe", "MoE" },
    .{ "ocr", "OCR" },
    .{ "tts", "TTS" },
    .{ "asr", "ASR" },
    .{ "hd", "HD" },
    .{ "xl", "XL" },
    .{ "xxl", "XXL" },
    .{ "oss", "OSS" },
    .{ "fp8", "FP8" },
    .{ "bf16", "BF16" },
    .{ "awq", "AWQ" },
};

const glued_prefixes = [_][2][]const u8{
    .{ "deepseek", "DeepSeek" },
    .{ "minimax", "MiniMax" },
    .{ "longcat", "LongCat" },
    .{ "qwen", "Qwen" },
    .{ "llama", "Llama" },
    .{ "gemma", "Gemma" },
    .{ "glm", "GLM" },
    .{ "gpt", "GPT" },
    .{ "mimo", "MiMo" },
    .{ "kimi", "Kimi" },
    .{ "grok", "Grok" },
    .{ "subq", "SubQ" },
};

fn isSingleDigit(tok: []const u8) bool {
    return tok.len == 1 and std.ascii.isDigit(tok[0]);
}

fn isSizeToken(tok: []const u8) bool {
    if (tok.len < 2) return false;
    const last = std.ascii.toLower(tok[tok.len - 1]);
    if (last != 'b' and last != 'k' and last != 'm' and last != 't') return false;
    var saw_digit = false;
    for (tok[0 .. tok.len - 1]) |ch| {
        if (std.ascii.isDigit(ch)) {
            saw_digit = true;
        } else if (ch != '.') {
            return false;
        }
    }
    return saw_digit;
}

fn isVersionOrSeriesToken(tok: []const u8) bool {
    // e.g. v4.1, v2.6, r1, k2, k3, m2, m3.1, a22b (excluding OpenAI o1/o3/o4)
    if (tok.len < 2) return false;
    const first = std.ascii.toLower(tok[0]);
    if (!std.ascii.isAlphabetic(first) or first == 'o') return false;
    if (!std.ascii.isDigit(tok[1])) return false;
    for (tok[1..]) |ch| {
        if (!std.ascii.isDigit(ch) and ch != '.' and !std.ascii.isAlphabetic(ch)) return false;
    }
    return true;
}

fn isOpenAiOToken(tok: []const u8) bool {
    if (tok.len < 2) return false;
    if (std.ascii.toLower(tok[0]) != 'o') return false;
    for (tok[1..]) |ch| {
        if (!std.ascii.isDigit(ch)) return false;
    }
    return true;
}

fn isHyphenJoinedFamily(tok: []const u8) bool {
    return std.ascii.eqlIgnoreCase(tok, "gpt") or std.ascii.eqlIgnoreCase(tok, "glm");
}

fn startsWithDigitOrV(tok: []const u8) bool {
    if (tok.len == 0) return false;
    if (std.ascii.isDigit(tok[0])) return true;
    return tok.len >= 2 and std.ascii.toLower(tok[0]) == 'v' and std.ascii.isDigit(tok[1]);
}

fn appendFormattedToken(a: Allocator, out: *std.ArrayList(u8), tok: []const u8) !void {
    if (tok.len == 0) return;

    // 1. Exact brand / acronym match.
    for (brand_map) |pair| {
        if (std.ascii.eqlIgnoreCase(tok, pair[0])) {
            try out.appendSlice(a, pair[1]);
            return;
        }
    }

    // 2. OpenAI o1 / o3 / o4 (keep lowercase 'o').
    if (isOpenAiOToken(tok)) {
        try out.append(a, 'o');
        try out.appendSlice(a, tok[1..]);
        return;
    }

    // 3. Parameter/context size tokens like 40b, 70b, 1.5b, 128k, 1m -> 40B, 70B, 1.5B, 128K, 1M.
    if (isSizeToken(tok)) {
        try out.appendSlice(a, tok[0 .. tok.len - 1]);
        try out.append(a, std.ascii.toUpper(tok[tok.len - 1]));
        return;
    }

    // 4. Version/series tokens like v4.1, v2.6, r1, k3.1, m2, a22b -> V4.1, V2.6, R1, K3.1, M2, A22B.
    if (isVersionOrSeriesToken(tok)) {
        try out.append(a, std.ascii.toUpper(tok[0]));
        for (tok[1..]) |ch| {
            try out.append(a, if (std.ascii.isAlphabetic(ch)) std.ascii.toUpper(ch) else ch);
        }
        return;
    }

    // 5. Glued brand+version tokens like qwen3.7, llama4, gpt4o, glm4.5v -> Qwen3.7, Llama4, GPT4o, GLM4.5V.
    for (glued_prefixes) |pair| {
        const pref = pair[0];
        if (tok.len > pref.len and std.ascii.startsWithIgnoreCase(tok, pref) and std.ascii.isDigit(tok[pref.len])) {
            try out.appendSlice(a, pair[1]);
            const tail = tok[pref.len..];
            // Uppercase trailing single-letter suffix like 'v' in glm4.5v, keep 'o' in gpt4o lowercase.
            for (tail, 0..) |ch, idx| {
                if (idx + 1 == tail.len and std.ascii.isAlphabetic(ch) and std.ascii.toLower(ch) != 'o') {
                    try out.append(a, std.ascii.toUpper(ch));
                } else {
                    try out.append(a, std.ascii.toLower(ch));
                }
            }
            return;
        }
    }

    // 6. Bracketed context tag like [1m] -> (1M).
    if (tok.len >= 3 and tok[0] == '[' and tok[tok.len - 1] == ']') {
        const inner = tok[1 .. tok.len - 1];
        try out.append(a, '(');
        if (isSizeToken(inner)) {
            try out.appendSlice(a, inner[0 .. inner.len - 1]);
            try out.append(a, std.ascii.toUpper(inner[inner.len - 1]));
        } else {
            try out.appendSlice(a, inner);
        }
        try out.append(a, ')');
        return;
    }

    // 7. Default Title Case.
    try out.append(a, std.ascii.toUpper(tok[0]));
    for (tok[1..]) |ch| try out.append(a, std.ascii.toLower(ch));
}

/// Formats a raw model identifier (e.g. `opencode/deepseek-v4.1-flash-free`,
/// `openai-codex/gpt-5.4-mini`, `claude-sonnet-4-6`) into a clean display name.
pub fn formatModelIdAlloc(a: Allocator, raw_id: []const u8) ![]u8 {
    const bare = stripNamespace(raw_id);
    if (bare.len == 0) return try a.dupe(u8, "");

    var tokens: std.ArrayList([]const u8) = .empty;
    defer tokens.deinit(a);
    var it = std.mem.tokenizeAny(u8, bare, "-_: ");
    while (it.next()) |tok| try tokens.append(a, tok);
    if (tokens.items.len == 0) return try a.dupe(u8, bare);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);

    var i: usize = 0;
    while (i < tokens.items.len) : (i += 1) {
        const tok = tokens.items[i];
        if (out.items.len > 0) {
            const prev = tokens.items[i - 1];
            const join_hyphen = isHyphenJoinedFamily(prev) and startsWithDigitOrV(tok);
            try out.append(a, if (join_hyphen) '-' else ' ');
        }
        // Collapse consecutive single-digit version pairs like `claude-opus-4-6` -> `Claude Opus 4.6`,
        // `claude-3-7-sonnet` -> `Claude 3.7 Sonnet`, `claude-opus-5-5` -> `Claude Opus 5.5`.
        if (isSingleDigit(tok) and i + 1 < tokens.items.len and isSingleDigit(tokens.items[i + 1]) and
            (i + 2 >= tokens.items.len or !isSingleDigit(tokens.items[i + 2])))
        {
            try out.appendSlice(a, tok);
            try out.append(a, '.');
            try out.appendSlice(a, tokens.items[i + 1]);
            i += 1;
            continue;
        }
        try appendFormattedToken(a, &out, tok);
    }
    return try out.toOwnedSlice(a);
}

test "formats OpenCode 2 free model IDs into human-readable display names" {
    const a = std.testing.allocator;
    const cases = [_][2][]const u8{
        .{ "opencode/big-pickle", "Big Pickle" },
        .{ "opencode/deepseek-v4.1-flash-free", "DeepSeek V4.1 Flash Free" },
        .{ "opencode/flint-40b-free", "Flint 40B Free" },
        .{ "opencode/hy4-flash-free", "Hy4 Flash Free" },
        .{ "opencode/iceman-free", "Iceman Free" },
        .{ "opencode/mimo-v2.6-flash-free", "MiMo V2.6 Flash Free" },
        .{ "opencode/muse-ember-1.1-free", "Muse Ember 1.1 Free" },
        .{ "opencode/nemotron-3.5-lightning-free", "Nemotron 3.5 Lightning Free" },
        .{ "opencode/nemotron-3.5-super-vl-free", "Nemotron 3.5 Super VL Free" },
        .{ "opencode/seaglass-alpha-free", "Seaglass Alpha Free" },
        .{ "opencode/subq-savant-1.4-free", "SubQ Savant 1.4 Free" },
        .{ "opencode/tidepool-alpha-free", "Tidepool Alpha Free" },
        .{ "opencode/tinsel-alpha-free", "Tinsel Alpha Free" },
    };
    for (cases) |c| {
        const got = try resolveDisplayNameAlloc(a, c[0], c[0]);
        defer a.free(got);
        try std.testing.expectEqualStrings(c[1], got);
    }
}

test "formats common multi-provider model IDs and preserves real display names" {
    const a = std.testing.allocator;
    const cases = [_][3][]const u8{
        // (raw_name, raw_id, expected)
        .{ "", "openai-codex/gpt-5.4-mini", "GPT-5.4 Mini" },
        .{ "gpt-5.4-codex", "gpt-5.4-codex", "GPT-5.4 Codex" },
        .{ "claude-sonnet-4-6", "claude-sonnet-4-6", "Claude Sonnet 4.6" },
        .{ "claude-opus-5-5", "claude-opus-5-5", "Claude Opus 5.5" },
        .{ "glm-5.4", "glm-5.4", "GLM-5.4" },
        .{ "qwen3.8-max", "qwen3.8-max", "Qwen3.8 Max" },
        .{ "deepseek/deepseek-r1:free", "deepseek/deepseek-r1:free", "DeepSeek R1 Free" },
        .{ "o3-mini", "o3-mini", "o3 Mini" },
        .{ "minimax-m3.1-flash", "minimax-m3.1-flash", "MiniMax M3.1 Flash" },
        // Real display names are preserved verbatim:
        .{ "DeepSeek V4.1 Flash 1214 Free", "opencode/deepseek-v4.1-flash-free", "DeepSeek V4.1 Flash 1214 Free" },
        .{ "MiMo-V2.6-Flash Free", "opencode/mimo-v2.6-flash-free", "MiMo-V2.6-Flash Free" },
        .{ "Orchestrator", "gemini-pro-orchestrator-neon", "Orchestrator" },
        .{ "GLM-5.3-Flash", "glm-5.3-flash", "GLM-5.3-Flash" },
    };
    for (cases) |c| {
        const got = try resolveDisplayNameAlloc(a, c[0], c[1]);
        defer a.free(got);
        try std.testing.expectEqualStrings(c[2], got);
    }
}
