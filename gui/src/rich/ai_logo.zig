//! On-demand access to the original ai-logo v1.22.0 archive.
const std = @import("std");
const svg_engine = @import("svg.zig");
const icons_zip = @embedFile("assets/ai_logo/icons.zip");
pub const github_svg = "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 24 24\" fill=\"currentColor\"><path d=\"M12 2C6.477 2 2 6.484 2 12.017c0 4.425 2.865 8.18 6.839 9.504.5.092.682-.217.682-.483 0-.237-.008-.868-.013-1.703-2.782.605-3.369-1.343-3.369-1.343-.454-1.158-1.11-1.466-1.11-1.466-.908-.62.069-.608.069-.608 1.003.07 1.53 1.032 1.53 1.032.892 1.53 2.341 1.088 2.91.832.092-.647.35-1.088.636-1.338-2.22-.253-4.555-1.113-4.555-4.951 0-1.093.39-1.988 1.029-2.688-.103-.253-.446-1.272.098-2.65 0 0 .84-.27 2.75 1.026A9.564 9.564 0 0 1 12 6.844a9.59 9.59 0 0 1 2.504.337c1.909-1.296 2.747-1.027 2.747-1.027.546 1.379.202 2.398.1 2.651.64.7 1.028 1.595 1.028 2.688 0 3.848-2.339 4.695-4.566 4.943.359.309.678.92.678 1.855 0 1.338-.012 2.419-.012 2.747 0 .268.18.58.688.482A10.02 10.02 0 0 0 22 12.017C22 6.484 17.522 2 12 2Z\"/></svg>";
pub const opencode_svg = "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 24 24\" fill=\"currentColor\" fill-rule=\"evenodd\"><path d=\"M16 6H8v12h8V6zm4 16H4V2h16v20z\"/></svg>";
pub const pi_svg = "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 24 24\" fill=\"currentColor\"><path d=\"M4.25 5.5C3.56 5.5 3 6.06 3 6.75S3.56 8 4.25 8h2.5v8.25c0 1.24-.56 1.85-1.15 2.15a1.25 1.25 0 0 0 .56 2.37c1.95 0 3.09-1.56 3.09-4.52V8h5.5v8.35c0 2.42 1.32 3.9 3.35 3.9 1.15 0 2.08-.46 2.6-.96a1.25 1.25 0 1 0-1.72-1.81c-.21.2-.48.32-.88.32-.55 0-.85-.41-.85-1.45V8h2.5c.69 0 1.25-.56 1.25-1.25S20.44 5.5 19.75 5.5H4.25z\"/></svg>";
pub const dim_svg = "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 24 24\" fill=\"currentColor\"><path d=\"M12 2.5 20.5 7.25v9.5L12 21.5l-8.5-4.75v-9.5L12 2.5zm0 2.3L5.5 8.43v7.14L12 19.2l6.5-3.63V8.43L12 4.8zm0 3.2 4 2.25v3.5L12 16l-4-2.25v-3.5L12 8z\"/></svg>";
pub const magpie_svg = "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 24 24\" fill=\"currentColor\"><path d=\"M21 5.5 16.2 7c-.8-1.4-2.4-2.2-4.1-2-1.8.2-3.3 1.5-3.8 3.3l-5.3 8.9 4.9-2.1 2.5 3.4 2.2-4.4 4.1 1.3c1-.9 1.6-2.3 1.4-3.7l2.9-6.2zm-7.8 2.3a1 1 0 1 1 0 2 1 1 0 0 1 0-2z\"/></svg>";
pub const reflection_svg = "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 24 24\" fill=\"currentColor\" fill-rule=\"evenodd\"><path d=\"M6.25 6.75a5.25 5.25 0 1 0 0 10.5 5.25 5.25 0 0 0 0-10.5Zm0 1.8a3.45 3.45 0 1 1 0 6.9 3.45 3.45 0 0 1 0-6.9ZM17.75 6.75a5.25 5.25 0 1 0 0 10.5 5.25 5.25 0 0 0 0-10.5Z\"/></svg>";
pub const subq_color_svg = "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 48 48\"><rect width=\"16\" height=\"16\" fill=\"#FFE237\"/><rect x=\"16\" y=\"16\" width=\"16\" height=\"16\" fill=\"#999489\"/><rect x=\"32\" width=\"16\" height=\"16\" fill=\"#EB521E\"/><rect y=\"32\" width=\"16\" height=\"16\" fill=\"#3F7D31\"/><rect x=\"32\" y=\"32\" width=\"16\" height=\"16\" fill=\"#0834BC\"/></svg>";
pub const subq_mono_svg = "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 48 48\" fill=\"currentColor\"><rect width=\"16\" height=\"16\"/><rect x=\"16\" y=\"16\" width=\"16\" height=\"16\"/><rect x=\"32\" width=\"16\" height=\"16\"/><rect y=\"32\" width=\"16\" height=\"16\"/><rect x=\"32\" y=\"32\" width=\"16\" height=\"16\"/></svg>";
pub const thinkingmachines_svg = "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 24 24\" fill=\"currentColor\"><path d=\"M3 3h5v2H5v3H3V3zm13 0h5v5h-2V5h-3V3zM3 16h2v3h3v2H3v-5zm16 0h2v5h-5v-2h3v-3z\"/></svg>";
pub const writer_svg = "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"-4 -1 38 38\" fill=\"currentColor\"><path d=\"M4.75 34.96 1 0h6.84l1.96 22.06L11.75 0h6.52l1.87 22.06L22.02 0h6.93l-3.83 34.96h-8.39l-1.75-16.85-1.67 16.85H4.75Z\"/></svg>";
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
pub const entry_count: usize = word(u16, eocd + 10);
// The fixed, embedded archive is sorted. Index its central directory lazily on
// first lookup (~5 microseconds at runtime) instead of scanning 2.6 MiB inside
// comptime Sema on every build.
var dir_state: std.atomic.Value(u8) = .init(0);
var dir_offsets: [entry_count]u32 = undefined;
fn initDirectory() void {
    if (word(u32, eocd) != 0x06054b50) @panic("invalid embedded ZIP");
    var at: usize = word(u32, eocd + 16);
    for (&dir_offsets) |*off| {
        if (word(u32, at) != 0x02014b50) @panic("invalid central directory");
        off.* = @intCast(at);
        at += 46 + @as(usize, word(u16, at + 28)) + word(u16, at + 30) + word(u16, at + 32);
    }
    if (at != eocd) @panic("incomplete ZIP index");
}
inline fn directory() *const [entry_count]u32 {
    if (dir_state.load(.acquire) != 2) {
        if (dir_state.cmpxchgStrong(0, 1, .acq_rel, .acquire) == null) {
            initDirectory();
            dir_state.store(2, .release);
        } else {
            while (dir_state.load(.acquire) != 2) std.atomic.spinLoopHint();
        }
    }
    return &dir_offsets;
}
pub fn entryName(index: usize) []const u8 {
    const at: usize = directory()[index];
    return icons_zip[at + 46 ..][0..word(u16, at + 28)];
}
pub fn readEntry(a: Allocator, index: usize) ![]u8 {
    if (index >= entry_count) return error.BrandNotFound;
    const at: usize = directory()[index];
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
const max_entry_name: usize = 64;

fn entryIndex(slug: []const u8, variant: Variant) ?usize {
    const id = names.trim(slug);
    const suffix = variant.suffix();
    if (id.len == 0 or id.len > max_entry_name - suffix.len - 4) return null;
    var buffer: [max_entry_name]u8 = undefined;
    _ = std.ascii.lowerString(buffer[0..id.len], id);
    @memcpy(buffer[id.len..][0..suffix.len], suffix);
    @memcpy(buffer[id.len + suffix.len ..][0..4], ".svg");
    const name = buffer[0 .. id.len + suffix.len + 4];
    var lo: usize = 0;
    var hi: usize = entry_count;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        switch (std.mem.order(u8, name, entryName(mid))) {
            .eq => return mid,
            .lt => hi = mid,
            .gt => lo = mid + 1,
        }
    }
    return null;
}

