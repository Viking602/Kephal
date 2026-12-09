//! On-demand access to the original ai-logo v1.22.0 archive.
const std = @import("std");
const svg_engine = @import("svg.zig");
const icons_zip = @embedFile("assets/ai_logo/icons.zip");
pub const github_svg = "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 24 24\" fill=\"currentColor\"><path d=\"M12 2C6.477 2 2 6.484 2 12.017c0 4.425 2.865 8.18 6.839 9.504.5.092.682-.217.682-.483 0-.237-.008-.868-.013-1.703-2.782.605-3.369-1.343-3.369-1.343-.454-1.158-1.11-1.466-1.11-1.466-.908-.62.069-.608.069-.608 1.003.07 1.53 1.032 1.53 1.032.892 1.53 2.341 1.088 2.91.832.092-.647.35-1.088.636-1.338-2.22-.253-4.555-1.113-4.555-4.951 0-1.093.39-1.988 1.029-2.688-.103-.253-.446-1.272.098-2.65 0 0 .84-.27 2.75 1.026A9.564 9.564 0 0 1 12 6.844a9.59 9.59 0 0 1 2.504.337c1.909-1.296 2.747-1.027 2.747-1.027.546 1.379.202 2.398.1 2.651.64.7 1.028 1.595 1.028 2.688 0 3.848-2.339 4.695-4.566 4.943.359.309.678.92.678 1.855 0 1.338-.012 2.419-.012 2.747 0 .268.18.58.688.482A10.02 10.02 0 0 0 22 12.017C22 6.484 17.522 2 12 2Z\"/></svg>";
pub const opencode_svg = "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 24 24\" fill=\"currentColor\" fill-rule=\"evenodd\"><path d=\"M16 6H8v12h8V6zm4 16H4V2h16v20z\"/></svg>";
pub const pi_svg = "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 24 24\" fill=\"currentColor\"><path d=\"M4.25 5.5C3.56 5.5 3 6.06 3 6.75S3.56 8 4.25 8h2.5v8.25c0 1.24-.56 1.85-1.15 2.15a1.25 1.25 0 0 0 .56 2.37c1.95 0 3.09-1.56 3.09-4.52V8h5.5v8.35c0 2.42 1.32 3.9 3.35 3.9 1.15 0 2.08-.46 2.6-.96a1.25 1.25 0 1 0-1.72-1.81c-.21.2-.48.32-.88.32-.55 0-.85-.41-.85-1.45V8h2.5c.69 0 1.25-.56 1.25-1.25S20.44 5.5 19.75 5.5H4.25z\"/></svg>";
pub const dim_svg = "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 24 24\" fill=\"currentColor\"><path d=\"M12 2.5 20.5 7.25v9.5L12 21.5l-8.5-4.75v-9.5L12 2.5zm0 2.3L5.5 8.43v7.14L12 19.2l6.5-3.63V8.43L12 4.8zm0 3.2 4 2.25v3.5L12 16l-4-2.25v-3.5L12 8z\"/></svg>";
pub const magpie_svg = "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 24 24\" fill=\"currentColor\"><path d=\"M21 5.5 16.2 7c-.8-1.4-2.4-2.2-4.1-2-1.8.2-3.3 1.5-3.8 3.3l-5.3 8.9 4.9-2.1 2.5 3.4 2.2-4.4 4.1 1.3c1-.9 1.6-2.3 1.4-3.7l2.9-6.2zm-7.8 2.3a1 1 0 1 1 0 2 1 1 0 0 1 0-2z\"/></svg>";
const Allocator = std.mem.Allocator;
const Color = svg_engine.Color;
const names = @import("icon_names.zig");
pub const Variant = enum {
    mono,
    color,
    text,
    text_color,
    text_cn,
    brand,
    brand_color,
    pub fn suffix(v: Variant) []const u8 {
        return switch (v) {
            .mono => "",
            .color => "-color",
            .text => "-text",
            .text_color => "-text-color",
            .text_cn => "-text-cn",
            .brand => "-brand",
            .brand_color => "-brand-color",
        };
    }
};
fn word(comptime T: type, at: usize) T {
    return std.mem.readInt(T, icons_zip[at..][0..@sizeOf(T)], .little);
}
const eocd = icons_zip.len - 22;
pub const entry_count = word(u16, eocd + 10);
// The fixed, embedded archive is sorted. Index its central directory at compile
// time so lookups perform a binary search without a process-wide mutable cache.
const directory = blk: {
    @setEvalBranchQuota(500000);
    if (word(u32, eocd) != 0x06054b50) @compileError("invalid embedded ZIP");
    var offsets: [entry_count]u32 = undefined;
    var at: usize = word(u32, eocd + 16);
    for (&offsets) |*off| {
        if (word(u32, at) != 0x02014b50) @compileError("invalid central directory");
        off.* = @intCast(at);
        at += 46 + @as(usize, word(u16, at + 28)) + word(u16, at + 30) + word(u16, at + 32);
    }
    if (at != eocd) @compileError("incomplete ZIP index");
    break :blk offsets;
};
pub fn entryName(index: usize) []const u8 {
    const at: usize = directory[index];
    return icons_zip[at + 46 ..][0..word(u16, at + 28)];
}
pub fn readEntry(a: Allocator, index: usize) ![]u8 {
    if (index >= entry_count) return error.BrandNotFound;
    const at: usize = directory[index];
    const local: usize = word(u32, at + 42);
    const off = local + 30 + @as(usize, word(u16, local + 26)) + word(u16, local + 28);
    const data = icons_zip[off..][0..word(u32, at + 20)];
    const out = try a.alloc(u8, word(u32, at + 24));
    errdefer a.free(out);
    switch (word(u16, at + 10)) {
        0 => @memcpy(out, data),
        8 => {
            var in = std.Io.Reader.fixed(data);
            var window: [std.compress.flate.max_window_len]u8 = undefined;
            var decoder = std.compress.flate.Decompress.init(&in, .raw, &window);
            try decoder.reader.readSliceAll(out);
        },
        else => return error.UnsupportedCompression,
    }
    return out;
}
pub fn read(a: Allocator, slug: []const u8, variant: Variant) ![]u8 {
    const id = names.trim(slug);
    const suffix = variant.suffix();
    // The longest name in the complete archive bounds the lookup buffer.
    const max_len = comptime blk: {
        @setEvalBranchQuota(500000);
        var max: usize = 0;
        for (0..entry_count) |i| max = @max(max, entryName(i).len);
        break :blk max;
    };
    if (id.len == 0 or id.len > max_len - suffix.len - 4) return error.BrandNotFound;
    var buffer: [max_len]u8 = undefined;
    _ = std.ascii.lowerString(buffer[0..id.len], id);
    @memcpy(buffer[id.len..][0..suffix.len], suffix);
    @memcpy(buffer[id.len + suffix.len ..][0..4], ".svg");
    const name = buffer[0 .. id.len + suffix.len + 4];
    var lo: usize = 0;
    var hi: usize = entry_count;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        switch (std.mem.order(u8, name, entryName(mid))) {
            .eq => return readEntry(a, mid),
            .lt => hi = mid,
            .gt => lo = mid + 1,
        }
    }
    return error.BrandNotFound;
}
const eq = std.ascii.eqlIgnoreCase;
const prefix = std.ascii.startsWithIgnoreCase;
pub const BrandLookup = struct {
    svg: []u8,
    owned: bool,
    colored: bool,
    pub fn deinit(b: BrandLookup, a: Allocator) void {
        if (b.owned) a.free(b.svg);
    }
};
pub fn resolveBrandSvg(a: Allocator, raw_slug: []const u8, prefer_color: bool) !BrandLookup {
    const slug = names.trim(raw_slug);
    const custom = .{ .{ "pi", pi_svg }, .{ "dim", dim_svg }, .{ "magpie", magpie_svg } };
    inline for (custom) |item| if (eq(slug, item[0])) return .{ .svg = try a.dupe(u8, item[1]), .owned = true, .colored = false };
    if (prefer_color and !eq(slug, "openai") and !eq(slug, "kimi") and !eq(slug, "opencode") and !eq(slug, "openrouter")) {
        if (read(a, slug, .color)) |bytes| return .{ .svg = bytes, .owned = true, .colored = true } else |err| if (err != error.BrandNotFound) return err;
    }
    const bytes = read(a, slug, .mono) catch |err| {
        if (err == error.BrandNotFound and eq(slug, "opencode")) return .{ .svg = try a.dupe(u8, opencode_svg), .owned = true, .colored = false };
        return err;
    };
    return .{ .svg = bytes, .owned = true, .colored = false };
}
pub const RasterBrand = struct { rgba: []u8, colored: bool };
pub fn rasterizeBrandRect(a: Allocator, slug: []const u8, prefer_color: bool, w: u16, h: u16, mono_ink: Color, dark: bool) !RasterBrand {
    const lookup = try resolveBrandSvg(a, slug, prefer_color);
    defer lookup.deinit(a);
    const rgba = try svg_engine.rasterizeRgba(a, lookup.svg, w, h, if (lookup.colored) mono_ink else .{ 255, 255, 255, 255 }, dark);
    if (!lookup.colored) {
        const mul = @import("svg_paint.zig").mul8;
        var i: usize = 0;
        while (i < rgba.len) : (i += 4) {
            const alpha = mul(rgba[i + 3], mono_ink[3]);
            for (0..3) |k| rgba[i + k] = mul(mono_ink[k], alpha);
            rgba[i + 3] = alpha;
        }
    }
    return .{ .rgba = rgba, .colored = lookup.colored };
}
pub fn rasterizeBrand(a: Allocator, slug: []const u8, prefer_color: bool, px: u16, mono_ink: Color) !RasterBrand {
    return rasterizeBrandRect(a, slug, prefer_color, px, px, mono_ink, false);
}