pub fn read(a: Allocator, slug: []const u8, variant: Variant) ![]u8 {
    return readEntry(a, entryIndex(slug, variant) orelse return error.BrandNotFound);
}
const eq = std.ascii.eqlIgnoreCase;
const prefix = std.ascii.startsWithIgnoreCase;
pub const BrandLookup = struct {
    svg: []const u8,
    owned: bool,
    colored: bool,
    pub fn deinit(b: BrandLookup, a: Allocator) void {
        if (b.owned) a.free(b.svg);
    }
};

const BrandSource = struct {
    index: ?usize = null,
    inline_svg: []const u8 = "",
    colored: bool = false,
};

fn brandSource(slug: []const u8, prefer_color: bool) ?BrandSource {
    inline for (.{ .{ "pi", pi_svg }, .{ "dim", dim_svg }, .{ "magpie", magpie_svg } }) |item| {
        if (eq(slug, item[0])) return .{ .inline_svg = item[1] };
    }
    inline for (.{
        .{ "opencode", opencode_svg },                 .{ "reflection", reflection_svg },
        .{ "thinkingmachines", thinkingmachines_svg }, .{ "writer", writer_svg },
    }) |item| {
        if (eq(slug, item[0])) return .{ .index = entryIndex(slug, .mono), .inline_svg = item[1] };
    }
    if (eq(slug, "subq")) return .{
        .index = entryIndex(slug, if (prefer_color) .color else .mono),
        .inline_svg = if (prefer_color) subq_color_svg else subq_mono_svg,
        .colored = prefer_color,
    };
    if (prefer_color and !eq(slug, "openai") and !eq(slug, "kimi") and !eq(slug, "voyage")) {
        if (entryIndex(slug, .color)) |index| return .{ .index = index, .colored = true };
    }
    return .{ .index = entryIndex(slug, .mono) orelse return null };
}

pub fn resolveBrandSvg(a: Allocator, raw_slug: []const u8, prefer_color: bool) !BrandLookup {
    const src = brandSource(names.trim(raw_slug), prefer_color) orelse return error.BrandNotFound;
    return .{
        .svg = if (src.index) |i| try readEntry(a, i) else src.inline_svg,
        .owned = src.index != null,
        .colored = src.colored,
    };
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

const provider_aliases = std.StaticStringMapWithEql([]const u8, eq).initComptime(.{
    .{ "01-ai", "yi" },
    .{ "01ai", "yi" },
    .{ "302ai", "ai302" },
    .{ "agy", "antigravity" },
    .{ "ai2", "ai2" },
    .{ "ai21", "ai21" },
    .{ "ai302", "ai302" },
    .{ "aihubmix", "aihubmix" },
    .{ "aion", "aionlabs" },
    .{ "aion-labs", "aionlabs" },
    .{ "aionlabs", "aionlabs" },
    .{ "aleph-alpha", "alephalpha" },
    .{ "alephalpha", "alephalpha" },
    .{ "alibaba", "qwen" },
    .{ "alibabacloud", "qwen" },
    .{ "allenai", "ai2" },
    .{ "amazon", "aws" },
    .{ "amazon-bedrock", "bedrock" },
    .{ "amazon-fmr", "aws" },
    .{ "amd", "amd" },
    .{ "amd-tokenlab", "amd" },
    .{ "amp", "amp" },
    .{ "ant-group", "antgroup" },
    .{ "antgroup", "antgroup" },
    .{ "anthropic", "claude" },
    .{ "anthropic-compat", "claude" },
    .{ "antigravity", "antigravity" },
    .{ "anyscale", "anyscale" },
    .{ "apple", "apple" },
    .{ "arcee", "arcee" },
    .{ "arcee-ai", "arcee" },
    .{ "assemblyai", "assemblyai" },
    .{ "atlascloud", "atlascloud" },
    .{ "aws", "aws" },
    .{ "aws-bedrock", "bedrock" },
    .{ "aya", "aya" },
    .{ "azure", "azure" },
    .{ "baai", "baai" },
    .{ "baichuan", "baichuan" },
    .{ "baidu", "wenxin" },
    .{ "baiducloud", "wenxin" },
    .{ "bailing", "antgroup" },
    .{ "baseten", "baseten" },
    .{ "bedrock", "bedrock" },
    .{ "bfl", "bfl" },
    .{ "bigmodel", "zhipu" },
    .{ "black-forest-labs", "bfl" },
    .{ "bytedance", "bytedance" },
    .{ "bytedance-seed", "doubao" },
    .{ "byteplus", "bytedance" },
    .{ "cerebras", "cerebras" },
    .{ "chatglm", "zhipu" },
    .{ "chatgpt", "openai" },
    .{ "chrome", "chrome" },
    .{ "claude", "claude" },
    .{ "claude code", "claude" },
    .{ "claudecode", "claude" },
    .{ "cline", "cline" },
    .{ "cline-pass", "cline" },
    .{ "cloudflare", "cloudflare" },
    .{ "cloudflare-ai-gateway", "cloudflare" },
    .{ "cloudflare-workers-ai", "cloudflare" },
    .{ "codex", "openai" },
    .{ "cognitivecomputations", "dolphin" },
    .{ "cohere", "cohere" },
    .{ "coherelabs", "cohere" },
    .{ "copilot", "githubcopilot" },
    .{ "crusoe", "crusoe" },
    .{ "cursor", "cursor" },
    .{ "custom-anthropic", "claude" },
    .{ "custom-responses", "openai" },
    .{ "databricks", "databricks" },
    .{ "dbrx", "dbrx" },
    .{ "deepinfra", "deepinfra" },
    .{ "devin", "devin" },
    .{ "digitalocean", "digitalocean" },
    .{ "dim", "dim" },
    .{ "dima", "dim" },
    .{ "dimagent", "dim" },
    .{ "dimcode", "dim" },
    .{ "dolphin", "dolphin" },
    .{ "doubao", "doubao" },
    .{ "dphn", "dolphin" },
    .{ "elevenlabs", "elevenlabs" },
    .{ "fal", "fal" },
    .{ "fal-ai", "fal" },
    .{ "featherless", "featherless" },
    .{ "featherless-ai", "featherless" },
    .{ "fireworks", "fireworks" },
    .{ "fireworks-ai", "fireworks" },
    .{ "fish-audio", "fishaudio" },
    .{ "fishaudio", "fishaudio" },
    .{ "flux", "flux" },
    .{ "friendli", "friendli" },
    .{ "gemini", "gemini" },
    .{ "gemma", "gemma" },
    .{ "git", "git" },
    .{ "github", "github" },
    .{ "github-copilot", "githubcopilot" },
    .{ "github-models", "github" },
    .{ "githubcopilot", "githubcopilot" },
    .{ "gitlab", "gitlab" },
    .{ "google", "gemini" },
    .{ "google-vertex", "vertexai" },
    .{ "goose", "goose" },
    .{ "grok", "grok" },
    .{ "groq", "groq" },
    .{ "hailuo", "hailuo" },
    .{ "happyhorse", "happyhorse" },
    .{ "hetzner", "hetzner" },
    .{ "huawei", "huawei" },
    .{ "huaweicloud", "huawei" },
    .{ "huggingface", "huggingface" },
    .{ "hunyuan", "hunyuan" },
    .{ "hyperbolic", "hyperbolic" },
    .{ "ibm", "ibm" },
    .{ "ibm-granite", "ibm" },
    .{ "ideogram", "ideogram" },
    .{ "ideogramai", "ideogram" },
    .{ "iflytek", "spark" },
    .{ "inception", "inception" },
    .{ "inclusionai", "antgroup" },
    .{ "inference", "inference" },
    .{ "inference-net", "inference" },
    .{ "inflection", "inflection" },
    .{ "intel", "intel" },
    .{ "internlm", "internlm" },
    .{ "jimeng", "jimeng" },
    .{ "jina", "jina" },
    .{ "kilocode", "kilocode" },
    .{ "kimi", "kimi" },
    .{ "kiro", "kiro" },
    .{ "kling", "kling" },
    .{ "klingai", "kling" },
    .{ "kuaishou", "kwaipilot" },
    .{ "kunlun", "skywork" },
    .{ "kwaikat", "kwaipilot" },
    .{ "kwaipilot", "kwaipilot" },
    .{ "lg", "lg" },
    .{ "lgai", "lg" },
    .{ "liquid", "liquid" },
    .{ "lmstudio", "lmstudio" },
    .{ "longcat", "longcat" },
    .{ "luma", "luma" },
    .{ "lumalabs", "luma" },
    .{ "magpie", "magpie" },
    .{ "magpie-gateway", "magpie" },
    .{ "meituan", "meituan" },
    .{ "meituan-longcat", "longcat" },
    .{ "meta", "meta" },
    .{ "meta-llama", "meta" },
    .{ "meta-models", "meta" },
    .{ "metaai", "meta" },
    .{ "microsoft", "microsoft" },
    .{ "midjourney", "midjourney" },
    .{ "minimax", "minimax" },
    .{ "minimaxai", "minimax" },
    .{ "mistral", "mistral" },
    .{ "mistralai", "mistral" },
    .{ "modelscope", "modelscope" },
    .{ "moonshotai", "kimi" },
    .{ "morph", "morph" },
    .{ "nanobanana", "nanobanana" },
    .{ "naver", "naver" },
    .{ "nebius", "nebius" },
    .{ "newapi", "newapi" },
    .{ "nous", "nousresearch" },
    .{ "nousresearch", "nousresearch" },
    .{ "nova", "nova" },
    .{ "novita", "novita" },
    .{ "novita-ai", "novita" },
    .{ "nvidia", "nvidia" },
    .{ "ollama", "ollama" },
    .{ "oneapi", "newapi" },
    .{ "open code", "opencode" },
    .{ "openai", "openai" },
    .{ "openai-codex", "openai" },
    .{ "opencode", "opencode" },
    .{ "openrouter", "openrouter" },
    .{ "paddlepaddle", "wenxin" },
    .{ "perplexity", "perplexity" },
    .{ "pi", "pi" },
    .{ "pi-coding-agent", "pi" },
    .{ "pika", "pika" },
    .{ "poe", "poe" },
    .{ "poolside", "poolside" },
    .{ "ppio", "ppio" },
    .{ "qianfan", "wenxin" },
    .{ "qiniu", "qiniu" },
    .{ "qiniu-ai", "qiniu" },
    .{ "qoder", "qoder" },
    .{ "qwen", "qwen" },
    .{ "recraft", "recraft" },
    .{ "reflection", "reflection" },
    .{ "reflection-ai", "reflection" },
    .{ "relace", "relace" },
    .{ "replicate", "replicate" },
    .{ "roocode", "roocode" },
    .{ "runway", "runway" },
    .{ "runwayml", "runway" },
    .{ "rwkv", "rwkv" },
    .{ "sambanova", "sambanova" },
    .{ "sap", "sap" },
    .{ "sap-ai-core", "sap" },
    .{ "scaleway", "scaleway" },
    .{ "sensenova", "sensenova" },
    .{ "sensetime", "sensenova" },
    .{ "shanghai-ai-lab", "internlm" },
    .{ "siliconcloud", "siliconcloud" },
    .{ "siliconflow", "siliconcloud" },
    .{ "skywork", "skywork" },
    .{ "snowflake", "snowflake" },
    .{ "sora", "sora" },
    .{ "spacexai", "grok" },
    .{ "spark", "spark" },
    .{ "sparkdesk", "spark" },
    .{ "stability", "stability" },
    .{ "stepfun", "stepfun" },
    .{ "submodel", "submodel" },
    .{ "subq", "subq" },
    .{ "subquadratic", "subq" },
    .{ "suno", "suno" },
    .{ "tencent", "tencent" },
    .{ "tencentcloud", "tencent" },
    .{ "thinking-machines", "thinkingmachines" },
    .{ "thinkingmachines", "thinkingmachines" },
    .{ "tiangong", "tiangong" },
    .{ "tii", "tii" },
    .{ "tiiuae", "tii" },
    .{ "together", "together" },
    .{ "togetherai", "together" },
    .{ "tongyi", "qwen" },
    .{ "topazlabs", "topazlabs" },
    .{ "topazlabs-co", "topazlabs" },
    .{ "trae", "trae" },
    .{ "udio", "udio" },
    .{ "unsloth", "unsloth" },
    .{ "upstage", "upstage" },
    .{ "venice", "venice" },
    .{ "vercel", "vercel" },
    .{ "vertex", "vertexai" },
    .{ "vertexai", "vertexai" },
    .{ "vidu", "vidu" },
    .{ "vllm", "vllm" },
    .{ "volcengine", "volcengine" },
    .{ "voyage", "voyage" },
    .{ "vultr", "vultr" },
    .{ "watsonx", "ibm" },
    .{ "wenxin", "wenxin" },
    .{ "windsurf", "windsurf" },
    .{ "workersai", "workersai" },
    .{ "writer", "writer" },
    .{ "x-ai", "grok" },
    .{ "xai", "grok" },
    .{ "xfyun", "spark" },
    .{ "xiaomi", "xiaomi" },
    .{ "xiaomimimo", "xiaomi" },
    .{ "yi", "yi" },
    .{ "z-ai", "zhipu" },
    .{ "zai", "zhipu" },
    .{ "zai-org", "zhipu" },
    .{ "zenmux", "zenmux" },
    .{ "zeroone", "yi" },
    .{ "zhipu", "zhipu" },
    .{ "zhipuai", "zhipu" },
});

const provider_prefixes = [_][2][]const u8{
    .{ "magpie-", "magpie" },
    .{ "opencode-", "opencode" },
    .{ "anthropic-", "claude" },
    .{ "deepseek", "deepseek" },
    .{ "zhipu-", "zhipu" },
    .{ "glm", "zhipu" },
    .{ "kimi-", "kimi" },
    .{ "moonshot", "kimi" },
    .{ "minimax-", "minimax" },
    .{ "alibaba-", "qwen" },
    .{ "qwen-", "qwen" },
    .{ "dashscope", "qwen" },
    .{ "bailian", "qwen" },
    .{ "doubao-", "doubao" },
    .{ "volc", "volcengine" },
    .{ "ark", "volcengine" },
    .{ "bytedance-", "bytedance" },
    .{ "hunyuan-", "hunyuan" },
    .{ "tencent-", "tencent" },
    .{ "longcat-", "longcat" },
    .{ "meituan-", "meituan" },
    .{ "xiaomi-", "xiaomi" },
    .{ "stepfun-", "stepfun" },
    .{ "reflection-", "reflection" },
    .{ "subq-", "subq" },
    .{ "huawei-", "huawei" },
    .{ "meta-", "meta" },
    .{ "baidu-", "wenxin" },
    .{ "baichuan-", "baichuan" },
    .{ "groq-", "groq" },
    .{ "mistral-", "mistral" },
    .{ "lmstudio-", "lmstudio" },
    .{ "lm-studio", "lmstudio" },
    .{ "vllm-", "vllm" },
    .{ "newapi-", "newapi" },
    .{ "oneapi-", "newapi" },
    .{ "new-api", "newapi" },
    .{ "one-api", "newapi" },
    .{ "together-", "together" },
    .{ "fireworks-", "fireworks" },
    .{ "perplexity-", "perplexity" },
    .{ "azure-", "azure" },
    .{ "microsoft-", "microsoft" },
    .{ "bedrock-", "bedrock" },
    .{ "aws-", "aws" },
    .{ "vertex-", "vertexai" },
    .{ "google-vertex-", "vertexai" },
    .{ "nvidia-", "nvidia" },
    .{ "ibm-", "ibm" },
    .{ "cohere-", "cohere" },
    .{ "arcee-", "arcee" },
    .{ "ai21-", "ai21" },
    .{ "inception-", "inception" },
    .{ "liquid-", "liquid" },
    .{ "upstage-", "upstage" },
    .{ "lg-", "lg" },
    .{ "naver-", "naver" },
    .{ "databricks-", "databricks" },
    .{ "snowflake-", "snowflake" },
    .{ "inflection-", "inflection" },
    .{ "cerebras-", "cerebras" },
    .{ "openai-", "openai" },
    .{ "openrouter-", "openrouter" },
    .{ "siliconflow-", "siliconcloud" },
    .{ "ollama-", "ollama" },
    .{ "gemma-", "gemma" },
    .{ "google-", "gemini" },
    .{ "gemini-", "gemini" },
    .{ "xai-", "grok" },
    .{ "grok-", "grok" },
};

fn stripPrefix(id: []const u8, lead: []const u8) []const u8 {
    return if (prefix(id, lead)) id[lead.len..] else id;
}

fn providerId(id: []const u8) []const u8 {
    return names.trim(stripPrefix(names.trim(id), "prov:"));
}

fn knownProviderBrandSlug(id: []const u8) ?[]const u8 {
    return providerAlias(providerId(id));
}

fn providerAlias(trimmed: []const u8) ?[]const u8 {
    const norm = stripPrefix(stripPrefix(trimmed, "~"), "@");
    if (provider_aliases.get(norm)) |slug| return slug;
    for (provider_prefixes) |pair| if (prefix(norm, pair[0])) return pair[1];
    return null;
}

/// Known aliases are static. Unchanged custom IDs borrow the input. A custom
/// ID that needs case conversion remains valid until releaseThreadStorage.
pub fn aiBrandSlug(id: []const u8) []const u8 {
    const trimmed = names.trim(id);
    const normalized = names.normalized(trimmed, &fallback_buf);
    if (knownProviderBrandSlug(normalized)) |slug| return slug;
    const norm = stripPrefix(normalized, "prov:");
    if (trimmed.ptr == normalized.ptr) return norm;
    if (custom_names.getKey(norm)) |existing| return existing;
    const a = name_arena.allocator();
    const key = a.dupe(u8, norm) catch @panic("out of memory normalizing provider ID");
    custom_names.put(a, key, {}) catch @panic("out of memory indexing provider ID");
    return key;
}

/// Probe the same aliases and sources as rendering, without interning unknown
/// identifiers or inflating the SVG. Archive names and alias keys are ASCII.
pub fn hasBrandLogo(id: []const u8) bool {
    const raw = providerId(id);
    // Four UTF-8 bytes per code point suffice to distinguish every full
    // alias and archive name, including two optional org prefix characters.
    // Longer IDs can only match a known provider prefix.
    const key_length: usize = @max(max_entry_name, provider_aliases.max_len);
    const limit = 4 * (key_length + 3);
    var storage: [3 * limit]u8 = undefined; // U+FFFD may expand one malformed byte to three.
    var buf = std.ArrayList(u8).initBuffer(&storage);
    const norm = names.normalized(raw[0..@min(raw.len, limit)], &buf);
    if (providerAlias(norm)) |slug| return brandSource(slug, true) != null;
    return raw.len <= limit and brandSource(norm, true) != null;
}

const genericNonBrandSegments = std.StaticStringMap(void).initComptime(.{
    .{"accounts"},
    .{"agent"},
    .{"agents"},
    .{"alpha"},
    .{"api"},
    .{"arc"},
    .{"audio"},
    .{"auto"},
    .{"base"},
    .{"beta"},
    .{"chat"},
    .{"cloud"},
    .{"code"},
    .{"contributor"},
    .{"core"},
    .{"custom"},
    .{"default"},
    .{"dev"},
    .{"edge"},
    .{"embed"},
    .{"embedding"},
    .{"fast"},
    .{"flash"},
    .{"free"},
    .{"gateway"},
    .{"go"},
    .{"group"},
    .{"hub"},
    .{"image"},
    .{"lab"},
    .{"labs"},
    .{"large"},
    .{"latest"},
    .{"lite"},
    .{"local"},
    .{"main"},
    .{"max"},
    .{"mcp"},
    .{"medium"},
    .{"mini"},
    .{"model"},
    .{"models"},
    .{"nano"},
    .{"neon"},
    .{"open"},
    .{"org"},
    .{"plus"},
    .{"preview"},
    .{"pro"},
    .{"prod"},
    .{"pulse"},
    .{"rerank"},
    .{"router"},
    .{"search"},
    .{"small"},
    .{"stable"},
    .{"stage"},
    .{"stealth"},
    .{"super"},
    .{"swift"},
    .{"team"},
    .{"test"},
    .{"text"},
    .{"tiny"},
    .{"tool"},
    .{"tools"},
    .{"turbo"},
    .{"ultra"},
    .{"user"},
    .{"video"},
    .{"vision"},
    .{"work"},
});

fn autoAILogoOrgSlug(segment: []const u8) ?[]const u8 {
    const norm = stripPrefix(stripPrefix(names.trim(segment), "~"), "@");
    if (norm.len < 4 or genericNonBrandSegments.has(norm)) return null;
    if (entryIndex(norm, .mono)) |i| return entryName(i)[0 .. entryName(i).len - ".svg".len];
    var compact: [max_entry_name]u8 = undefined;
    var len: usize = 0;
    for (norm) |ch| {
        if (ch == '-' or ch == '_') continue;
        if (len == compact.len) return null;
        compact[len] = ch;
        len += 1;
    }
    if (len < 4 or len == norm.len or genericNonBrandSegments.has(compact[0..len])) return null;
    const name = entryName(entryIndex(compact[0..len], .mono) orelse return null);
    return name[0 .. name.len - ".svg".len];
}

fn contains(input: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, input, needle) != null;
}