threadlocal var fallback_buf: std.ArrayList(u8) = .empty;
threadlocal var name_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
threadlocal var custom_names: std.StringHashMapUnmanaged(void) = .empty;

/// Release lookup scratch and interned custom slugs on this thread.
pub fn releaseThreadStorage() void {
    fallback_buf.deinit(std.heap.page_allocator);
    fallback_buf = .empty;
    model_buf.deinit(std.heap.page_allocator);
    model_buf = .empty;
    agent_buf.deinit(std.heap.page_allocator);
    agent_buf = .empty;
    name_arena.deinit();
    name_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    custom_names = .empty;
}

/// Known aliases are static. Unchanged custom IDs borrow the input. A custom
/// ID that needs case conversion remains valid until releaseThreadStorage.
pub fn aiBrandSlug(id: []const u8) []const u8 {
    const trimmed = names.trim(id);
    var norm = names.normalized(trimmed, &fallback_buf);
    const borrowed = trimmed.ptr == norm.ptr;
    if (prefix(norm, "prov:")) {
        norm = norm[5..];
        const registered = names.trim(norm);
        inline for (.{ .{ "codex", "openai" }, .{ "claude", "claude" }, .{ "agy", "antigravity" }, .{ "pi", "pi" }, .{ "dim", "dim" } }) |entry| if (eq(registered, entry[0])) return entry[1];
    }
    if (eq(norm, "magpie") or eq(norm, "magpie-gateway") or prefix(norm, "magpie-")) return "magpie";
    if (eq(norm, "opencode") or eq(norm, "open code") or prefix(norm, "opencode-")) return "opencode";
    if (eq(norm, "anthropic-compat") or eq(norm, "custom-anthropic") or prefix(norm, "anthropic-")) return "claude";
    if (prefix(norm, "deepseek")) return "deepseek";
    if (eq(norm, "zhipu") or prefix(norm, "zhipu-") or prefix(norm, "glm")) return "zhipu";
    if (eq(norm, "kimi") or prefix(norm, "kimi-") or prefix(norm, "moonshot")) return "kimi";
    if (eq(norm, "minimax") or prefix(norm, "minimax-")) return "minimax";
    if (eq(norm, "qwen") or prefix(norm, "qwen-") or prefix(norm, "dashscope") or prefix(norm, "bailian")) return "qwen";
    if (eq(norm, "volcengine") or prefix(norm, "volc") or prefix(norm, "doubao") or prefix(norm, "ark")) return "volcengine";
    if (eq(norm, "groq") or prefix(norm, "groq-")) return "groq";
    if (eq(norm, "mistral") or prefix(norm, "mistral-")) return "mistral";
    if (eq(norm, "lmstudio") or prefix(norm, "lmstudio-") or prefix(norm, "lm-studio")) return "lmstudio";
    if (eq(norm, "vllm") or prefix(norm, "vllm-")) return "vllm";
    if (eq(norm, "newapi") or eq(norm, "oneapi") or prefix(norm, "newapi-") or prefix(norm, "oneapi-") or prefix(norm, "new-api") or prefix(norm, "one-api")) return "newapi";
    if (eq(norm, "together") or prefix(norm, "together-")) return "together";
    if (eq(norm, "fireworks") or prefix(norm, "fireworks-")) return "fireworks";
    if (eq(norm, "perplexity") or prefix(norm, "perplexity-")) return "perplexity";
    if (eq(norm, "azure") or prefix(norm, "azure-")) return "azure";
    if (eq(norm, "bedrock") or prefix(norm, "bedrock-")) return "bedrock";
    if (eq(norm, "vertex") or eq(norm, "vertexai") or prefix(norm, "vertex-")) return "vertexai";
    if (eq(norm, "nvidia") or prefix(norm, "nvidia-")) return "nvidia";
    if (eq(norm, "cohere") or prefix(norm, "cohere-")) return "cohere";
    if (eq(norm, "cerebras") or prefix(norm, "cerebras-")) return "cerebras";
    if (eq(norm, "custom-responses") or prefix(norm, "openai-")) return "openai";
    if (prefix(norm, "openrouter-")) return "openrouter";
    if (prefix(norm, "siliconflow-")) return "siliconcloud";
    if (prefix(norm, "ollama-")) return "ollama";
    if (prefix(norm, "google-") or prefix(norm, "gemini-")) return "gemini";
    if (prefix(norm, "xai-") or prefix(norm, "grok-")) return "grok";
    if (eq(norm, "codex") or eq(norm, "openai") or eq(norm, "openai-codex") or eq(norm, "chatgpt")) return "openai";
    if (eq(norm, "claude") or eq(norm, "claude code") or eq(norm, "claudecode") or eq(norm, "anthropic")) return "claude";
    if (eq(norm, "gemini") or eq(norm, "google")) return "gemini";
    if (eq(norm, "xai")) return "grok";
    if (eq(norm, "openrouter")) return "openrouter";
    if (eq(norm, "siliconflow")) return "siliconcloud";
    if (eq(norm, "ollama")) return "ollama";
    if (eq(norm, "agy") or eq(norm, "antigravity")) return "antigravity";
    if (eq(norm, "opencode") or eq(norm, "open code")) return "opencode";
    if (eq(norm, "pi") or eq(norm, "pi-coding-agent")) return "pi";
    if (eq(norm, "dim") or eq(norm, "dimcode") or eq(norm, "dimagent") or eq(norm, "dima")) return "dim";
    if (eq(norm, "chrome")) return "chrome";
    if (eq(norm, "git")) return "git";

    if (borrowed) return norm;
    if (custom_names.getKey(norm)) |existing| return existing;
    const a = name_arena.allocator();
    const key = a.dupe(u8, norm) catch @panic("out of memory normalizing provider ID");
    custom_names.put(a, key, {}) catch @panic("out of memory indexing provider ID");
    return key;
}
fn contains(input: []const u8, needle: []const u8) bool {
    return std.ascii.findIgnoreCase(input, needle) != null;
}
fn splitProvider(s: *[]const u8) []const u8 {
    const index = std.mem.findScalar(u8, s.*, '/') orelse return "";
    if (index == 0 or index + 1 == s.len) return "";
    const head = s.*[0..index];
    s.* = s.*[index + 1 ..];
    return head;
}
threadlocal var model_buf: std.ArrayList(u8) = .empty;
pub fn modelBrandSlug(runtime_id: []const u8, model: []const u8) []const u8 {
    return knownModelBrand(model) orelse aiBrandSlug(runtime_id);
}
/// Discovery can publish a short opaque ID (e.g. "neon") and a branded display name.
pub fn catalogModelBrandSlug(runtime_id: []const u8, model: []const u8, display_name: []const u8) []const u8 {
    return knownModelBrand(model) orelse modelBrandSlug(runtime_id, display_name);
}
fn knownModelBrand(model: []const u8) ?[]const u8 {
    var m = names.normalized(names.trim(model), &model_buf);
    const prov = splitProvider(&m);
    var leaf = m;
    const sub = splitProvider(&leaf);
    if (contains(m, "orchestrator") or prefix(leaf, "antigravity")) return "antigravity";
    if (prefix(leaf, "gpt") or prefix(leaf, "o1") or prefix(leaf, "o3") or prefix(leaf, "o4") or contains(m, "codex") or contains(m, "chatgpt") or (eq(prov, "openai") or eq(sub, "openai") or eq(prov, "openai-codex") or eq(sub, "openai-codex"))) return "openai";
    if (prefix(leaf, "claude") or eq(leaf, "sonnet") or eq(leaf, "opus") or eq(leaf, "haiku") or eq(leaf, "fable") or (eq(prov, "anthropic") or eq(sub, "anthropic"))) return "claude";
    if (prefix(leaf, "gemini") or (eq(prov, "gemini") or eq(sub, "gemini") or eq(prov, "google") or eq(sub, "google") or eq(prov, "google-vertex") or eq(sub, "google-vertex") or eq(prov, "google-gemini-cli") or eq(sub, "google-gemini-cli"))) return "gemini";
    if (contains(m, "deepseek") or (eq(prov, "deepseek") or eq(sub, "deepseek"))) return "deepseek";
    if (contains(m, "qwen") or (eq(prov, "qwen") or eq(sub, "qwen"))) return "qwen";
    if (contains(m, "grok") or (eq(prov, "xai") or eq(sub, "xai"))) return "grok";
    if (contains(m, "mistral") or contains(m, "devstral") or (eq(prov, "mistral") or eq(sub, "mistral"))) return "mistral";
    if (contains(m, "kimi") or (eq(prov, "kimi-coding") or eq(sub, "kimi-coding"))) return "kimi";
    if (contains(m, "minimax") or (eq(prov, "minimax") or eq(sub, "minimax"))) return "minimax";
    if (contains(m, "glm") or (eq(prov, "zai") or eq(sub, "zai") or eq(prov, "zhipu") or eq(sub, "zhipu"))) return "zhipu";
    if (contains(m, "doubao") or (eq(prov, "volcengine") or eq(sub, "volcengine") or eq(prov, "doubao") or eq(sub, "doubao"))) return "doubao";
    if (contains(m, "llama") or (eq(prov, "meta") or eq(sub, "meta") or eq(prov, "meta-llama") or eq(sub, "meta-llama"))) return "meta";
    if (contains(m, "command-") or (eq(prov, "cohere") or eq(sub, "cohere"))) return "cohere";
    const slug = aiBrandSlug(prov);
    if (eq(slug, "magpie")) return "magpie";
    if (eq(slug, "opencode")) return "opencode";
    return null;
}
pub const AgentSpec = struct { accent: u24, accent2: u24, tile: u24, grad_from: u24, grad_to: u24, logo_mono: u24, hue: u16, rainbow_rim: bool = false };
threadlocal var agent_buf: std.ArrayList(u8) = .empty;
pub fn agentSpec(runtime_id: []const u8, dark: bool) AgentSpec {
    const id = names.normalized(names.trim(runtime_id), &agent_buf);
    if (eq(id, "codex")) return if (dark) .{ .accent = 0x2DD4A4, .accent2 = 0x10A37F, .tile = 0x0E211B, .grad_from = 0x10A37F, .grad_to = 0x5EEAD4, .logo_mono = 0x9BCDBE, .hue = 160 } else .{ .accent = 0x0A7456, .accent2 = 0x10A37F, .tile = 0xE2F5EE, .grad_from = 0x0E8F6E, .grad_to = 0x22B8A0, .logo_mono = 0x276A58, .hue = 160 };
    if (eq(id, "claude")) return if (dark) .{ .accent = 0xE8875F, .accent2 = 0xD97757, .tile = 0x2A1611, .grad_from = 0xC2603E, .grad_to = 0xF4B183, .logo_mono = 0xE8875F, .hue = 18 } else .{ .accent = 0xA64824, .accent2 = 0xD97757, .tile = 0xFBEAE2, .grad_from = 0xB5532F, .grad_to = 0xE8875F, .logo_mono = 0xA64824, .hue = 18 };
    if (eq(id, "agy")) return if (dark) .{ .accent = 0x7C9BFF, .accent2 = 0x4285F4, .tile = 0x111A33, .grad_from = 0x4285F4, .grad_to = 0xA78BFA, .logo_mono = 0x7C9BFF, .hue = 228, .rainbow_rim = true } else .{ .accent = 0x3A56D4, .accent2 = 0x4285F4, .tile = 0xE6EBFD, .grad_from = 0x3B6FE0, .grad_to = 0x7C3AED, .logo_mono = 0x3A56D4, .hue = 228, .rainbow_rim = true };
    if (eq(id, "pi")) return if (dark) .{ .accent = 0xC084FC, .accent2 = 0xA855F7, .tile = 0x1F1233, .grad_from = 0x9333EA, .grad_to = 0xE879F9, .logo_mono = 0xC084FC, .hue = 288 } else .{ .accent = 0x7E22CE, .accent2 = 0x9333EA, .tile = 0xF3E8FF, .grad_from = 0x7E22CE, .grad_to = 0xC026D3, .logo_mono = 0x7E22CE, .hue = 288 };
    if (eq(id, "dim")) return if (dark) .{ .accent = 0x4ADE80, .accent2 = 0x22C55E, .tile = 0x0D2618, .grad_from = 0x16A34A, .grad_to = 0x4ADE80, .logo_mono = 0x4ADE80, .hue = 138 } else .{ .accent = 0x15803D, .accent2 = 0x16A34A, .tile = 0xDCFCE7, .grad_from = 0x15803D, .grad_to = 0x22C55E, .logo_mono = 0x15803D, .hue = 138 };
    if (eq(id, "opencode")) return if (dark) .{ .accent = 0xECEAF8, .accent2 = 0xB4AED6, .tile = 0x1A1730, .grad_from = 0x9B95BE, .grad_to = 0xECEAF8, .logo_mono = 0xC4B9DE, .hue = 250 } else .{ .accent = 0x1C1838, .accent2 = 0x4F4970, .tile = 0xECEAF5, .grad_from = 0x4F4970, .grad_to = 0x1C1838, .logo_mono = 0x51466C, .hue = 250 };
    return dynamicSpec(id, dark);
}
fn hueDistance(a: u16, b: u16) u16 {
    const diff = @max(a, b) - @min(a, b);
    return @min(diff, 360 - diff);
}
fn hsl(h: u16, s: f64, l: f64) u24 {
    const sector = @as(f64, @floatFromInt(h % 360)) / 60;
    const c = (1 - @abs(2 * l - 1)) * s;
    const x = c * (1 - @abs(@mod(sector, 2) - 1));
    const m = l - c / 2;
    const channels: [3]f64 = switch ((h % 360) / 60) {
        0 => .{ c, x, 0 },
        1 => .{ x, c, 0 },
        2 => .{ 0, c, x },
        3 => .{ 0, x, c },
        4 => .{ x, 0, c },
        else => .{ c, 0, x },
    };
    var out: u24 = 0;
    for (channels) |v| out = (out << 8) | @as(u8, @intFromFloat(@round(255 * std.math.clamp(v + m, 0, 1))));
    return out;
}
fn luminance(rgb: u24) f64 {
    var l: f64 = 0;
    for ([3]u5{ 16, 8, 0 }, [3]f64{ 0.2126, 0.7152, 0.0722 }) |shift, weight| {
        const u = @as(f64, @floatFromInt((rgb >> shift) & 255)) / 255;
        l += weight * (if (u <= 0.03928) u / 12.92 else std.math.pow(f64, (u + 0.055) / 1.055, 2.4));
    }
    return l;
}
fn dynamicSpec(id: []const u8, dark: bool) AgentSpec {
    const slots = [_]u16{ 10, 40, 70, 100, 130, 160, 190, 220, 250, 280, 310, 340 };
    var hash = std.hash.Crc32.init();
    for (id) |c| hash.update(&.{std.ascii.toLower(c)});
    const base = slots[hash.final() % slots.len];
    var hue = base;
    var best: u16 = 361;
    for (slots) |slot| {
        for ([_]u16{ 160, 18, 228, 288, 138 }) |used| {
            if (hueDistance(slot, used) < 20) break;
        } else {
            const dist = hueDistance(base, slot);
            if (dist < best) {
                best = dist;
                hue = slot;
            }
        }
    }
    var lo: f64 = 0.12;
    var hi: f64 = 0.50;
    if (!dark) for (0..32) |_| {
        const mid = (lo + hi) / 2;
        const ratio = (luminance(0xf3f2f8) + 0.05) / (luminance(hsl(hue, 0.70, mid)) + 0.05);
        if (ratio >= 5) lo = mid else hi = mid;
    };
    const accent = if (dark) hsl(hue, 0.72, 0.68) else hsl(hue, 0.70, lo);
    return .{ .accent = accent, .logo_mono = accent, .accent2 = hsl(hue, 0.60, 0.52), .tile = if (dark) hsl(hue, 0.42, 0.12) else hsl(hue, 0.60, 0.94), .grad_from = if (dark) hsl(hue, 0.60, 0.45) else hsl(hue, 0.65, 0.40), .grad_to = if (dark) hsl(hue + 18, 0.80, 0.74) else hsl(hue + 18, 0.70, 0.55), .hue = hue };
}