fn hasModelTokenPrefix(leaf: []const u8, token: []const u8) bool {
    if (!std.mem.startsWith(u8, leaf, token)) return false;
    return leaf.len == token.len or switch (leaf[token.len]) {
        '0'...'9', '-', '_', '.', ':', ' ' => true,
        else => false,
    };
}

const DotVendor = struct { leaf: []const u8, vendor: []const u8 = "" };
fn stripDotVendorPrefix(leaf: []const u8) DotVendor {
    var out = DotVendor{ .leaf = leaf };
    while (std.mem.indexOfScalar(u8, out.leaf, '.')) |i| {
        if (i == 0 or i + 1 == out.leaf.len) break;
        const head = out.leaf[0..i];
        const regions = std.StaticStringMap(void).initComptime(.{
            .{"global"}, .{"us"}, .{"us-gov"}, .{"eu"}, .{"ap"}, .{"apac"}, .{"ca"}, .{"jp"}, .{"au"}, .{"system"}, .{"ai"},
        });
        const vendors = std.StaticStringMap(void).initComptime(.{
            .{"openai"},   .{"anthropic"}, .{"amazon"}, .{"meta"},   .{"mistral"}, .{"cohere"},    .{"writer"},
            .{"deepseek"}, .{"google"},    .{"qwen"},   .{"nvidia"}, .{"ai21"},    .{"stability"},
        });
        if (vendors.has(head)) out.vendor = head else if (!regions.has(head)) break;
        out.leaf = out.leaf[i + 1 ..];
    }
    return out;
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
    const raw = names.normalized(names.trim(model), &model_buf);
    var parts = std.mem.splitBackwardsScalar(u8, raw, '/');
    const last = while (parts.next()) |part| {
        const trimmed = names.trim(part);
        if (trimmed.len != 0) break trimmed;
    } else return null;
    const dot = stripDotVendorPrefix(stripPrefix(last, "~"));
    const leaf = dot.leaf;
    if (contains(raw, "orchestrator")) return "antigravity";
    if (contains(leaf, "nemotron")) return "nvidia";
    if (hasModelTokenPrefix(leaf, "sora")) return "sora";
    if (hasModelTokenPrefix(leaf, "gpt") or
        contains(leaf, "-gpt") or
        prefix(leaf, "openai-") or
        hasModelTokenPrefix(leaf, "o1") or
        hasModelTokenPrefix(leaf, "o3") or
        hasModelTokenPrefix(leaf, "o4") or
        contains(leaf, "codex") or
        contains(leaf, "chatgpt") or
        prefix(leaf, "dall-e") or
        contains(leaf, "whisper") or
        prefix(leaf, "text-embedding-3") or
        prefix(leaf, "text-embedding-ada") or
        hasModelTokenPrefix(leaf, "davinci") or
        hasModelTokenPrefix(leaf, "babbage")) return "openai";
    if (contains(leaf, "claude") or
        hasModelTokenPrefix(leaf, "sonnet") or
        contains(leaf, "-sonnet-") or
        std.ascii.endsWithIgnoreCase(leaf, "-sonnet") or
        hasModelTokenPrefix(leaf, "opus") or
        contains(leaf, "-opus-") or
        std.ascii.endsWithIgnoreCase(leaf, "-opus") or
        hasModelTokenPrefix(leaf, "haiku") or
        contains(leaf, "-haiku-") or
        std.ascii.endsWithIgnoreCase(leaf, "-haiku") or
        hasModelTokenPrefix(leaf, "fable") or
        contains(leaf, "-fable-") or
        std.ascii.endsWithIgnoreCase(leaf, "-fable")) return "claude";
    if (contains(leaf, "nano-banana") or
        contains(leaf, "nanobanana")) return "nanobanana";
    if (contains(leaf, "gemma")) return "gemma";
    if (contains(leaf, "gemini") or
        hasModelTokenPrefix(leaf, "imagen") or
        hasModelTokenPrefix(leaf, "veo") or
        hasModelTokenPrefix(leaf, "lyria") or
        hasModelTokenPrefix(leaf, "palm") or
        prefix(leaf, "deep-research") or
        prefix(leaf, "text-embedding-00") or
        prefix(leaf, "text-multilingual-embedding") or
        hasModelTokenPrefix(leaf, "embedding-00")) return "gemini";
    if (contains(leaf, "deepseek") or
        hasModelTokenPrefix(leaf, "dsv3") or
        hasModelTokenPrefix(leaf, "dsv4") or
        hasModelTokenPrefix(leaf, "ds-v3") or
        hasModelTokenPrefix(leaf, "ds-v4")) return "deepseek";
    if (contains(leaf, "happyhorse")) return "happyhorse";
    if (contains(leaf, "qwen") or
        hasModelTokenPrefix(leaf, "qwq") or
        hasModelTokenPrefix(leaf, "qvq") or
        contains(leaf, "tongyi") or
        contains(leaf, "wanx") or
        hasModelTokenPrefix(leaf, "wan") or
        hasModelTokenPrefix(leaf, "gte")) return "qwen";
    if (contains(leaf, "grok")) return "grok";
    if (hasModelTokenPrefix(leaf, "dolphin")) return "dolphin";
    if (contains(leaf, "mistral") or
        contains(leaf, "mixtral") or
        contains(leaf, "devstral") or
        contains(leaf, "codestral") or
        contains(leaf, "ministral") or
        contains(leaf, "magistral") or
        contains(leaf, "pixtral") or
        contains(leaf, "voxtral") or
        contains(leaf, "mathstral")) return "mistral";
    if (contains(leaf, "kimi") or
        contains(leaf, "moonshot")) return "kimi";
    if (contains(leaf, "hailuo")) return "hailuo";
    if (contains(leaf, "minimax") or
        hasModelTokenPrefix(leaf, "abab")) return "minimax";
    if (contains(leaf, "glm") or
        contains(leaf, "codegeex") or
        contains(leaf, "cogview") or
        contains(leaf, "cogvideo")) return "zhipu";
    if (contains(leaf, "hunyuan") or
        hasModelTokenPrefix(leaf, "hy")) return "hunyuan";
    if (contains(leaf, "longcat")) return "longcat";
    if (hasModelTokenPrefix(leaf, "mimo") or
        contains(leaf, "-mimo") or
        contains(leaf, "_mimo")) return "xiaomi";
    if (contains(leaf, "stepfun") or
        contains(leaf, "stepaudio") or
        hasModelTokenPrefix(leaf, "step")) return "stepfun";
    if (contains(leaf, "jimeng")) return "jimeng";
    if (contains(leaf, "seedance") or
        contains(leaf, "seedream") or
        contains(leaf, "ui-tars")) return "bytedance";
    if (contains(leaf, "doubao") or
        contains(leaf, "dola-seed") or
        hasModelTokenPrefix(leaf, "seed")) return "doubao";
    if (hasModelTokenPrefix(leaf, "aion") or
        contains(leaf, "aion-labs")) return "aionlabs";
    if (contains(leaf, "deephermes") or
        hasModelTokenPrefix(leaf, "hermes") or
        contains(leaf, "-hermes") or
        hasModelTokenPrefix(leaf, "nous")) return "nousresearch";
    if (contains(leaf, "perplexity") or
        hasModelTokenPrefix(leaf, "sonar") or
        contains(leaf, "-sonar") or
        hasModelTokenPrefix(leaf, "pplx") or
        contains(leaf, "r1-1776")) return "perplexity";
    if (contains(leaf, "olmo") or
        contains(leaf, "molmo") or
        contains(leaf, "olmocr") or
        hasModelTokenPrefix(leaf, "tulu") or
        contains(leaf, "-tulu")) return "ai2";
    if (contains(leaf, "muse-spark") or
        contains(leaf, "muse-ember") or
        contains(leaf, "muse-wonder") or
        contains(leaf, "muse-glimmer") or
        hasModelTokenPrefix(leaf, "muse") or
        contains(leaf, "llama")) return "meta";
    if (hasModelTokenPrefix(leaf, "beam") or
        contains(leaf, "reflection")) return "reflection";
    if (contains(leaf, "subq") or
        hasModelTokenPrefix(leaf, "savant")) return "subq";
    if (hasModelTokenPrefix(leaf, "inkling") or
        contains(leaf, "thinkingmachines")) return "thinkingmachines";
    if (hasModelTokenPrefix(leaf, "palmyra")) return "writer";
    if (hasModelTokenPrefix(leaf, "ling") or
        hasModelTokenPrefix(leaf, "ring") or
        contains(leaf, "lingsante")) return "antgroup";
    if (contains(leaf, "ernie") or
        contains(leaf, "wenxin") or
        contains(leaf, "qianfan") or
        contains(leaf, "paddleocr") or
        contains(leaf, "cobuddy")) return "wenxin";
    if (contains(leaf, "sparkdesk") or
        contains(leaf, "xfyun") or
        contains(leaf, "iflytek") or
        hasModelTokenPrefix(leaf, "spark")) return "spark";
    if (contains(leaf, "baichuan")) return "baichuan";
    if (hasModelTokenPrefix(leaf, "yi")) return "yi";
    if (contains(leaf, "internlm") or
        contains(leaf, "internvl")) return "internlm";
    if (contains(leaf, "sensenova") or
        contains(leaf, "sensechat")) return "sensenova";
    if (contains(leaf, "skywork")) return "skywork";
    if (contains(leaf, "tiangong")) return "tiangong";
    if (contains(leaf, "kwaipilot") or
        contains(leaf, "kwaikat") or
        hasModelTokenPrefix(leaf, "kat")) return "kwaipilot";
    if (contains(leaf, "kling")) return "kling";
    if (contains(leaf, "vidu")) return "vidu";
    if (contains(leaf, "pangu")) return "huawei";
    if (hasModelTokenPrefix(leaf, "bge")) return "baai";
    if (hasModelTokenPrefix(leaf, "laguna") or
        contains(leaf, "poolside")) return "poolside";
    if (hasModelTokenPrefix(leaf, "kolibri") or
        hasModelTokenPrefix(leaf, "pharia") or
        hasModelTokenPrefix(leaf, "luminous") or
        contains(leaf, "aleph-alpha")) return "alephalpha";
    if (hasModelTokenPrefix(leaf, "schematron")) return "inference";
    if (hasModelTokenPrefix(leaf, "morph")) return "morph";
    if (hasModelTokenPrefix(leaf, "relace")) return "relace";
    if (hasModelTokenPrefix(leaf, "venice")) return "venice";
    if (hasModelTokenPrefix(leaf, "rwkv")) return "rwkv";
    if (hasModelTokenPrefix(leaf, "openelm")) return "apple";
    if (contains(leaf, "hyperclova") or
        hasModelTokenPrefix(leaf, "clova")) return "naver";
    if (hasModelTokenPrefix(leaf, "aya") or
        contains(leaf, "-aya")) return "aya";
    if (contains(leaf, "command-") or
        contains(leaf, "command_") or
        eq(leaf, "command") or
        hasModelTokenPrefix(leaf, "north") or
        prefix(leaf, "cohere-")) return "cohere";
    if (hasModelTokenPrefix(leaf, "nova") or
        contains(leaf, "amazon.nova") or
        contains(leaf, "amazon-nova")) return "nova";
    if (hasModelTokenPrefix(leaf, "ergo") or
        hasModelTokenPrefix(leaf, "titan") or
        prefix(leaf, "amazon-") or
        prefix(leaf, "amazon.")) return "aws";
    if (hasModelTokenPrefix(leaf, "phi") or
        hasModelTokenPrefix(leaf, "mai") or
        contains(leaf, "wizardlm") or
        hasModelTokenPrefix(leaf, "e5") or
        contains(leaf, "-e5-") or
        contains(leaf, "mini-lm") or
        contains(leaf, "mini_lm") or
        contains(leaf, "minilm")) return "microsoft";
    if (contains(leaf, "granite") or
        hasModelTokenPrefix(leaf, "allam")) return "ibm";
    if (contains(leaf, "arcee") or
        hasModelTokenPrefix(leaf, "trinity") or
        contains(leaf, "virtuoso")) return "arcee";
    if (contains(leaf, "jamba") or
        contains(leaf, "jurassic")) return "ai21";
    if (contains(leaf, "mercury")) return "inception";
    if (hasModelTokenPrefix(leaf, "lfm") or
        contains(leaf, "liquid")) return "liquid";
    if (hasModelTokenPrefix(leaf, "solar")) return "upstage";
    if (contains(leaf, "exaone")) return "lg";
    if (contains(leaf, "falcon")) return "tii";
    if (contains(leaf, "dbrx")) return "dbrx";
    if (contains(leaf, "arctic")) return "snowflake";
    if (contains(leaf, "inflection")) return "inflection";
    if (hasModelTokenPrefix(leaf, "ultramarine")) return "fireworks";
    if (hasModelTokenPrefix(leaf, "flux")) return "flux";
    if (hasModelTokenPrefix(leaf, "recraft")) return "recraft";
    if (hasModelTokenPrefix(leaf, "ideogram")) return "ideogram";
    if (hasModelTokenPrefix(leaf, "runway")) return "runway";
    if (hasModelTokenPrefix(leaf, "luma") or
        hasModelTokenPrefix(leaf, "ray2") or
        hasModelTokenPrefix(leaf, "ray-2")) return "luma";
    if (hasModelTokenPrefix(leaf, "pika")) return "pika";
    if (contains(leaf, "midjourney")) return "midjourney";
    if (contains(leaf, "stable-diffusion") or
        contains(leaf, "sdxl") or
        hasModelTokenPrefix(leaf, "sd3") or
        prefix(leaf, "stable-image") or
        prefix(leaf, "stable-video")) return "stability";
    if (hasModelTokenPrefix(leaf, "suno")) return "suno";
    if (hasModelTokenPrefix(leaf, "udio")) return "udio";
    if (contains(leaf, "elevenlabs")) return "elevenlabs";
    if (contains(leaf, "fish-speech") or
        contains(leaf, "fishaudio")) return "fishaudio";
    if (contains(leaf, "topazlabs")) return "topazlabs";
    if (contains(leaf, "voyage")) return "voyage";
    if (contains(leaf, "jina")) return "jina";

    // Prefer a recognized vendor, nearest the leaf first, then try archive
    // names on the same path. All returned slugs have stable storage.
    var explicit = parts;
    if (knownProviderBrandSlug(dot.vendor)) |slug| if (hasBrandLogo(slug)) return slug;
    while (explicit.next()) |part| {
        if (knownProviderBrandSlug(part)) |slug| if (hasBrandLogo(slug)) return slug;
    }
    while (parts.next()) |part| if (autoAILogoOrgSlug(part)) |slug| return slug;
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
    if (eq(knownProviderBrandSlug(id) orelse "", "opencode")) return if (dark) .{ .accent = 0xECEAF8, .accent2 = 0xB4AED6, .tile = 0x1A1730, .grad_from = 0x9B95BE, .grad_to = 0xECEAF8, .logo_mono = 0xC4B9DE, .hue = 250 } else .{ .accent = 0x1C1838, .accent2 = 0x4F4970, .tile = 0xECEAF5, .grad_from = 0x4F4970, .grad_to = 0x1C1838, .logo_mono = 0x51466C, .hue = 250 };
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

test "gateway model families, organization fallback and custom logo variants" {
    const t = std.testing;
    for ([_][2][]const u8{
        .{ "beam-contributor", "reflection" },
        .{ "hy4", "hunyuan" },
        .{ "hy4-flash", "hunyuan" },
        .{ "longcat-2.5", "longcat" },
        .{ "mimo-v2.6-flash", "xiaomi" },
        .{ "mimo-v2.6-pro", "xiaomi" },
        .{ "muse-spark-1.2-contributor", "meta" },
        .{ "step-5", "stepfun" },
        .{ "subq-savant-1.4-free", "subq" },
        .{ "savant-1.4", "subq" },
        .{ "kimi-k3.1-pro", "kimi" },
        .{ "glm-5.4", "zhipu" },
        .{ "minimax-m4", "minimax" },
        .{ "deepseek-v4.1-flash", "deepseek" },
        .{ "qwen3.8-max", "qwen" },
        .{ "qwen4-max", "qwen" },
        .{ "grok-4.7", "grok" },
        .{ "gemini-4-neon", "gemini" },
        .{ "gpt-6-luna", "openai" },
        .{ "claude-haiku-5-5", "claude" },
        .{ "doubao", "doubao" },
        .{ "seed-2.0", "doubao" },
        .{ "iceman-contributor-free", "opencode" },
        .{ "us.writer.palmyra-x5-v1:0", "writer" },
        .{ "inkling-2-small", "thinkingmachines" },
        .{ "global.openai.gpt-5.6", "openai" },
        .{ "deep/custom/d-i_f-y/opaque", "dify" },
        .{ "unknown/go/max/pro/neon/swift/opaque", "opencode" },
        .{ "google-vertex/opaque", "vertexai" },
        .{ "volcengine/opaque", "volcengine" },
        .{ "sonnet-unknown", "claude" },
    }) |pair| {
        const slug = modelBrandSlug("opencode-go", pair[0]);
        try t.expectEqualStrings(pair[1], slug);
        try t.expect(hasBrandLogo(slug));
    }
    try t.expectEqual(agentSpec("opencode", true), agentSpec("opencode-go", true));
    try t.expect(!hasBrandLogo("prov:missing-brand"));
    for ([_][]const u8{ "subq", "openrouter", "gemini", "qwen", "claude", "deepseek" }) |slug| {
        const color = try resolveBrandSvg(t.allocator, slug, true);
        defer color.deinit(t.allocator);
        try t.expect(color.colored);
        const mono = try resolveBrandSvg(t.allocator, slug, false);
        defer mono.deinit(t.allocator);
        try t.expect(!mono.colored);
    }
    for ([_][]const u8{ "reflection", "thinkingmachines", "writer", "openai", "kimi", "voyage", "opencode", "pi", "dim", "magpie" }) |slug| {
        const src = try resolveBrandSvg(t.allocator, slug, true);
        defer src.deinit(t.allocator);
        try t.expect(!src.colored);
    }
}
