const std = @import("std");
const ui = @import("ui");
const rich = @import("rich");
const w = ui.widgets;
const m = @import("mod.zig");
const l = @import("controls.zig");
const g = @import("tabs_general.zig");
const matches = @import("settings_modal.zig").matches;
const pcol = m.protocol;
const rect = w.rect;
const id = m.id;
const alpha = ui.theme.withAlpha;
const mix = ui.theme.mix;
const white = ui.theme.hex(0xffffff);

pub fn providerId(provider: m.Str, builtin: bool) u64 {
    return m.keyed(if (builtin) id("catalog.runtime") else id("catalog.provider"), provider);
}
pub fn modelId(provider: u64, model: m.Str) u64 {
    return m.keyed(w.childId(provider, 0), model);
}

const PresetCategory = enum { all, cloud, anthropic, local };

const PresetSpec = struct {
    id: m.Str,
    name: m.Str,
    name_zh: m.Str = "",
    category: PresetCategory,
    api: m.Str,
    base_url: m.Str,
    models: []const pcol.CustomModelEntry = &.{},

    fn label(pre: PresetSpec, s: *const m.SettingsState) m.Str {
        return s.local(pre.name, m.fallback(pre.name_zh, pre.name));
    }
};

const provider_presets = [_]PresetSpec{
    .{ .id = "openai", .name = "OpenAI", .category = .cloud, .api = "openai-responses", .base_url = "https://api.openai.com/v1", .models = &.{
        .{ .id = "gpt-5.4", .name = "GPT-5.4", .enabled = true, .reasoning = true, .efforts = &.{ "low", "medium", "high", "xhigh" }, .context_window = 400_000, .max_tokens = 32768, .input_images = true },
        .{ .id = "gpt-5.3-codex", .name = "GPT-5.3 Codex", .enabled = true, .reasoning = true, .efforts = &.{ "low", "medium", "high", "xhigh" }, .context_window = 400_000, .max_tokens = 32768, .input_images = true },
    } },
    .{ .id = "opencode-go", .name = "OpenCode Go", .category = .cloud, .api = "multi", .base_url = "https://opencode.ai/inference/go", .models = &.{
        .{ .id = "kimi-k3.1-pro", .name = "Kimi K3.1 Pro", .enabled = true, .reasoning = true, .efforts = &.{ "low", "high", "max" }, .context_window = 1_048_576, .max_tokens = 1_048_576, .input_images = true, .native_endpoints = &.{"/v1/chat/completions"} },
        .{ .id = "glm-5.4", .name = "GLM-5.4", .enabled = true, .reasoning = true, .efforts = &.{ "low", "high", "max" }, .context_window = 1_000_000, .max_tokens = 131_072, .input_images = true, .native_endpoints = &.{"/v1/chat/completions"} },
        .{ .id = "minimax-m4", .name = "MiniMax M4", .enabled = true, .reasoning = true, .efforts = &.{ "low", "medium", "high", "xhigh", "max" }, .context_window = 1_000_000, .max_tokens = 262_144, .input_images = true, .native_endpoints = &.{ "/v1/chat/completions", "/v1/messages" } },
        .{ .id = "deepseek-v4.1-flash", .name = "DeepSeek V4.1 Flash", .enabled = true, .reasoning = true, .efforts = &.{ "low", "high", "max" }, .context_window = 1_000_000, .max_tokens = 384_000, .input_images = true, .native_endpoints = &.{"/v1/chat/completions"} },
        .{ .id = "gpt-6-luna", .name = "GPT-6 Luna", .enabled = true, .reasoning = true, .efforts = &.{ "low", "medium", "high", "xhigh", "max" }, .context_window = 1_050_000, .max_tokens = 128_000, .input_images = true, .native_endpoints = &.{"/v1/responses"} },
        .{ .id = "claude-haiku-5-5", .name = "Claude Haiku 5.5", .enabled = true, .reasoning = true, .efforts = &.{ "low", "medium", "high", "xhigh", "max" }, .context_window = 1_000_000, .max_tokens = 128_000, .input_images = true, .native_endpoints = &.{"/v1/messages"} },
    } },
    .{ .id = "openrouter", .name = "OpenRouter", .category = .cloud, .api = "multi", .base_url = "https://openrouter.ai/api/v1", .models = &.{
        .{ .id = "openai/gpt-5.4", .name = "GPT-5.4", .enabled = true, .reasoning = true, .context_window = 400_000, .max_tokens = 32768, .input_images = true },
        .{ .id = "deepseek/deepseek-r1", .name = "DeepSeek R1", .enabled = true, .reasoning = true, .context_window = 128_000, .max_tokens = 16384 },
    } },
    .{ .id = "deepseek", .name = "DeepSeek", .category = .cloud, .api = "multi", .base_url = "https://api.deepseek.com/v1", .models = &.{
        .{ .id = "deepseek-chat", .name = "DeepSeek V3", .enabled = true, .reasoning = false, .context_window = 128_000, .max_tokens = 8192 },
        .{ .id = "deepseek-reasoner", .name = "DeepSeek R1", .enabled = true, .reasoning = true, .context_window = 128_000, .max_tokens = 16384 },
    } },
    .{ .id = "google", .name = "Google Gemini", .category = .cloud, .api = "google-generative-ai", .base_url = "https://generativelanguage.googleapis.com/v1beta", .models = &.{
        .{ .id = "gemini-2.5-pro", .name = "Gemini 2.5 Pro", .enabled = true, .reasoning = true, .context_window = 1_000_000, .max_tokens = 65536, .input_images = true },
        .{ .id = "gemini-2.5-flash", .name = "Gemini 2.5 Flash", .enabled = true, .reasoning = true, .context_window = 1_000_000, .max_tokens = 65536, .input_images = true },
    } },
    .{ .id = "xai", .name = "xAI", .category = .cloud, .api = "openai-completions", .base_url = "https://api.x.ai/v1", .models = &.{
        .{ .id = "grok-4", .name = "Grok 4", .enabled = true, .reasoning = true, .context_window = 256_000, .max_tokens = 16384, .input_images = true },
    } },
    .{ .id = "siliconflow", .name = "SiliconFlow", .category = .cloud, .api = "multi", .base_url = "https://api.siliconflow.cn/v1", .models = &.{
        .{ .id = "deepseek-ai/DeepSeek-V3", .name = "DeepSeek V3", .enabled = true, .reasoning = false, .context_window = 128_000, .max_tokens = 8192 },
    } },
    .{ .id = "qwen", .name = "Qwen (DashScope)", .name_zh = "通义千问 (DashScope)", .category = .cloud, .api = "multi", .base_url = "https://dashscope.aliyuncs.com/compatible-mode/v1", .models = &.{
        .{ .id = "qwen3-coder-plus", .name = "Qwen3 Coder Plus", .enabled = true, .reasoning = true, .context_window = 256_000, .max_tokens = 16384 },
        .{ .id = "qwen-vl-max", .name = "Qwen VL Max", .enabled = true, .reasoning = false, .context_window = 128_000, .max_tokens = 8192, .input_images = true },
    } },
    .{ .id = "volcengine", .name = "Volcengine Ark", .name_zh = "火山方舟 (豆包)", .category = .cloud, .api = "openai-completions", .base_url = "https://ark.cn-beijing.volces.com/api/v3", .models = &.{
        .{ .id = "doubao-seed-1-6", .name = "Doubao Seed 1.6", .enabled = true, .reasoning = true, .context_window = 256_000, .max_tokens = 16384, .input_images = true },
    } },
    .{ .id = "groq", .name = "Groq", .category = .cloud, .api = "openai-completions", .base_url = "https://api.groq.com/openai/v1", .models = &.{
        .{ .id = "llama-3.3-70b-versatile", .name = "Llama 3.3 70B", .enabled = true, .reasoning = false, .context_window = 128_000, .max_tokens = 8192 },
    } },
    .{ .id = "mistral", .name = "Mistral", .category = .cloud, .api = "openai-completions", .base_url = "https://api.mistral.ai/v1", .models = &.{
        .{ .id = "devstral-medium-latest", .name = "Devstral Medium", .enabled = true, .reasoning = false, .context_window = 128_000, .max_tokens = 16384 },
    } },
    .{ .id = "anthropic-compat", .name = "Anthropic", .category = .anthropic, .api = "anthropic-messages", .base_url = "https://api.anthropic.com", .models = &.{
        .{ .id = "claude-sonnet-4-6", .name = "Claude Sonnet 4.6", .enabled = true, .reasoning = true, .efforts = &.{ "low", "medium", "high", "max" }, .context_window = 200_000, .max_tokens = 16384, .input_images = true },
        .{ .id = "claude-opus-4-6", .name = "Claude Opus 4.6", .enabled = true, .reasoning = true, .efforts = &.{ "low", "medium", "high", "max" }, .context_window = 200_000, .max_tokens = 16384, .input_images = true },
    } },
    .{ .id = "zhipu", .name = "Zhipu GLM", .name_zh = "智谱 GLM", .category = .cloud, .api = "multi", .base_url = "https://open.bigmodel.cn/api/paas/v4", .models = &.{
        .{ .id = "glm-4.7", .name = "GLM-4.7", .enabled = true, .reasoning = true, .context_window = 200_000, .max_tokens = 16384 },
    } },
    .{ .id = "kimi", .name = "Kimi Coding", .name_zh = "Kimi 编程版", .category = .cloud, .api = "multi", .base_url = "https://api.kimi.com/coding/v1", .models = &.{
        .{ .id = "kimi-for-coding", .name = "Kimi for Coding", .enabled = true, .reasoning = true, .context_window = 256_000, .max_tokens = 32768 },
    } },
    .{ .id = "minimax", .name = "MiniMax", .category = .cloud, .api = "multi", .base_url = "https://api.minimaxi.com/v1", .models = &.{
        .{ .id = "MiniMax-M2.5", .name = "MiniMax M2.5", .enabled = true, .reasoning = true, .context_window = 204_800, .max_tokens = 16384 },
    } },
    .{ .id = "ollama", .name = "Ollama (Local)", .category = .local, .api = "openai-completions", .base_url = "http://localhost:11434/v1", .models = &.{
        .{ .id = "qwen2.5-coder:32b", .name = "Qwen 2.5 Coder 32B", .enabled = true, .reasoning = false, .context_window = 128_000, .max_tokens = 8192 },
    } },
    .{ .id = "lmstudio", .name = "LM Studio (Local)", .name_zh = "LM Studio (本地)", .category = .local, .api = "openai-completions", .base_url = "http://127.0.0.1:1234/v1" },
    .{ .id = "vllm", .name = "vLLM (Self-hosted)", .name_zh = "vLLM (自部署)", .category = .local, .api = "openai-completions", .base_url = "http://127.0.0.1:8000/v1" },
    .{ .id = "newapi", .name = "New API / One API", .name_zh = "New API / One API 中转", .category = .local, .api = "multi", .base_url = "https://your-relay.example.com/v1" },
    .{ .id = "magpie", .name = "Magpie (Local Gateway)", .name_zh = "Magpie (本地网关)", .category = .local, .api = "magpie", .base_url = "http://127.0.0.1:3425" },
};

// MyGo exposes one DeepSeek provider in the directory. Its Anthropic route
// is also selectable directly from the protocol filter.
fn filteredPreset(pre: PresetSpec, category: PresetCategory) ?PresetSpec {
    if (category == .all or pre.category == category) return pre;
    if (category == .anthropic and m.equal(pre.id, "deepseek")) {
        var route = pre;
        route.name = "DeepSeek (Anthropic API)";
        route.name_zh = "DeepSeek (Anthropic 协议)";
        route.api = "anthropic-messages";
        route.base_url = "https://api.deepseek.com/anthropic";
        return route;
    }
    return null;
}

// --- Visual Primitives (1:1 Parity with Model Studio) ---

fn textWidth(c: *w.UiContext, text: m.Str, px: f32, weight: w.FontWeight) !f32 {
    if (text.len == 0) return 0;
    const metrics = try c.text.measure(text, .{ .px = px * c.scale, .weight = weight }, 0);
    return @ceil(metrics.width / c.scale);
}

fn monogramChars(seed: m.Str, buf: *[2]u8) m.Str {
    var count: usize = 0;
    var prev_sep = true;
    for (seed) |ch| {
        if (std.ascii.isAlphanumeric(ch)) {
            if (prev_sep and count < 2) {
                buf[count] = std.ascii.toUpper(ch);
                count += 1;
            }
            prev_sep = false;
        } else {
            prev_sep = true;
        }
    }
    if (count == 0) {
        buf[0] = 'M';
        return buf[0..1];
    }
    if (count == 1) {
        for (seed) |ch| {
            if (std.ascii.isAlphanumeric(ch)) {
                const up = std.ascii.toUpper(ch);
                if (up != buf[0]) {
                    buf[1] = up;
                    return buf[0..2];
                }
            }
        }
    }
    return buf[0..count];
}

const TileTone = enum { neutral, accent, success };

fn brandTile(c: *w.UiContext, brand_id: m.Str, display_name: m.Str, r: w.Rect, tone: TileTone) !void {
    if (r.isEmpty()) return;
    const pal = c.palette;
    const size = @min(r.w, r.h);
    const tile = rect(r.x + (r.w - size) / 2, r.y + (r.h - size) / 2, size, size);
    const radius: f32 = if (size >= 40) 11 else if (size <= 26) 7 else 9;
    const fill = switch (tone) {
        .success => pal.success_surface,
        .accent => pal.accent_surface,
        .neutral => if (pal.dark) alpha(white, 0.06) else alpha(white, 0.78),
    };
    const edge = switch (tone) {
        .success => alpha(pal.success, 0.28),
        .accent => alpha(pal.accent, 0.30),
        .neutral => pal.border_subtle,
    };
    try c.border(tile, radius, fill, edge, 1 / c.scale);
    const slug = rich.ai_logo.aiBrandSlug(brand_id);
    if (rich.ai_logo.hasBrandLogo(slug)) {
        const icon_sz = size * 0.56;
        const icon_r = rect(tile.x + (tile.w - icon_sz) / 2, tile.y + (tile.h - icon_sz) / 2, icon_sz, icon_sz);
        try c.brandSlug(slug, icon_r, switch (tone) {
            .neutral => pal.text,
            .accent => pal.accent,
            .success => pal.success,
        });
        return;
    }
    const spec = rich.ai_logo.agentSpec(m.fallback(display_name, brand_id), pal.dark);
    const ink = switch (tone) {
        .success => pal.success,
        .accent => pal.accent,
        .neutral => ui.theme.hex(spec.accent),
    };
    var mono_buf: [2]u8 = undefined;
    const letters = monogramChars(m.fallback(display_name, brand_id), &mono_buf);
    try c.labelWeight(tile, letters, @max(9.5, size * 0.40), .bold, ink, true);
}

test "brand tiles retain SVG pigments and tint only monochrome artwork" {
    const t = std.testing;
    const c = try w.UiContext.init(t.allocator, null);
    defer c.deinit();
    try c.beginFrame(80, 80, 1.5, 0);
    const tile = rect(0, 0, 40, 40);
    for (std.enums.values(TileTone)) |tone| {
        for ([_]m.Str{ "gemini", "claude", "deepseek", "openrouter", "qwen", "volcengine", "siliconflow", "subq" }) |brand| {
            try brandTile(c, brand, brand, tile, tone);
            const icon = c.scene.items.getLast().i;
            try t.expectEqual(@as(f32, 3), icon.params[0]);
            try t.expectEqual(@as(w.Color, @splat(1)), icon.color);
        }
        try brandTile(c, "opencode-go", "OpenCode Go", tile, tone);
        const mask = c.scene.items.getLast().i;
        try t.expectEqual(@as(f32, 2), mask.params[0]);
        try t.expectEqual(switch (tone) {
            .neutral => c.palette.text,
            .accent => c.palette.accent,
            .success => c.palette.success,
        }, mask.color);
    }
}

pub fn glassSearchInput(c: *w.UiContext, key: u64, r: w.Rect, ed: *m.Editor, placeholder: m.Str) !bool {
    if (r.isEmpty()) return false;
    const pal = c.palette;
    const focused = c.layout.focused == key;
    const hovered = c.hovered == key;
    const fill = if (pal.dark)
        (if (focused or hovered) alpha(white, 0.09) else alpha(white, 0.055))
    else
        (if (focused) alpha(white, 0.94) else if (hovered) alpha(white, 0.88) else alpha(white, 0.74));
    const edge = if (focused) pal.accent else if (hovered) pal.border else pal.border_subtle;
    try c.border(r, 8, fill, edge, 1 / c.scale);
    try c.icon(.search, rect(r.x + 9, r.y + (r.h - 13) / 2, 13, 13), if (focused) pal.accent else pal.text_subtle);
    const has_text = ed.text().len > 0;
    const text_r = r.inset(.{ .left = 20, .right = if (has_text) 24 else 2 });
    const res = try w.textInput(c, key, text_r, ed, .{
        .placeholder = placeholder,
        .font = .{ .px = 12.5 },
        .borderless = true,
    });
    var changed = res.changed;
    if (has_text) {
        const clear_r = rect(r.right() - 22, r.y + (r.h - 20) / 2, 20, 20);
        const clr = try c.control(w.childId(key, 98), clear_r, true);
        if (clr.hovered) try c.box(clear_r, 5, ui.glass.glassHoverBg(pal));
        try c.icon(.x, rect(clear_r.x + 4, clear_r.y + 4, 12, 12), if (clr.hovered) pal.text else pal.text_subtle);
        if (clr.clicked) {
            try ed.setText("");
            changed = true;
            c.requestFrame();
        }
    }
    return changed;
}

fn statusDotPill(c: *w.UiContext, x: f32, y: f32, label: m.Str, active: bool) !f32 {
    const pal = c.palette;
    const tw = try textWidth(c, label, 11, .medium);
    const pw = tw + (if (active) @as(f32, 25) else 16);
    const pill = rect(x, y, pw, 20);
    const fill = if (active) pal.success_surface else pal.surface;
    const edge = if (active) alpha(pal.success, 0.28) else pal.border_subtle;
    const ink = if (active) pal.success else pal.text_subtle;
    try c.border(pill, 10, fill, edge, 1 / c.scale);
    if (active) {
        try c.box(rect(pill.x + 7, pill.y + 7, 6, 6), 3, pal.success);
        try c.labelWeight(rect(pill.x + 17, pill.y, tw + 2, pill.h), label, 11, .medium, ink, false);
    } else {
        try c.labelWeight(pill, label, 11, .medium, ink, true);
    }
    return pw;
}

fn quietBadge(c: *w.UiContext, x: f32, y: f32, label: m.Str, accent_tone: bool) !f32 {
    const pal = c.palette;
    const tw = try textWidth(c, label, 10.5, .medium);
    const pw = tw + 12;
    const pill = rect(x, y, pw, 19);
    const fill = if (accent_tone) pal.accent_surface else (if (pal.dark) alpha(white, 0.06) else alpha(pal.surface, 0.75));
    const edge = if (accent_tone) alpha(pal.accent, 0.28) else pal.border_subtle;
    const ink = if (accent_tone) pal.accent else pal.text_muted;
    try c.border(pill, 6, fill, edge, 1 / c.scale);
    try c.labelWeight(pill, label, 10.5, .medium, ink, true);
    return pw;
}

const CapTone = enum { primary, accent, success, warning, info };

fn capIconTile(c: *w.UiContext, r: w.Rect, icon_id: w.IconId, tone: CapTone) !void {
    const pal = c.palette;
    const colors: struct { bg: w.Color, bd: w.Color, fg: w.Color } = switch (tone) {
        .primary => .{
            .bg = if (pal.preset == .nebula) alpha(pal.primary, if (pal.dark) 0.16 else 0.10) else pal.accent_surface,
            .bd = alpha(if (pal.preset == .nebula) pal.primary else pal.accent, 0.26),
            .fg = if (pal.preset == .nebula) pal.primary else pal.accent,
        },
        .accent => .{ .bg = pal.accent_surface, .bd = alpha(pal.accent, 0.26), .fg = pal.accent },
        .success => .{ .bg = pal.success_surface, .bd = alpha(pal.success, 0.26), .fg = pal.success },
        .warning => .{ .bg = pal.warning_surface, .bd = alpha(pal.warning, 0.28), .fg = pal.warning },
        .info => .{ .bg = pal.info_surface, .bd = alpha(pal.info, 0.26), .fg = pal.info },
    };
    try c.border(r, 6, colors.bg, colors.bd, 1 / c.scale);
    const isz: f32 = 12.5;
    try c.icon(icon_id, rect(r.x + (r.w - isz) / 2, r.y + (r.h - isz) / 2, isz, isz), colors.fg);
}

fn shortAgentName(rid: m.Str) m.Str {
    const cid = pcol.canonicalRuntimeId(rid);
    if (m.equal(cid, "codex")) return "Codex";
    if (m.equal(cid, "pi")) return "Pi";
    if (m.equal(cid, "dim")) return "Dim";
    if (m.equal(cid, "claude")) return "Claude";
    if (m.equal(cid, "agy")) return "AGY";
    if (m.equal(cid, "opencode")) return "OpenCode";
    return m.fallback(cid, rid);
}

fn agentMiniChip(c: *w.UiContext, x: f32, y: f32, max_w: f32, rid: m.Str) !f32 {
    const lbl = shortAgentName(rid);
    const tw = try textWidth(c, lbl, 10.5, .medium);
    const pw = 5 + 11 + 4 + tw + 6;
    if (pw > max_w) return 0;
    const pal = c.palette;
    const chip = rect(x, y, pw, 20);
    const fill = if (pal.dark) alpha(white, 0.055) else alpha(white, 0.78);
    try c.border(chip, 5.5, fill, pal.border_subtle, 1 / c.scale);
    try c.runtimeBrand(rid, rect(chip.x + 5, chip.y + 4.5, 11, 11), null);
    try c.labelWeight(rect(chip.x + 20, chip.y, tw + 2, chip.h), lbl, 10.5, .medium, pal.text_muted, false);
    return pw;
}

fn protocolShortLabel(s: *const m.SettingsState, api: m.Str) m.Str {
    if (m.equal(api, "magpie")) return s.local("Magpie gateway", "Magpie 网关");
    if (m.equal(api, "openai-responses")) return "Responses";
    if (m.equal(api, "openai-completions")) return "OpenAI";
    if (m.equal(api, "anthropic-messages")) return "Anthropic";
    if (m.equal(api, "google-generative-ai") or m.equal(api, "google")) return "Gemini";
    if (m.equal(api, "multi")) return s.local("Multi-protocol", "多协议");
    return m.fallback(api, s.local("Custom", "自定义"));
}

fn builtinDisplayName(rid: m.Str, fallback_name: m.Str) m.Str {
    if (m.equal(rid, "codex")) return "OpenAI (Codex)";
    if (m.equal(rid, "agy")) return "AGY";
    if (m.equal(rid, "claude")) return "Claude Code";
    if (m.equal(rid, "dim")) return "DimAgent";
    if (m.equal(rid, "pi")) return "Pi";
    if (m.equal(rid, "opencode")) return "OpenCode 2";
    return m.fallback(fallback_name, rid);
}

fn runtimeLoggedIn(rt: pcol.RuntimeInfo) bool {
    if (rt.Account) |acc| return acc.logged_in or acc.email.len > 0;
    return false;
}

/// The credential's bytes never enter the glyph atlas, text layout or clipboard copy path unless explicitly revealed.
fn password(f: *m.Frame, key: u64, r: w.Rect, initial: m.Str) !m.Str {
    const c = f.c;
    const s = f.s;
    const e = try s.editor(key, initial, false);
    const eye_w: f32 = 28;
    const input_r = rect(r.x, r.y, @max(40, r.w - eye_w - 4), r.h);
    const eye_r = rect(r.right() - eye_w, r.y + (r.h - 28) / 2, eye_w, 28);
    if ((try w.iconButton(c, w.childId(key, 99), eye_r, .eye, .{ .active = s.provider_show_key })).clicked) {
        s.provider_show_key = !s.provider_show_key;
        c.requestFrame();
    }
    if (s.provider_show_key) {
        _ = try w.textInput(c, key, input_r, e, .{ .placeholder = s.local("Enter API key", "输入 API 密钥"), .font = .{ .px = 12.5, .mono = true } });
        return e.text();
    }
    try c.region(key, input_r, true, .text);
    var had_interaction = false;
    for (c.events.items) |event| if (event.target == key) switch (event.input) {
        .down => {
            had_interaction = true;
            e.moveDocEnd(false);
        },
        .text => |bytes| {
            had_interaction = true;
            try e.insertText(bytes);
        },
        .commit => |bytes| {
            had_interaction = true;
            try e.imeCommit(bytes);
        },
        .key => |k| {
            had_interaction = true;
            switch (k.code) {
                .a => if (k.mods.primary()) {
                    e.selectAll();
                },
                .v => if (k.mods.primary()) {
                    const paste: ?[]u8 = if (c.clipboard) |cb| cb.read(cb.context, c.a) catch null else if (c.window) |window| window.clipboardRead(c.a) catch null else null;
                    if (paste) |text| {
                        defer c.a.free(text);
                        try e.paste(text);
                    }
                },
                .left => e.moveLeft(k.mods.shift),
                .right => e.moveRight(k.mods.shift),
                .home => e.moveDocStart(k.mods.shift),
                .end => e.moveDocEnd(k.mods.shift),
                .backspace => try e.backspace(),
                .delete => try e.deleteForward(),
                else => {},
            }
        },
        else => {},
    };
    const focused = c.layout.focused == key;
    const show_caret = try c.caretBlink(key, focused, e.caret, had_interaction, false);
    try c.border(input_r, 8, ui.glass.glassControlBg(c.palette, c.hovered == key or focused), if (focused) alpha(c.palette.accent, 0.75) else if (c.hovered == key) c.palette.border_strong else ui.glass.glassCardBorder(c.palette), 1);
    const inner = input_r.inset(.symmetric(8, 1));
    if (inner.isEmpty()) return e.text();
    try c.scene.pushClip(c.pixels(inner), 0);
    defer c.scene.popClip() catch unreachable;
    if (e.text().len == 0) {
        try c.label(inner, s.local("Enter API key", "输入 API 密钥"), 12.5, c.palette.text_subtle, false);
    }
    const count = std.unicode.utf8CountCodepoints(e.text()) catch e.text().len;
    const capacity: usize = @intFromFloat(@max(0, (inner.w - 2) / 9));
    const before = std.unicode.utf8CountCodepoints(e.text()[0..e.caret]) catch e.caret;
    const first = if (focused) before -| capacity else 0;
    for (0..@min(count -| first, capacity)) |i| {
        const x = inner.x + 2 + l.num(i) * 9;
        try c.box(rect(x, input_r.y + input_r.h / 2 - 2.5, 5, 5), 2.5, c.palette.text);
    }
    if (focused) {
        const caret_h = @min(@max(12, input_r.h - 12), 18);
        const caret_w = @max(1, @round(1.5 * c.scale)) / c.scale;
        const caret = rect(inner.x + l.num(before - first) * 9, input_r.y + (input_r.h - caret_h) / 2, caret_w, caret_h);
        c.setImeCaret(key, c.pixels(caret), .{ .password = true });
        if (show_caret and !e.hasSelection()) {
            try c.box(caret, 0, c.palette.accent);
        }
    }
    return e.text();
}

const Provider = struct {
    key: u64,
    config: pcol.ProviderConfig,
    builtin: bool = false,
    creating: bool = false,
    runtime: ?pcol.RuntimeInfo = null,
};

fn startNewProvider(f: *m.Frame) !void {
    const s = f.s;
    const saved = s.data.settings.model_providers orelse &.{};
    while (true) {
        const n = s.next_provider_number;
        s.next_provider_number += 1;
        const candidate = try f.fmt("custom-{d}", .{n});
        for (saved) |cfg| {
            if (m.equal(cfg.id, candidate)) break;
        } else {
            s.new_provider = n;
            s.provider = providerId(candidate, false);
            s.menu = null;
            s.provider_config_open = true;
            s.provider_wizard_step = 0;
            s.provider_add_model_open = false;
            s.provider_fetch_drawer_open = false;
            s.provider_fetch_show_all = false;
            s.provider_editing_model = null;
            s.model_scroll = .{};
            break;
        }
    }
    f.c.requestFrame();
}

fn providerCard(p: *l.Pane, prov: Provider, current: u64, r: w.Rect) !bool {
    return providerCardEx(p, prov, current, r, true);
}
fn providerCardEx(p: *l.Pane, prov: Provider, current: u64, r: w.Rect, paint_active_bg: bool) !bool {
    const f = p.f;
    const s = f.s;
    const c = f.c;
    const pal = c.palette;
    if (r.intersect(p.view).isEmpty()) return false;
    const input = try c.control(prov.key, r, true);
    const active = prov.key == current or input.clicked;
    const ht = try c.tween(w.childId(prov.key, 777), if (!active and input.hovered) 1.0 else 0.0, 0.14, .softEase);
    if (active) {
        if (paint_active_bg) try ui.glass.paintLiquidActivePill(c, r, 9, 1);
    } else if (ht > 0.005) {
        try l.hoverGlassAlpha(c, r, 9, ht);
    }
    if (input.focused and c.focus_visible) try c.border(r, 9, @splat(0), pal.focus, 1 / c.scale);

    const rt = prov.runtime orelse pcol.RuntimeInfo{};
    const runtime_models = rt.Models orelse &.{};
    const custom_models = prov.config.models orelse &.{};
    const count = if (prov.builtin) runtime_models.len else custom_models.len;

    const title = if (prov.builtin)
        builtinDisplayName(prov.config.id, prov.config.name)
    else
        m.fallback(prov.config.name, prov.config.id);

    const tile_tone: TileTone = if (active) .accent else .neutral;
    try brandTile(c, prov.config.id, title, rect(r.x + 8, r.y + 10, 26, 26), tile_tone);

    const is_pi = prov.builtin and std.ascii.eqlIgnoreCase(prov.config.id, "pi");
    const is_connected = if (is_pi) rt.Available else if (prov.builtin) (runtimeLoggedIn(rt) or rt.Available) else prov.config.enabled;
    const dot_color = if (is_connected) pal.success else alpha(pal.text_subtle, 0.36);

    // Title line + right-aligned 6x6 status dot
    const text_x = r.x + 42;
    const dot_r = rect(r.right() - 14, r.y + 13, 6, 6);
    const title_w = @max(10, dot_r.x - text_x - 6);
    const title_color = if (active or input.hovered) pal.text else pal.text_muted;
    try c.labelWeight(rect(text_x, r.y + 6, title_w, 18), title, 12.5, if (active) .medium else .regular, title_color, false);
    try c.box(dot_r, 3, dot_color);

    // Subtitle line (email for logged-in subscription, or model count for Pi without OAuth info)
    const subtitle: m.Str = blk: {
        if (prov.builtin) {
            if (!is_pi) {
                if (rt.Account) |acc| {
                    if (acc.email.len > 0) break :blk acc.email;
                    if (acc.logged_in) break :blk m.fallback(acc.workspace, s.local("Connected", "已连接"));
                }
            }
            if (count > 0) break :blk try f.fmt("{d} {s}", .{ count, s.local(if (count == 1) "model" else "models", "个模型") });
            break :blk if (rt.Available) s.local("Installed", "已安装") else s.local("Not installed", "未安装");
        } else {
            const oauth = findProviderOAuth(&s.data, prov.config.id);
            const uses_oauth = (oauth != null and oauth.?.connected) or
                (prov.config.api_key.len == 0 and (matches(prov.config.id, "opencode") or matches(prov.config.name, "opencode")));
            const proto = if (uses_oauth) "OAuth" else protocolShortLabel(s, prov.config.api);
            break :blk try f.fmt("{s} · {d} {s}", .{ proto, count, s.local(if (count == 1) "model" else "models", "个模型") });
        }
    };
    try c.labelStyled(rect(text_x, r.y + 24, @max(10, r.right() - text_x - 8), 16), subtitle, .{
        .px = 11,
        .color = pal.text_subtle,
    });

    if (input.clicked) {
        s.provider = prov.key;
        s.model_scroll = .{};
        s.capability_filter = 0;
        // Open config editor automatically when provider has <= 1 model or missing base URL
        // (keeps single-model/new providers immediately editable while showing full 2-col grid for populated providers)
        s.provider_config_open = if (prov.builtin) false else (custom_models.len <= 1 or prov.config.base_url.len == 0);
        s.provider_wizard_step = 0;
        s.provider_add_model_open = false;
        s.provider_fetch_drawer_open = false;
        s.provider_fetch_show_all = false;
        s.provider_editing_model = null;
        s.new_provider = null;
        s.menu = null;
        c.requestFrame();
    }
    return input.clicked;
}

fn custom(cfg: pcol.ProviderConfig) Provider {
    return .{ .key = providerId(cfg.id, false), .config = cfg };
}

fn addProvider(f: *m.Frame, area: w.Rect) !void {
    const c = f.c;
    const s = f.s;
    const pal = c.palette;
    if (area.isEmpty() or area.intersect(c.layer.clip).isEmpty()) return;
    const input = try c.control(id("provider.add"), area, true);
    const fill = if (input.pressed)
        pal.surface_pressed
    else if (input.hovered)
        pal.accent_surface
    else if (pal.dark)
        alpha(white, 0.06)
    else
        alpha(white, 0.80);
    const edge = if (input.focused and c.focus_visible)
        pal.focus
    else if (input.hovered)
        alpha(pal.accent, 0.42)
    else
        pal.border;
    const ink = if (input.hovered) pal.accent else pal.text;
    try c.border(area, 8, fill, edge, 1 / c.scale);
    const lbl = s.local("Add provider", "添加供应商");
    const tw = try textWidth(c, lbl, 12, .medium);
    const total_w = 13 + 5 + tw;
    const sx = area.x + @max(8, (area.w - total_w) / 2);
    try c.icon(.plus, rect(sx, area.y + (area.h - 13) / 2, 13, 13), ink);
    try c.labelWeight(rect(sx + 18, area.y, @min(tw + 2, area.right() - sx - 20), area.h), lbl, 12, .medium, ink, false);
    if (input.clicked) try startNewProvider(f);
}

fn rail(p: *l.Pane, query: m.Str) !Provider {
    const f = p.f;
    const s = f.s;
    const c = f.c;
    const pal = c.palette;
    const saved = s.data.settings.model_providers orelse &.{};
    var current = s.provider orelse providerId("codex", true);
    if (s.new_provider == null) {
        const builtin = for (g.runtime_ids) |rid| {
            if (providerId(rid, true) == current) break true;
        } else false;
        const exists = for (saved) |cfg| {
            if (providerId(cfg.id, false) == current) break true;
        } else false;
        if (!builtin and !exists) {
            current = providerId("codex", true);
            s.provider = current;
        }
    }

    var selected: Provider = undefined;
    var selected_set = false;

    var order: [g.runtime_ids.len]usize = undefined;
    var order_len: usize = 0;
    var visible_builtins: usize = 0;
    // Pass 1: logged-in or available runtimes first
    for (g.runtime_ids, g.runtime_names, 0..) |rid, label, i| {
        const display = builtinDisplayName(rid, label);
        if (matches(display, query) or matches(label, query) or matches(rid, query)) visible_builtins += 1;
        const rt = g.runtime(&s.data, rid);
        const ready = if (rt) |info| (if (std.ascii.eqlIgnoreCase(rid, "pi")) info.Available else (runtimeLoggedIn(info) or info.Available)) else false;
        if (ready) {
            order[order_len] = i;
            order_len += 1;
        }
    }
    // Pass 2: remaining built-in runtimes
    for (g.runtime_ids, 0..) |rid, i| {
        const rt = g.runtime(&s.data, rid);
        const ready = if (rt) |info| (if (std.ascii.eqlIgnoreCase(rid, "pi")) info.Available else (runtimeLoggedIn(info) or info.Available)) else false;
        if (!ready) {
            order[order_len] = i;
            order_len += 1;
        }
    }

    const rail_first = c.scene.items.items.len;
    var active_rel: ?w.Rect = null;

    // Section 1: Subscriptions & logins (logged-in / available runtimes ordered cleanly first)
    if (visible_builtins > 0 or query.len == 0) {
        const sec1 = p.spacedRow(20, 4).inset(.{ .left = 6, .right = 6 });
        if (!sec1.intersect(p.view).isEmpty()) {
            try c.labelWeight(sec1, s.local("Subscriptions & logins", "订阅与登录"), 11, .medium, pal.text_subtle, false);
        }
    }

    for (order[0..order_len]) |idx| {
        const rid = g.runtime_ids[idx];
        const label = g.runtime_names[idx];
        const display = builtinDisplayName(rid, label);
        const prov = Provider{
            .key = providerId(rid, true),
            .config = .{ .id = rid, .name = display },
            .builtin = true,
            .runtime = g.runtime(&s.data, rid),
        };
        const hit_query = matches(display, query) or matches(label, query) or matches(rid, query);
        if (hit_query) {
            const row_r = p.spacedRow(46, 3);
            if (try providerCardEx(p, prov, current, row_r, false)) current = prov.key;
            if (prov.key == current) active_rel = rect(row_r.x - p.body.x, row_r.y - p.start, row_r.w, row_r.h);
        }
        if (!selected_set or prov.key == current) {
            selected = prov;
            selected_set = true;
        }
    }

    // Section 2: Custom providers (N) with inline quick '+' icon button
    if (visible_builtins > 0 or query.len == 0) p.y += 8;
    const sec2 = p.spacedRow(22, 4);
    if (!sec2.intersect(p.view).isEmpty()) {
        const hdr = if (saved.len > 0)
            try f.fmt("{s} ({d})", .{ s.local("Custom providers", "自定义供应商"), saved.len })
        else
            s.local("Custom providers", "自定义供应商");
        try c.labelWeight(rect(sec2.x + 6, sec2.y, @max(10, sec2.w - 30), sec2.h), hdr, 11, .medium, pal.text_subtle, false);
        const add_btn = rect(sec2.right() - 22, sec2.y + 1, 20, 20);
        const add_in = try c.control(id("provider.rail_quick_add"), add_btn, true);
        if (add_in.hovered) try c.border(add_btn, 5, pal.accent_surface, alpha(pal.accent, 0.35), 1 / c.scale);
        try c.icon(.plus, rect(add_btn.x + 4, add_btn.y + 4, 12, 12), if (add_in.hovered) pal.accent else pal.icon_muted);
        if (add_in.clicked) try startNewProvider(f);
    }

    for (saved) |cfg| {
        const prov = custom(cfg);
        const hit_query = matches(cfg.name, query) or matches(cfg.id, query) or matches(cfg.base_url, query);
        if (hit_query) {
            const row_r = p.spacedRow(46, 3);
            if (try providerCardEx(p, prov, current, row_r, false)) current = prov.key;
            if (prov.key == current) active_rel = rect(row_r.x - p.body.x, row_r.y - p.start, row_r.w, row_r.h);
        }
        if (current == prov.key) {
            selected = prov;
            s.new_provider = null;
        }
    }
    if (active_rel) |rel| {
        var pill = try c.elasticPillFor(id("provider.rail.pill"), current, rel, false, 0.05, c.focus_visible);
        pill.x += p.body.x;
        pill.y += p.start;
        if (!pill.intersect(p.view).isEmpty()) {
            const before_pill = c.scene.items.items.len;
            try ui.glass.paintLiquidActivePill(c, pill, 9, 1);
            const slice = c.scene.items.items[rail_first..];
            std.mem.rotate(@TypeOf(slice[0]), slice, before_pill - rail_first);
        }
    }
    if (s.new_provider) |n| return wizardProvider(f, n);
    return selected;
}

fn syncModelsDraft(s: *m.SettingsState, key: u64, saved: []const pcol.CustomModelEntry) !void {
    var h: u64 = key;
    for (saved) |entry| {
        h = m.keyed(h, entry.id);
        h = m.keyed(h, entry.name);
        h ^= @as(u64, @intFromBool(entry.enabled)) << 1;
        h ^= @as(u64, @intFromBool(entry.reasoning)) << 2;
        h ^= @as(u64, @intFromBool(entry.input_images)) << 3;
        h ^= @as(u64, @intCast(@max(0, entry.context_window)));
    }
    if (s.provider_models_key == key and s.provider_models_source_hash == h) return;
    s.provider_models_key = key;
    s.provider_models_source_hash = h;
    s.provider_models_draft.clearRetainingCapacity();
    if (s.provider_models_arena) |*arena| arena.deinit();
    s.provider_models_arena = std.heap.ArenaAllocator.init(s.allocator);
    const aa = s.provider_models_arena.?.allocator();
    for (saved) |entry| {
        var copy = entry;
        copy.id = try aa.dupe(u8, entry.id);
        copy.name = try aa.dupe(u8, entry.name);
        try s.provider_models_draft.append(s.allocator, copy);
    }
}

fn ensureModelsArena(s: *m.SettingsState) std.mem.Allocator {
    if (s.provider_models_arena == null) s.provider_models_arena = std.heap.ArenaAllocator.init(s.allocator);
    return s.provider_models_arena.?.allocator();
}

fn maskFromAgents(agents: []const m.Str, api: m.Str) u32 {
    var mask: u32 = 0;
    const list = if (agents.len > 0) agents else protocolRuntimes(api);
    for (g.runtime_ids, 0..) |rid, i| {
        if (hasAgent(list, rid)) mask |= (@as(u32, 1) << @intCast(i));
    }
    return mask;
}

fn agentsFromMask(c: *w.UiContext, mask: u32) ![]const m.Str {
    var list: std.ArrayList(m.Str) = .empty;
    for (g.runtime_ids, 0..) |rid, i| {
        if ((mask & (@as(u32, 1) << @intCast(i))) != 0) try list.append(c.temp(), rid);
    }
    return list.items;
}

fn findProviderOAuth(data: *const m.SettingsData, prov_id: m.Str) ?pcol.ProviderOAuthStatus {
    for (data.provider_oauth) |st| {
        if (std.ascii.eqlIgnoreCase(st.provider_id, prov_id)) return st;
    }
    return null;
}

fn providerOAuthSection(p: *l.Pane, prov: Provider, base_url: m.Str) !void {
    const f = p.f;
    const c = f.c;
    const s = f.s;
    const maybe_st = findProviderOAuth(&s.data, prov.config.id);
    const is_oauth_vendor = matches(prov.config.id, "opencode") or matches(prov.config.name, "opencode");
    if (maybe_st == null and !is_oauth_vendor) return;
    const st = maybe_st orelse pcol.ProviderOAuthStatus{ .provider_id = prov.config.id };
    const running = m.equal(st.state, "running");

    const title_r = p.spacedRow(18, 4);
    if (!title_r.intersect(p.view).isEmpty()) {
        try c.labelWeight(title_r, s.local("Provider OAuth", "供应商 OAuth 认证"), 11.5, .medium, c.palette.text_subtle, false);
    }
    const desc = if (st.connected)
        m.fallback(st.email, m.fallback(st.org_name, s.local("Connected via OAuth", "已通过 OAuth 连接")))
    else if (running)
        m.fallback(st.message, s.local("Complete sign-in in browser…", "请在浏览器中完成登录…"))
    else
        s.local("Sign in with provider OAuth instead of a static API key.", "使用供应商 OAuth 登录以替代静态 API 密钥。");
    const row = try p.flatRow(s.local("OAuth status", "OAuth 状态"), desc, 190, 28, running or st.@"error".len > 0 or st.last_error.len > 0);
    if (!row.intersect(p.view).isEmpty()) {
        const tone: w.Tone = if (st.connected) .success else if (running) .accent else .neutral;
        const badge_txt = if (st.connected) s.local("Connected", "已连接") else if (running) s.local("Signing in…", "登录中…") else s.local("Disconnected", "未连接");
        try w.badge(c, rect(row.x, row.y + 4, 82, 20), badge_txt, tone);
        const btn_r = rect(row.x + 88, row.y, row.w - 88, 28);
        if (running) {
            if (try l.dangerGlassButton(c, m.keyed(id("prov.oauth.cancel"), prov.config.id), btn_r, s.tr(.cancel), .x, true)) {
                try f.emit(.{ .provider_oauth_cancel = prov.config.id });
            }
        } else if (st.connected) {
            if (try l.glassButton(c, m.keyed(id("prov.oauth.logout"), prov.config.id), btn_r, s.local("Disconnect", "断开连接"), .x, true)) {
                try f.emit(.{ .provider_oauth_logout = prov.config.id });
            }
        } else {
            if (try l.glassButton(c, m.keyed(id("prov.oauth.start"), prov.config.id), btn_r, s.local("Connect", "连接"), .link, true)) {
                try f.emit(.{ .provider_oauth_start = .{ .provider_id = prov.config.id, .base_url = base_url } });
            }
        }
    }
    if (running and st.auth_url.len > 0) {
        const ur = try p.flatRow(s.local("Auth URL", "授权链接"), st.auth_url, 152, 28, st.user_code.len > 0);
        if (!ur.intersect(p.view).isEmpty()) {
            const half = (ur.w - 6) / 2;
            if (try l.glassButton(c, m.keyed(id("prov.oauth.open"), prov.config.id), rect(ur.x, ur.y, half, 28), s.local("Open", "打开"), .external_link, true))
                try f.emit(.{ .open_url = st.auth_url });
            if (try l.glassButton(c, m.keyed(id("prov.oauth.copy_url"), prov.config.id), rect(ur.x + half + 6, ur.y, half, 28), s.local("Copy", "复制"), .copy, true))
                try l.copyText(f, st.auth_url);
        }
    }
    if (running and st.user_code.len > 0) {
        const copy_lbl = s.local("Copy", "复制");
        const copy_w = try l.buttonWidth(c, copy_lbl, .copy);
        const cr = try p.flatRow(s.local("Device code", "设备验证码"), "", @max(178, copy_w + 112), 28, false);
        if (!cr.intersect(p.view).isEmpty()) {
            const pill = rect(cr.x, cr.y, @max(40, cr.w - copy_w - 6), 28);
            try c.border(pill, 7, c.palette.code_bg, c.palette.border, 1 / c.scale);
            try c.labelStyled(pill, st.user_code, .{ .px = 12.5, .weight = .bold, .mono = true, .align_x = .center, .color = c.palette.accent });
            if (try l.glassButton(c, m.keyed(id("prov.oauth.copy_code"), prov.config.id), rect(pill.right() + 6, cr.y, copy_w, 28), copy_lbl, .copy, true))
                try l.copyText(f, st.user_code);
        }
    }
    const err_msg = m.fallback(st.@"error", st.last_error);
    if (!st.connected and err_msg.len > 0) try l.banner(p, err_msg, .danger);
}

fn choosePreset(f: *m.Frame, key: u64, pre: PresetSpec) !void {
    const s = f.s;
    var provider_id = pre.id;
    var suffix: usize = 2;
    while (true) : (suffix += 1) {
        for (s.data.settings.model_providers orelse &.{}) |saved| {
            if (std.ascii.eqlIgnoreCase(saved.id, provider_id)) break;
        } else break;
        provider_id = try f.fmt("{s}-{d}", .{ pre.id, suffix });
    }
    const base = if (m.equal(pre.id, "magpie")) m.fallback(s.data.magpie_base_url, pre.base_url) else pre.base_url;
    try (try s.editor(w.childId(key, id("preset.id")), "", false)).setText(provider_id);
    try (try s.editor(w.childId(key, 6), "", false)).setText(pre.label(s));
    try (try s.editor(w.childId(key, 7), "", false)).setText(pre.api);
    try (try s.editor(w.childId(key, 1), "", false)).setText(base);
    try (try s.editor(w.childId(key, 2), "", false)).setText("");
    for (0..s.provider_header_rows) |i| {
        for ([_]usize{ 42, 43 }) |field| {
            if (s.editors.get(w.childId(w.childId(key, field), i))) |entry| try entry.value.setText("");
        }
    }
    s.provider_header_rows = 0;
    s.provider_headers_open = false;
    s.provider_draft_agents = maskFromAgents(&.{}, pre.api);
    s.provider_draft_agents_key = key;
    s.provider_models_key = 0;
    try syncModelsDraft(s, key, pre.models);
    s.provider_wizard_step = 1;
    s.model_scroll.offset = 0;
    f.c.requestFrame();
}

test "OpenCode Go preset binds its canonical endpoint, agents and advertised models" {
    const t = std.testing;
    const c = try w.UiContext.init(t.allocator, null);
    defer c.deinit();
    var s = m.SettingsState.init(t.allocator);
    defer s.deinit();
    s.data.settings.model_providers = &.{.{ .id = "opencode-go" }};
    var frame = m.Frame{ .s = &s, .c = c };
    const key = providerId("custom-1", false);
    const pre = for (provider_presets) |preset| {
        if (m.equal(preset.id, "opencode-go")) break preset;
    } else return error.MissingPreset;
    try choosePreset(&frame, key, pre);
    const saved_id = (try s.editor(w.childId(key, id("preset.id")), "custom-1", false)).text();
    try t.expectEqualStrings("opencode-go-2", saved_id);
    const cfg = try readDraftConfig(&s, c, .{ .key = key, .config = .{ .id = saved_id }, .creating = true });
    try t.expectEqualStrings("multi", cfg.api);
    try t.expectEqualStrings("https://opencode.ai/inference/go", cfg.base_url);
    try t.expectEqual(@as(usize, 5), cfg.agents.?.len);
    try t.expectEqual(@as(usize, 6), cfg.models.?.len);
    const proto = try s.editor(w.childId(key, 7), "openai-responses", false);
    const url = try s.editor(w.childId(key, 1), "", false);
    try selectProtocol(proto, url, "anthropic-messages");
    try t.expectEqualStrings("https://opencode.ai/inference/go/anthropic", url.text());
}

fn presetCatalog(p: *l.Pane, key: u64) !void {
    const f = p.f;
    const c = f.c;
    const s = f.s;
    try p.section(s.local("Preset providers", "预设供应商"));
    const search_key = w.childId(key, id("preset.search"));
    const search = try s.editor(search_key, "", false);
    const search_r = p.spacedRow(30, 8);
    if (!search_r.intersect(p.view).isEmpty()) {
        _ = try glassSearchInput(c, search_key, search_r, search, s.local("Search preset providers…", "搜索预设供应商…"));
    }
    const filter_key = w.childId(key, id("preset.category"));
    var category: PresetCategory = @fromBackingInt(@intCast((try c.memory(filter_key)).index));
    const labels = [_]m.Str{ s.local("All", "全部"), s.local("Cloud", "主流云端"), s.local("Anthropic API", "Anthropic 协议"), s.local("Gateway & local", "网关与本地") };
    var filters = p.spacedRow(24, 8);
    var x = filters.x;
    for (labels, std.enums.values(PresetCategory)) |label, cat| {
        const width = @min(filters.w, 18 + try textWidth(c, label, 11, .medium));
        if (x > filters.x and x + width > filters.right()) {
            filters = p.spacedRow(24, 8);
            x = filters.x;
        }
        const pill = rect(x, filters.y, width, filters.h);
        x += width + 4;
        if (pill.intersect(p.view).isEmpty()) continue;
        const hit = try c.control(w.childId(filter_key, @backingInt(cat)), pill, true);
        if (hit.clicked) {
            category = cat;
            (try c.memory(filter_key)).index = @backingInt(cat);
            c.requestFrame();
        }
        const active = category == cat;
        try c.border(pill, pill.h / 2, if (active) c.palette.accent_surface else if (hit.hovered) ui.glass.glassHoverBg(c.palette) else ui.glass.glassControlBg(c.palette, false), if (active) c.palette.accent else if (hit.hovered) ui.glass.glassHoverBorder(c.palette) else c.palette.border_subtle, 1 / c.scale);
        try c.labelWeight(pill, label, 11, .medium, if (active) c.palette.accent else c.palette.text_muted, true);
    }

    const cols: usize = if (p.body.w >= 486) 3 else if (p.body.w >= 284) 2 else 1;
    const gap: f32 = 8;
    var visible: usize = 0;
    var row: w.Rect = .{};
    const query = std.mem.trim(u8, search.text(), " \t\r\n");
    for (provider_presets, 0..) |base, i| {
        const pre = filteredPreset(base, category) orelse continue;
        const label = pre.label(s);
        if (!matches(pre.name, query) and !matches(label, query) and !matches(pre.id, query) and !matches(pre.base_url, query)) continue;
        const col = visible % cols;
        if (col == 0) row = p.spacedRow(68, gap);
        visible += 1;
        const width = (row.w + gap) / @as(f32, @floatFromInt(cols)) - gap;
        const card = rect(row.x + @as(f32, @floatFromInt(col)) * (width + gap), row.y, width, row.h);
        if (card.intersect(p.view).isEmpty()) continue;
        const hit = try c.control(w.childId(id("provider.preset"), i), card, true);
        const pal = c.palette;
        try c.border(card, 10, if (hit.hovered) ui.glass.glassHoverBg(pal) else ui.glass.glassControlBg(pal, false), if (hit.hovered or (hit.focused and c.focus_visible)) pal.accent else ui.glass.glassCardBorder(pal), 1 / c.scale);
        const running = m.equal(pre.id, "magpie") and s.data.magpie_base_url.len != 0;
        try brandTile(c, pre.id, label, rect(card.x + 8, card.y + 9, 26, 26), if (running) .success else .neutral);
        try c.labelWeight(rect(card.x + 40, card.y + 6, card.w - 48, 30), label, 12.5, .semibold, pal.text, false);

        const agents = protocolRuntimes(pre.api);
        const mark: f32 = 12;
        const right = card.right() - 8;
        const proto_lbl = protocolShortLabel(s, pre.api);
        const badge_need = 12 + try textWidth(c, proto_lbl, 10, .medium);
        const max_icons_w = @max(0, card.w - 22 - badge_need);
        const max_icons: usize = @intFromFloat(@floor(max_icons_w / (mark + 2)));
        const shown_icons = if (agents.len <= max_icons) agents.len else @min(agents.len, max_icons -| 1);
        const overflow = agents.len - shown_icons;
        const overflow_txt = if (overflow > 0) try f.fmt("+{d}", .{overflow}) else "";
        const overflow_w = if (overflow > 0) 6 + try textWidth(c, overflow_txt, 9.5, .medium) else 0;
        const icons_total_w = @as(f32, @floatFromInt(shown_icons)) * (mark + 2) + overflow_w;
        var ax = right - icons_total_w;
        const badge_w = @min(@max(0, ax - card.x - 10), badge_need);
        const badge = rect(card.x + 8, card.y + 40, badge_w, 18);
        try c.border(badge, 5, pal.accent_surface, pal.border_subtle, 1 / c.scale);
        try c.labelWeight(badge, proto_lbl, 10, .medium, pal.text_muted, true);
        for (agents[0..shown_icons]) |agent| {
            try c.runtimeBrand(agent, rect(ax, badge.y + 3, mark, mark), pal.text);
            ax += mark + 2;
        }
        if (overflow > 0) {
            try c.labelWeight(rect(ax + 1, badge.y, overflow_w, badge.h), overflow_txt, 9.5, .medium, pal.text_subtle, false);
        }
        if (hit.clicked) try choosePreset(f, key, pre);
    }
    if (visible == 0) try c.label(p.row(30), s.local("No matching providers", "没有匹配的供应商"), 12, c.palette.text_muted, true);
}

fn headersEditor(p: *l.Pane, key: u64, saved_headers: ?pcol.Map(m.Str)) !?pcol.Map(m.Str) {
    const f = p.f;
    const c = f.c;
    const s = f.s;
    const count_saved: usize = if (saved_headers) |h| h.map.count() else 0;
    const sync_key = m.keyed(key, try f.fmt("hdr:{d}", .{count_saved}));
    if (s.provider_header_synced != sync_key) {
        s.provider_header_synced = sync_key;
        s.provider_header_rows = count_saved;
    }
    const hdr_r = p.spacedRow(28, 6);
    if (!hdr_r.intersect(p.view).isEmpty()) {
        try c.label(rect(hdr_r.x, hdr_r.y, @max(40, hdr_r.w - 160), 26), try f.fmt("{s} ({d})", .{ s.local("HTTP headers", "HTTP 请求头"), s.provider_header_rows }), 12.5, c.palette.text_muted, false);
        const bw: f32 = 72;
        if (try l.glassButton(c, w.childId(key, 40), rect(hdr_r.right() - bw * 2 - 6, hdr_r.y, bw, 25), if (s.provider_headers_open) s.local("Hide", "收起") else s.local("Edit", "编辑"), null, true)) {
            s.provider_headers_open = !s.provider_headers_open;
            c.requestFrame();
        }
        if (try l.glassButton(c, w.childId(key, 41), rect(hdr_r.right() - bw, hdr_r.y, bw, 25), s.local("Add", "添加"), .plus, true)) {
            s.provider_headers_open = true;
            s.provider_header_rows += 1;
            c.requestFrame();
        }
    }
    if (s.provider_headers_open) {
        var remove_idx: ?usize = null;
        for (0..s.provider_header_rows) |hi| {
            const init_k: m.Str = if (saved_headers) |h| (if (hi < h.map.count()) h.map.keys()[hi] else "") else "";
            const init_v: m.Str = if (saved_headers) |h| (if (hi < h.map.count()) h.map.values()[hi] else "") else "";
            const kid = w.childId(w.childId(key, 42), hi);
            const vid = w.childId(w.childId(key, 43), hi);
            const ked = try s.editor(kid, init_k, false);
            const ved = try s.editor(vid, init_v, false);
            const r = p.spacedRow(30, 6);
            if (r.intersect(p.view).isEmpty()) continue;
            const fw = @max(40, (r.w - 38) / 2);
            _ = try w.textInput(c, kid, rect(r.x, r.y, fw, 30), ked, .{ .placeholder = "Header-Name", .font = .{ .px = 12.5, .mono = true } });
            _ = try w.textInput(c, vid, rect(r.x + fw + 6, r.y, fw, 30), ved, .{ .placeholder = "Value", .font = .{ .px = 12.5, .mono = true } });
            if ((try w.iconButton(c, w.childId(w.childId(key, 44), hi), rect(r.right() - 28, r.y + 1, 28, 28), .trash, .{})).clicked) remove_idx = hi;
        }
        if (remove_idx) |rm| {
            for (rm..s.provider_header_rows - 1) |hi| {
                const nk = try c.temp().dupe(u8, (try s.editor(w.childId(w.childId(key, 42), hi + 1), "", false)).text());
                const nv = try c.temp().dupe(u8, (try s.editor(w.childId(w.childId(key, 43), hi + 1), "", false)).text());
                try (try s.editor(w.childId(w.childId(key, 42), hi), "", false)).setText(nk);
                try (try s.editor(w.childId(w.childId(key, 43), hi), "", false)).setText(nv);
            }
            try (try s.editor(w.childId(w.childId(key, 42), s.provider_header_rows - 1), "", false)).setText("");
            try (try s.editor(w.childId(w.childId(key, 43), s.provider_header_rows - 1), "", false)).setText("");
            s.provider_header_rows -= 1;
            c.requestFrame();
        }
    }
    return draftHeaders(s, c, key, saved_headers);
}
fn draftHeaders(s: *m.SettingsState, c: *w.UiContext, key: u64, saved_headers: ?pcol.Map(m.Str)) !?pcol.Map(m.Str) {
    if (s.provider_header_rows == 0) return null;
    var map = pcol.Map(m.Str){};
    for (0..s.provider_header_rows) |hi| {
        const init_k: m.Str = if (saved_headers) |h| (if (hi < h.map.count()) h.map.keys()[hi] else "") else "";
        const init_v: m.Str = if (saved_headers) |h| (if (hi < h.map.count()) h.map.values()[hi] else "") else "";
        const k_txt = std.mem.trim(u8, (try s.editor(w.childId(w.childId(key, 42), hi), init_k, false)).text(), " \t");
        const v_txt = (try s.editor(w.childId(w.childId(key, 43), hi), init_v, false)).text();
        if (k_txt.len > 0) try map.map.put(c.temp(), k_txt, v_txt);
    }
    return if (map.map.count() > 0) map else null;
}

fn agentBindingsRow(p: *l.Pane, key: u64, cfg: pcol.ProviderConfig) ![]const m.Str {
    const f = p.f;
    const c = f.c;
    const s = f.s;
    if (s.provider_draft_agents_key != key) {
        s.provider_draft_agents_key = key;
        s.provider_draft_agents = maskFromAgents(cfg.agents orelse &.{}, cfg.api);
    }
    const compat = protocolRuntimes(cfg.api);
    const head_r = p.spacedRow(30, 6);
    const lbl_w: f32 = @min(96, head_r.w * 0.25);
    const chips_start_x = head_r.x + lbl_w + 4;
    const chips_avail_w = @max(60, head_r.right() - chips_start_x);
    if (!head_r.intersect(p.view).isEmpty()) {
        try c.label(rect(head_r.x, head_r.y, lbl_w, 30), s.local("Agents", "绑定智能体"), 12.5, c.palette.text_muted, false);
    }
    var x = chips_start_x;
    var y = head_r.y;
    for (g.runtime_ids, g.runtime_names, 0..) |rid, name, i| {
        const bit: u32 = @as(u32, 1) << @intCast(i);
        const supported = compat.len == 0 or hasAgent(compat, rid);
        const on = supported and (s.provider_draft_agents & bit) != 0;
        const bw = @min(chips_avail_w, 13 + 5 + (try textWidth(c, name, 11.5, .medium)) + 18);
        if (x > chips_start_x and x + bw > head_r.right()) {
            const next_r = p.spacedRow(30, 4);
            x = chips_start_x;
            y = next_r.y;
        }
        const chip = rect(x, y, bw, 30);
        x += bw + 6;
        if (chip.intersect(p.view).isEmpty()) continue;
        const act = try c.control(w.childId(w.childId(key, 50), i), chip, supported);
        if (!supported) {
            try c.border(chip, 9, l.glassTint(c.palette, 0.30, 0.22), c.palette.border_subtle, 1 / c.scale);
        } else if (on) {
            try ui.glass.paintLiquidActivePill(c, chip, 9, 1);
        } else {
            try l.choiceSurface(c, chip, act, false);
        }
        try c.runtimeBrand(rid, rect(chip.x + 8, chip.y + 8.5, 13, 13), if (!supported) c.palette.text_subtle else null);
        try c.labelWeight(chip.inset(.{ .left = 26, .right = 6 }), name, 11.5, .medium, if (!supported) c.palette.text_subtle else if (on) c.palette.text else c.palette.text_muted, false);
        if (act.clicked and supported) {
            s.provider_draft_agents ^= bit;
            c.requestFrame();
        }
    }
    return agentsFromMask(c, s.provider_draft_agents);
}

/// Fetched models shown before the drawer's Show all toggle.
const fetched_preview: usize = 8;

fn customModelCrudSection(p: *l.Pane, prov: Provider, cfg: *pcol.ProviderConfig) !void {
    const f = p.f;
    const c = f.c;
    const s = f.s;
    const key = prov.key;
    if (!prov.creating or s.provider_models_key != key) try syncModelsDraft(s, key, prov.config.models orelse &.{});

    const bar = p.row(30);
    if (!bar.intersect(p.view).isEmpty()) {
        var x = bar.x;
        const add_lbl = s.local("Add model", "添加模型");
        const aw = @min(bar.w, try l.buttonWidth(c, add_lbl, .plus));
        if (try l.glassButton(c, w.childId(key, 60), rect(x, bar.y, aw, 28), add_lbl, .plus, true)) {
            s.provider_add_model_open = !s.provider_add_model_open;
            c.requestFrame();
        }
        x += aw + 6;
        const en_lbl = s.local("Enable all", "全部启用");
        const ew = @min(bar.right() - x, try l.buttonWidth(c, en_lbl, null));
        if (ew > 36 and try l.glassButton(c, w.childId(key, 61), rect(x, bar.y, ew, 28), en_lbl, null, s.provider_models_draft.items.len > 0)) {
            for (s.provider_models_draft.items) |*entry| entry.enabled = true;
            cfg.models = s.provider_models_draft.items;
            try f.emit(.{ .provider_save = cfg.* });
        }
        x += ew + 6;
        const dis_lbl = s.local("Disable all", "全部停用");
        const dw = @min(bar.right() - x, try l.buttonWidth(c, dis_lbl, null));
        if (dw > 36 and try l.glassButton(c, w.childId(key, 62), rect(x, bar.y, dw, 28), dis_lbl, null, s.provider_models_draft.items.len > 0)) {
            for (s.provider_models_draft.items) |*entry| entry.enabled = false;
            cfg.models = s.provider_models_draft.items;
            try f.emit(.{ .provider_save = cfg.* });
        }
        x += dw + 6;
        const has_fetched = s.data.fetched_models.len > 0 and (s.data.fetched_provider_id.len == 0 or std.ascii.eqlIgnoreCase(s.data.fetched_provider_id, prov.config.id));
        if (has_fetched) {
            const imp_lbl = try f.fmt("{s} ({d})", .{ s.local("Import fetched", "导入拉取"), s.data.fetched_models.len });
            const iw = @min(bar.right() - x, try l.buttonWidth(c, imp_lbl, .download));
            if (iw > 36 and try l.glassButton(c, w.childId(key, 63), rect(x, bar.y, iw, 28), imp_lbl, .download, true)) {
                s.provider_fetch_drawer_open = !s.provider_fetch_drawer_open;
                c.requestFrame();
            }
        }
    }

    // Add Custom Model Form
    if (s.provider_add_model_open) {
        const mid_ed = try s.editor(w.childId(key, 70), "", false);
        const mname_ed = try s.editor(w.childId(key, 71), "", false);
        const ctx_ed = try s.editor(w.childId(key, 72), "128000", false);
        const max_ed = try s.editor(w.childId(key, 73), "16384", false);
        const r1 = p.row(30);
        if (!r1.intersect(p.view).isEmpty()) {
            const hw = (r1.w - 6) / 2;
            _ = try w.textInput(c, w.childId(key, 70), rect(r1.x, r1.y, hw, 30), mid_ed, .{ .placeholder = s.local("Model ID (e.g. gpt-5)", "模型 ID（如 gpt-5）"), .font = .{ .px = 12.5, .mono = true } });
            _ = try w.textInput(c, w.childId(key, 71), rect(r1.x + hw + 6, r1.y, hw, 30), mname_ed, .{ .placeholder = s.local("Display name", "显示名称"), .font = .{ .px = 12.5 } });
        }
        const r2 = p.row(30);
        if (!r2.intersect(p.view).isEmpty()) {
            const cw = (r2.w - 96) / 2;
            _ = try w.textInput(c, w.childId(key, 72), rect(r2.x, r2.y, cw, 30), ctx_ed, .{ .placeholder = "Context window", .font = .{ .px = 12.5, .mono = true } });
            _ = try w.textInput(c, w.childId(key, 73), rect(r2.x + cw + 6, r2.y, cw, 30), max_ed, .{ .placeholder = "Max tokens", .font = .{ .px = 12.5, .mono = true } });
            const trimmed_id = std.mem.trim(u8, mid_ed.text(), " \t");
            if (try l.accentButton(c, w.childId(key, 74), rect(r2.right() - 84, r2.y, 84, 30), s.local("Add", "添加"), .plus, trimmed_id.len > 0)) {
                const aa = ensureModelsArena(s);
                const ctx_val = std.fmt.parseInt(i64, std.mem.trim(u8, ctx_ed.text(), " \t"), 10) catch 128_000;
                const max_val = std.fmt.parseInt(i64, std.mem.trim(u8, max_ed.text(), " \t"), 10) catch 16_384;
                const dname = std.mem.trim(u8, mname_ed.text(), " \t");
                try s.provider_models_draft.append(s.allocator, .{
                    .id = try aa.dupe(u8, trimmed_id),
                    .name = try aa.dupe(u8, if (dname.len > 0) dname else trimmed_id),
                    .enabled = true,
                    .reasoning = false,
                    .input_images = false,
                    .tool_calling = true,
                    .context_window = ctx_val,
                    .max_tokens = max_val,
                });
                try mid_ed.setText("");
                try mname_ed.setText("");
                s.provider_add_model_open = false;
                cfg.models = s.provider_models_draft.items;
                try f.emit(.{ .provider_save = cfg.* });
            }
        }
    }

    // Fetch / Import drawer
    if (s.provider_fetch_drawer_open and s.data.fetched_models.len > 0) {
        try l.banner(p, s.local("Fetched models ready to import into this provider:", "已拉取到以下模型，可导入当前供应商："), .accent);
        const imp_all = p.row(28);
        if (!imp_all.intersect(p.view).isEmpty() and try l.glassButton(c, w.childId(key, 75), rect(imp_all.x, imp_all.y, @min(imp_all.w, 150), 28), s.local("Import all", "全部导入"), .download, true)) {
            const aa = ensureModelsArena(s);
            for (s.data.fetched_models) |fm| {
                const dup = for (s.provider_models_draft.items) |ex| {
                    if (m.equal(ex.id, fm.id)) break true;
                } else false;
                if (!dup) {
                    var cp = fm;
                    cp.id = try aa.dupe(u8, fm.id);
                    cp.name = try aa.dupe(u8, m.fallback(fm.name, fm.id));
                    cp.enabled = true;
                    try s.provider_models_draft.append(s.allocator, cp);
                }
            }
            s.provider_fetch_drawer_open = false;
            s.provider_fetch_show_all = false;
            cfg.models = s.provider_models_draft.items;
            try f.emit(.{ .provider_save = cfg.* });
        }
        const imp_lbl = s.local("Import", "导入");
        const imp_w = try l.buttonWidth(c, imp_lbl, .plus);
        // The drawer lists the first fetched_preview models inline. A toggle expands the
        // rest in place, so provider detail never nests a second scroll list.
        const fetched = s.data.fetched_models;
        const shown = if (s.provider_fetch_show_all) fetched.len else @min(fetched.len, fetched_preview);
        for (fetched[0..shown], 0..) |fm, fi| {
            const fr = p.row(28);
            if (fr.intersect(p.view).isEmpty()) continue;
            try c.label(rect(fr.x, fr.y, @max(40, fr.w - imp_w - 8), 28), m.fallback(fm.name, fm.id), 12, c.palette.text, false);
            if (try l.glassButton(c, w.childId(w.childId(key, 76), fi), rect(fr.right() - imp_w, fr.y, imp_w, 26), imp_lbl, .plus, true)) {
                const aa = ensureModelsArena(s);
                var cp = fm;
                cp.id = try aa.dupe(u8, fm.id);
                cp.name = try aa.dupe(u8, m.fallback(fm.name, fm.id));
                cp.enabled = true;
                try s.provider_models_draft.append(s.allocator, cp);
                cfg.models = s.provider_models_draft.items;
                try f.emit(.{ .provider_save = cfg.* });
            }
        }
        if (fetched.len > fetched_preview) {
            const tr = p.row(28);
            if (!tr.intersect(p.view).isEmpty()) {
                const lbl = if (s.provider_fetch_show_all)
                    s.local("Collapse", "收起更多")
                else
                    try f.fmt("{s} ({d})", .{ s.local("Show all", "显示全部"), fetched.len });
                const tw = try l.buttonWidth(c, lbl, null);
                if (try l.glassButton(c, w.childId(key, 77), rect(tr.x, tr.y, @min(tr.w, tw), 26), lbl, null, true)) {
                    s.provider_fetch_show_all = !s.provider_fetch_show_all;
                    c.requestFrame();
                }
            }
        }
    }

    // Inline capability toggles + Delete for each custom model
    var del_idx: ?usize = null;
    for (s.provider_models_draft.items, 0..) |*entry, mi| {
        const mr = p.row(30);
        if (mr.intersect(p.view).isEmpty()) continue;
        const mkey = w.childId(w.childId(key, 80), mi);
        const del_w: f32 = 26;
        const cap_w: f32 = 54;
        const right_used: f32 = del_w + 3 * (cap_w + 4) + 60;
        try c.labelWeight(rect(mr.x, mr.y, @max(40, mr.w - right_used), 28), m.fallback(entry.name, entry.id), 12, .medium, if (entry.enabled) c.palette.text else c.palette.text_subtle, false);
        var cx = mr.right() - right_used + 4;
        const en_in = try c.control(w.childId(mkey, 0), rect(cx, mr.y + 3, 50, 22), true);
        try w.badge(c, rect(cx, mr.y + 3, 50, 22), if (entry.enabled) s.local("On", "开") else s.local("Off", "关"), if (entry.enabled) .success else .neutral);
        if (en_in.clicked) {
            entry.enabled = !entry.enabled;
            cfg.models = s.provider_models_draft.items;
            try f.emit(.{ .provider_save = cfg.* });
        }
        cx += 54;
        const caps = [_]struct { lbl: m.Str, on: bool }{
            .{ .lbl = s.local("Reason", "推理"), .on = entry.reasoning },
            .{ .lbl = s.local("Vision", "视觉"), .on = entry.input_images },
            .{ .lbl = s.local("Tools", "工具"), .on = entry.tool_calling orelse false },
        };
        for (caps, 0..) |cap, ci| {
            const cap_r = rect(cx, mr.y + 3, cap_w, 22);
            const cin = try c.control(w.childId(mkey, ci + 1), cap_r, true);
            try w.badge(c, cap_r, cap.lbl, if (cap.on) .accent else .neutral);
            if (cin.clicked) {
                switch (ci) {
                    0 => entry.reasoning = !entry.reasoning,
                    1 => entry.input_images = !entry.input_images,
                    else => entry.tool_calling = !(entry.tool_calling orelse false),
                }
                cfg.models = s.provider_models_draft.items;
                try f.emit(.{ .provider_save = cfg.* });
            }
            cx += cap_w + 4;
        }
        if ((try w.iconButton(c, w.childId(mkey, 9), rect(mr.right() - del_w, mr.y + 1, del_w, 26), .trash, .{})).clicked) {
            del_idx = mi;
        }
    }
    if (del_idx) |di| {
        _ = s.provider_models_draft.orderedRemove(di);
        cfg.models = s.provider_models_draft.items;
        try f.emit(.{ .provider_save = cfg.* });
    }
    cfg.models = s.provider_models_draft.items;
}

/// How Kephal sends Codex image tool output (view_image) to a Responses gateway.
/// Go: domain.CodexToolImageCompatMode.
pub const ImageCompat = enum {
    /// Lift image parts on known strict gateways (OpenCode Go), and retry with a lift
    /// when another gateway rejects the native schema.
    auto,
    /// Always lift function_call_output images into a following user message.
    user_message,
    /// Always forward the native function_call_output payload.
    native,

    /// Canonical mode of a stored value. Unknown values mean auto.
    pub fn fromConfig(raw: m.Str) ImageCompat {
        const v = std.mem.trim(u8, raw, " \t\r\n");
        inline for (.{ "user_message", "user-message", "compat", "lift" }) |k| if (std.ascii.eqlIgnoreCase(v, k)) return .user_message;
        inline for (.{ "native", "off", "passthrough", "disabled" }) |k| if (std.ascii.eqlIgnoreCase(v, k)) return .native;
        return .auto;
    }

    /// Stored value. Auto is the empty default, as in the Go settings file.
    pub fn wire(self: ImageCompat) m.Str {
        return switch (self) {
            .auto => "",
            .user_message => "user_message",
            .native => "native",
        };
    }
};

/// Reports whether the provider editor shows the Codex image tool output setting:
/// the provider is enabled, Codex is one of its agents, and Codex reaches it over
/// the OpenAI Responses wire (Responses API, multi-protocol or Magpie gateways).
/// Go: settings_model_providers_detail.go showCodexToolImgCompat.
pub fn showsCodexToolImageCompat(cfg: pcol.ProviderConfig) bool {
    if (!cfg.enabled) return false;
    const api = m.fallback(cfg.api, "openai-responses");
    if (!(m.equal(api, "openai-responses") or m.equal(api, "multi") or m.equal(api, "magpie"))) return false;
    const agents = cfg.agents orelse &.{};
    return hasAgent(if (agents.len > 0) agents else protocolRuntimes(api), "codex");
}

/// Segmented Auto / User image / Native control for the Codex image tool output mode.
fn toolImageCompatRow(p: *l.Pane, key: u64, cfg: pcol.ProviderConfig) !m.Str {
    const f = p.f;
    const c = f.c;
    const s = f.s;
    if (s.provider_draft_image_compat_key != key) {
        s.provider_draft_image_compat_key = key;
        s.provider_draft_image_compat = ImageCompat.fromConfig(cfg.codex_tool_image_compat);
    }
    const current = s.provider_draft_image_compat orelse ImageCompat.fromConfig(cfg.codex_tool_image_compat);
    const text_r = p.spacedRow(34, 4);
    if (!text_r.intersect(p.view).isEmpty()) {
        try c.labelWeight(rect(text_r.x, text_r.y, text_r.w, 16), s.local("Codex image tool output", "Codex 图片工具输出兼容"), 12, .semibold, c.palette.text, false);
        try c.labelStyled(rect(text_r.x, text_r.y + 17, text_r.w, 16), s.local(
            "Lift view_image tool outputs into a user image message for Responses gateways that need a string function_call_output.",
            "为要求 function_call_output 为字符串的 Responses 网关，把 view_image 工具输出转为用户图片消息。",
        ), .{ .px = 11, .color = c.palette.text_muted });
    }
    const row = p.spacedRow(30, 10);
    var mode = current;
    if (!row.intersect(p.view).isEmpty()) {
        const labels = [_]m.Str{ s.local("Auto", "自动"), s.local("User image", "转为消息图片"), s.local("Native", "原生") };
        const res = try w.segmentedControl(c, w.childId(key, 44), rect(row.x, row.y, @min(row.w, 360), 30), &labels, @backingInt(current));
        if (res.changed) {
            mode = @fromBackingInt(@intCast(res.index));
            s.provider_draft_image_compat = mode;
            c.requestFrame();
        }
    }
    return mode.wire();
}

fn readDraftConfig(s: *m.SettingsState, c: *w.UiContext, prov: Provider) !pcol.ProviderConfig {
    var cfg = prov.config;
    const key = prov.key;
    const protocols = [_]m.Str{ "openai-responses", "openai-completions", "anthropic-messages", "google-generative-ai", "multi", "magpie", cfg.api };
    const name_ed = try s.editor(w.childId(key, 6), cfg.name, false);
    const proto_ed = try s.editor(w.childId(key, 7), m.fallback(cfg.api, protocols[0]), false);
    const url_ed = try s.editor(w.childId(key, 1), cfg.base_url, false);
    const key_ed = try s.editor(w.childId(key, 2), cfg.api_key, false);
    cfg.name = name_ed.text();
    cfg.api = proto_ed.text();
    cfg.base_url = url_ed.text();
    cfg.api_key = key_ed.text();
    if (s.provider_draft_enabled_key == key) cfg.enabled = s.provider_draft_enabled orelse cfg.enabled;
    if (s.provider_draft_image_compat_key == key) if (s.provider_draft_image_compat) |mode| {
        cfg.codex_tool_image_compat = mode.wire();
    };
    if (s.provider_draft_agents_key == key) cfg.agents = try agentsFromMask(c, s.provider_draft_agents);
    if (s.provider_models_key == key and s.provider_models_draft.items.len > 0) cfg.models = s.provider_models_draft.items;
    return cfg;
}

fn selectProtocol(proto: *m.Editor, url: *m.Editor, api: m.Str) !void {
    const current = std.mem.trimEnd(u8, url.text(), "/");
    const go = "https://opencode.ai/inference/go";
    if (m.equal(current, go) or m.equal(current, go ++ "/openai/v1") or m.equal(current, go ++ "/anthropic") or m.equal(current, go ++ "/google/v1beta")) {
        if (m.equal(api, "multi")) try url.setText(go) else if (m.equal(api, "anthropic-messages")) try url.setText(go ++ "/anthropic") else if (m.equal(api, "google-generative-ai")) try url.setText(go ++ "/google/v1beta") else if (m.equal(api, "openai-responses") or m.equal(api, "openai-completions")) try url.setText(go ++ "/openai/v1");
    } else if (m.equal(current, "https://api.deepseek.com/v1") or m.equal(current, "https://api.deepseek.com/anthropic")) {
        if (m.equal(api, "anthropic-messages")) try url.setText("https://api.deepseek.com/anthropic") else if (m.equal(api, "multi") or m.equal(api, "openai-completions")) try url.setText("https://api.deepseek.com/v1");
    }
    try proto.setText(api);
}

fn editor(p: *l.Pane, prov: Provider) !pcol.ProviderConfig {
    const f = p.f;
    const c = f.c;
    const s = f.s;
    var cfg = prov.config;
    const key = prov.key;

    try p.beginSection();

    // Top row of Config Card: Title + Enabled toggle (or Wizard 3-step indicator)
    if (prov.creating) {
        const steps = [_]m.Str{ s.local("Choose provider", "选择供应商"), s.local("Connect & test", "连接与测试"), s.local("Choose models", "选择模型") };
        const row = p.spacedRow(26, 12);
        var x = row.x;
        for (steps, 0..) |label, i| {
            const width = @min((row.w - 32) / 3, (try textWidth(c, label, 12, .medium)) + 24);
            const tile = rect(x, row.y, width, 26);
            const done = i < s.provider_wizard_step;
            const ink = if (done) c.palette.success else if (i == s.provider_wizard_step) c.palette.accent else c.palette.text_muted;
            try c.border(tile, 13, alpha(ink, 0.10), alpha(ink, 0.27), 1);
            if (done) try c.icon(.check, rect(tile.x + 5, tile.y + 7.5, 11, 11), ink);
            try c.labelWeight(tile.inset(.{ .left = if (done) 10 else 0 }), label, 12, .medium, ink, true);
            if ((try c.control(w.childId(w.childId(key, 30), i), tile, true)).clicked) s.provider_wizard_step = @intCast(i);
            x = tile.right();
            if (i + 1 < steps.len) {
                try c.icon(.chevron_right, rect(x + 2, row.y + 7, 12, 12), c.palette.text_subtle);
                x += 16;
            }
        }
    }

    if (s.provider_draft_enabled_key != key) {
        s.provider_draft_enabled_key = key;
        s.provider_draft_enabled = cfg.enabled;
    }
    const enabled_val = s.provider_draft_enabled orelse cfg.enabled;
    if (!prov.creating) {
        const head_r = p.spacedRow(26, 8);
        if (!head_r.intersect(p.view).isEmpty()) {
            try c.labelWeight(rect(head_r.x, head_r.y, @max(40, head_r.w - 130), head_r.h), s.local("Connection & protocol", "连接与协议配置"), 13, .semibold, c.palette.text, false);
            const en_lbl = s.local("Enabled", "启用");
            const ew = try textWidth(c, en_lbl, 12, .medium);
            try c.label(rect(head_r.right() - 50 - ew, head_r.y, ew, head_r.h), en_lbl, 12, c.palette.text_muted, false);
            if (try p.toggleAt(w.childId(key, 31), rect(head_r.right() - 44, head_r.y, 44, 24), enabled_val)) |v| {
                s.provider_draft_enabled = v;
                c.requestFrame();
            }
        }
    }
    cfg.enabled = s.provider_draft_enabled orelse cfg.enabled;

    const protocols = [_]m.Str{ "openai-responses", "openai-completions", "anthropic-messages", "google-generative-ai", "multi", "magpie", cfg.api };
    const protocol_count: usize = if (cfg.api.len > 0 and l.selected(&protocols, cfg.api) == 6) 7 else 6;
    const choices = protocols[0..protocol_count];
    // A new provider's current values come from these editors. Keep their
    // binding source stable until a saved provider arrives from the daemon.
    const source: pcol.ProviderConfig = if (prov.creating) .{} else prov.config;
    const name_ed = try s.editor(w.childId(key, 6), source.name, false);
    const proto_ed = try s.editor(w.childId(key, 7), m.fallback(source.api, protocols[0]), false);
    const url_ed = try s.editor(w.childId(key, 1), source.base_url, false);

    if (!prov.creating or s.provider_wizard_step <= 1) {
        if (p.body.w >= 460) {
            // Compact 2-column form layout (saves vertical height so Model Cards remain visible immediately)
            const gap: f32 = 12;
            const col_w = (p.body.w - gap) / 2;

            const lbl1 = p.spacedRow(16, 4);
            if (!lbl1.intersect(p.view).isEmpty()) {
                try c.labelWeight(rect(lbl1.x, lbl1.y, col_w, 16), s.local("Name", "名称"), 11.5, .medium, c.palette.text_muted, false);
                try c.labelWeight(rect(lbl1.x + col_w + gap, lbl1.y, col_w, 16), s.local("Protocol", "协议"), 11.5, .medium, c.palette.text_muted, false);
            }
            const row1 = p.spacedRow(32, 8);
            if (!row1.intersect(p.view).isEmpty()) {
                _ = try w.textInput(c, w.childId(key, 6), rect(row1.x, row1.y, col_w, 32), name_ed, .{ .placeholder = s.local("Provider name", "供应商名称"), .font = .{ .px = 12.5 } });
                if (try l.choice(f, w.childId(key, 7), rect(row1.x + col_w + gap, row1.y, col_w, 32), choices, l.selected(choices, proto_ed.text()))) |i|
                    try selectProtocol(proto_ed, url_ed, choices[i]);
            }

            const lbl2 = p.spacedRow(16, 4);
            if (!lbl2.intersect(p.view).isEmpty()) {
                try c.labelWeight(rect(lbl2.x, lbl2.y, col_w, 16), s.tr(.base_url), 11.5, .medium, c.palette.text_muted, false);
                try c.labelWeight(rect(lbl2.x + col_w + gap, lbl2.y, col_w, 16), s.tr(.api_key), 11.5, .medium, c.palette.text_muted, false);
            }
            const row2 = p.spacedRow(32, 8);
            if (!row2.intersect(p.view).isEmpty()) {
                _ = try w.textInput(c, w.childId(key, 1), rect(row2.x, row2.y, col_w, 32), url_ed, .{ .placeholder = "https://…", .font = .{ .px = 12.5, .mono = true } });
                cfg.api_key = try password(f, w.childId(key, 2), rect(row2.x + col_w + gap, row2.y, col_w, 32), cfg.api_key);
            } else {
                cfg.api_key = (try s.editor(w.childId(key, 2), cfg.api_key, false)).text();
            }
        } else {
            // Narrow single-column stacked layout
            const nr = try p.flatRow(s.local("Name", "名称"), "", 216, 30, true);
            if (!nr.intersect(p.view).isEmpty()) _ = try w.textInput(c, w.childId(key, 6), nr, name_ed, .{ .placeholder = s.local("Provider name", "供应商名称"), .font = .{ .px = 12.5 } });
            if (try l.choice(f, w.childId(key, 7), try p.flatRow(s.local("Protocol", "协议"), "", 216, 30, true), choices, l.selected(choices, proto_ed.text()))) |i| try selectProtocol(proto_ed, url_ed, choices[i]);
            const ur = try p.flatRow(s.tr(.base_url), "", 216, 30, true);
            if (!ur.intersect(p.view).isEmpty()) _ = try w.textInput(c, w.childId(key, 1), ur, url_ed, .{ .placeholder = "https://…", .font = .{ .px = 12.5, .mono = true } });
            cfg.api_key = try password(f, w.childId(key, 2), try p.flatRow(s.tr(.api_key), "", 216, 30, false), cfg.api_key);
        }
    } else {
        cfg.api_key = (try s.editor(w.childId(key, 2), cfg.api_key, false)).text();
    }
    cfg.name = name_ed.text();
    cfg.api = proto_ed.text();
    cfg.base_url = url_ed.text();

    // Provider OAuth + Headers + Agent Bindings
    if (!prov.creating or s.provider_wizard_step == 1) {
        try providerOAuthSection(p, prov, cfg.base_url);
        cfg.headers = try headersEditor(p, key, cfg.headers);
        cfg.agents = try agentBindingsRow(p, key, cfg);
        if (showsCodexToolImageCompat(cfg)) cfg.codex_tool_image_compat = try toolImageCompatRow(p, key, cfg);
    } else {
        cfg.agents = try agentsFromMask(c, if (s.provider_draft_agents_key == key) s.provider_draft_agents else maskFromAgents(cfg.agents orelse &.{}, cfg.api));
    }

    // Custom Models CRUD on Wizard Step 2
    if (prov.creating and s.provider_wizard_step == 2) {
        try customModelCrudSection(p, prov, &cfg);
    } else if (s.provider_models_key == key and s.provider_models_draft.items.len > 0) {
        cfg.models = s.provider_models_draft.items;
    }

    // Wizard navigation + Save / Delete row
    // On a desktop-size pane, the last wizard step pins Back and Save to the bottom
    // edge, so they stay in view while the model list scrolls. Narrow panes keep
    // the row inline.
    const pin_footer = prov.creating and s.provider_wizard_step == 2 and p.view.h >= 420 and p.view.w >= 560;
    const action_r = if (pin_footer) blk: {
        const footer_h: f32 = 44;
        _ = p.spacedRow(footer_h, 0);
        const bar = rect(p.view.x, p.view.bottom() - footer_h, p.view.w, footer_h);
        try c.box(bar, 0, c.palette.surface);
        try c.box(rect(bar.x, bar.y, bar.w, 1), 0, c.palette.border_subtle);
        break :blk rect(p.body.x, bar.y + 8, p.body.w, 28);
    } else p.spacedRow(30, 2);
    if (!action_r.intersect(p.view).isEmpty()) {
        if (prov.creating) {
            if (s.provider_wizard_step > 0 and try l.glassButton(c, w.childId(key, 32), rect(action_r.x, action_r.y, 82, 28), s.local("Back", "上一步"), .arrow_left, true)) {
                s.provider_wizard_step -= 1;
                c.requestFrame();
            }
            if (s.provider_wizard_step < 2 and try l.glassButton(c, w.childId(key, 33), rect(action_r.x + (if (s.provider_wizard_step > 0) @as(f32, 88) else 0), action_r.y, 86, 28), s.local("Next", "下一步"), .arrow_right, true)) {
                s.provider_wizard_step += 1;
                c.requestFrame();
            }
            const save_lbl = s.tr(.save);
            const save_w = @min(action_r.w, try l.buttonWidth(c, save_lbl, .save));
            if (try l.accentButton(c, w.childId(key, 5), rect(action_r.right() - save_w, action_r.y, save_w, 28), save_lbl, .save, true)) {
                try f.emit(.{ .provider_save = cfg });
                s.provider = providerId(cfg.id, false);
            }
        } else {
            const del_lbl = s.tr(.delete);
            const dw = try l.buttonWidth(c, del_lbl, .trash);
            if (try l.dangerGlassButton(c, w.childId(key, 8), rect(action_r.x, action_r.y, @min(dw, action_r.w), 28), del_lbl, .trash, true)) try f.emit(.{ .provider_delete = cfg.id });
        }
    }
    try p.endSection();
    if (prov.creating and s.provider_wizard_step == 0) {
        try presetCatalog(p, key);
        try p.endSection();
    }
    return cfg;
}

pub const effortLabel = @import("thinking_level.zig").label;

fn context(f: *m.Frame, tokens: i64) !m.Str {
    if (tokens <= 0) return "";
    if (@rem(tokens, 1_000_000) == 0) return f.fmt("{d}M", .{@divTrunc(tokens, 1_000_000)});
    if (tokens >= 1_000_000) return f.fmt("{d:.1}M", .{@as(f64, @floatFromInt(tokens)) / 1_000_000});
    if (tokens >= 1000) return f.fmt("{d}K", .{@divTrunc(tokens, 1000)});
    return f.fmt("{d}", .{tokens});
}

fn serviceTierSpeed(tiers: ?[]const pcol.ServiceTierOption) struct { fast: bool, ultrafast: bool } {
    var fast = false;
    var ultrafast = false;
    for (tiers orelse &.{}) |t| {
        if (std.ascii.eqlIgnoreCase(t.tier, "ultrafast")) {
            ultrafast = true;
            fast = true;
        } else if (std.ascii.eqlIgnoreCase(t.tier, "fast") or std.ascii.eqlIgnoreCase(t.tier, "priority")) {
            fast = true;
        }
    }
    return .{ .fast = fast, .ultrafast = ultrafast };
}

const Model = struct {
    key: m.Str,
    name: m.Str,
    efforts: []const m.Str,
    effort: m.Str = "",
    tokens: i64,
    max_tokens: i64 = 0,
    default: bool = false,
    reasoning: bool,
    vision: bool,
    tools: bool,
    fast: bool = false,
    ultrafast: bool = false,
    is_group: bool = false,
    enabled: bool = true,
    agents: []const m.Str = &.{},
};

fn fromRuntime(model: pcol.ModelInfo) Model {
    const ctx = model.context_window orelse pcol.ContextWindowInfo{};
    const spd = serviceTierSpeed(model.service_tiers);
    return .{
        .key = model.id,
        .name = model.name,
        .efforts = model.efforts orelse &.{},
        .effort = model.default_effort,
        .tokens = if (ctx.default > 0) ctx.default else ctx.max,
        .max_tokens = model.max_tokens,
        .reasoning = model.reasoning orelse (if (model.efforts) |list| list.len > 0 else false),
        .vision = model.input_images orelse false,
        .tools = model.tool_calling orelse false,
        .fast = spd.fast,
        .ultrafast = spd.ultrafast,
        .default = model.is_default,
    };
}

fn fromProvider(model: pcol.CustomModelEntry) Model {
    const spd = serviceTierSpeed(model.service_tiers);
    return .{
        .key = model.id,
        .name = model.name,
        .efforts = model.efforts orelse &.{},
        .tokens = model.context_window,
        .max_tokens = model.max_tokens,
        .reasoning = model.reasoning or (if (model.efforts) |list| list.len > 0 else false),
        .vision = model.input_images,
        .tools = model.tool_calling orelse false,
        .fast = spd.fast,
        .ultrafast = spd.ultrafast,
        .is_group = model.is_group,
        .enabled = model.enabled,
        .agents = model.agents orelse &.{},
    };
}

fn routedModel(data: *m.SettingsData, provider: m.Str, model: m.Str, runtime: m.Str) ?m.Str {
    const rt = g.runtime(data, runtime) orelse return null;
    for (rt.Models orelse &.{}) |entry| {
        if (m.equal(entry.custom_provider_id, provider) and (m.equal(entry.resolved_id, model) or m.equal(entry.id, model))) return entry.id;
    }
    return null;
}

fn hasAgent(agents: []const m.Str, rid: m.Str) bool {
    for (agents) |raw| if (m.equal(pcol.canonicalRuntimeId(raw), rid)) return true;
    return false;
}

fn protocolRuntimes(api: m.Str) []const m.Str {
    if (m.equal(api, "openai-responses") or m.equal(api, "openai-completions")) return &.{ "codex", "dim", "pi", "opencode" };
    if (m.equal(api, "anthropic-messages")) return &.{ "claude", "dim", "pi", "opencode" };
    if (m.equal(api, "google-generative-ai") or m.equal(api, "google")) return &.{ "dim", "pi", "opencode" };
    if (m.equal(api, "multi") or m.equal(api, "magpie")) return &.{ "codex", "claude", "dim", "pi", "opencode" };
    return &.{};
}

const RuntimeChoices = struct {
    ids: [g.runtime_ids.len]m.Str = undefined,
    labels: [g.runtime_ids.len]m.Str = undefined,
    count: usize = 0,
};

fn collectProviderRuntimes(s: *const m.SettingsState, prov: Provider) RuntimeChoices {
    var out = RuntimeChoices{};
    for (g.runtime_ids, g.runtime_names) |rid, label| {
        const advertised = if (g.runtime(&s.data, rid)) |rt| for (rt.Models orelse &.{}) |entry| {
            if (m.equal(entry.custom_provider_id, prov.config.id)) break true;
        } else false else false;
        const assigned = for (prov.config.models orelse &.{}) |model| {
            if (hasAgent(model.agents orelse &.{}, rid)) break true;
        } else false;
        if (!advertised and !assigned and !hasAgent(prov.config.agents orelse &.{}, rid)) continue;
        out.ids[out.count] = rid;
        out.labels[out.count] = label;
        out.count += 1;
    }
    if (out.count == 0) {
        const compatible = protocolRuntimes(prov.config.api);
        for (g.runtime_ids, g.runtime_names) |rid, label| {
            if (!hasAgent(compatible, rid)) continue;
            out.ids[out.count] = rid;
            out.labels[out.count] = label;
            out.count += 1;
        }
    }
    return out;
}

fn configuredProvider(data: *const m.SettingsData, key: m.Str) bool {
    for (data.settings.model_providers orelse &.{}) |provider|
        if (std.ascii.eqlIgnoreCase(provider.id, key)) return true;
    return false;
}

fn saveDefault(f: *m.Frame, pick: m.ModelChoice) !void {
    if (configuredProvider(&f.s.data, pick.provider))
        return f.emit(.{ .runtime_set_default = .{ .runtime = pick.provider, .model = pick.model, .effort = pick.effort } });
    return f.emit(.{ .select_model_default = pick });
}

fn resolveCardAgents(_: *const m.SettingsState, prov: Provider, model: Model, buf: *[g.runtime_ids.len]m.Str) []const m.Str {
    var n: usize = 0;
    if (prov.builtin) {
        buf[n] = prov.config.id;
        n += 1;
        return buf[0..n];
    }
    const src = if (model.agents.len > 0)
        model.agents
    else if (prov.config.agents) |a|
        (if (a.len > 0) a else protocolRuntimes(prov.config.api))
    else
        protocolRuntimes(prov.config.api);
    for (src) |raw| {
        const cid = pcol.canonicalRuntimeId(raw);
        if (cid.len == 0 or n >= buf.len) continue;
        const dup = for (buf[0..n]) |ex| {
            if (m.equal(ex, cid)) break true;
        } else false;
        if (!dup) {
            buf[n] = cid;
            n += 1;
        }
    }
    return buf[0..n];
}

const CardModelItem = struct {
    model: Model,
    mid: u64,
    qualified: m.Str,
    available: bool,
    selected: bool,
    effort: m.Str,
    pick: m.ModelChoice,
    fav: bool,
};

fn paintModelCard(p: *l.Pane, prov: Provider, target: m.Str, item: CardModelItem, card_r: w.Rect) !void {
    const f = p.f;
    const c = f.c;
    const s = f.s;
    const pal = c.palette;
    const model = item.model;
    const mid = item.mid;

    if (card_r.intersect(p.view).isEmpty()) return;

    // 1. Register main card hit target FIRST, then top-right / middle-right child controls ON TOP.
    const card_in = try c.control(mid, card_r, item.available);

    const pad_x: f32 = 12;
    const inner_x = card_r.x + pad_x;
    const inner_right = card_r.right() - pad_x;

    // Top-right favorite star button (always registered at childId(mid, 0) for toggle_favorite_model!)
    const star_r = rect(inner_right - 20, card_r.y + 11, 20, 20);
    const star_in = try c.control(w.childId(mid, 0), star_r, true);

    // Middle-right compact effort selector pill (childId(mid, 1)) when selected & model supports efforts
    const show_effort_pill = item.selected and item.available and model.efforts.len > 0;
    const effort_txt = if (show_effort_pill) effortLabel(s, item.effort) else "";
    var effort_r = w.Rect{};
    var effort_in = w.Interaction{};
    if (show_effort_pill and effort_txt.len > 0) {
        const ew = @min(110, (try textWidth(c, effort_txt, 11.5, .medium)) + 16);
        effort_r = rect(inner_right - ew, card_r.y + 50, ew, 22);
        effort_in = try c.control(w.childId(mid, 1), effort_r, true);
    }

    const hovered = card_in.hovered or star_in.hovered or effort_in.hovered;

    // 2. Card surface (crisp floating glass card; refined teal/accent border when selected)
    if (item.selected) {
        var shadow = c.pixels(card_r);
        shadow[1] += 3 * c.scale;
        try c.scene.shadow(shadow, 12 * c.scale, alpha(pal.accent, 0.14), 6 * c.scale, c.pixels(card_r), false);
        try c.border(card_r, 12, alpha(pal.accent_surface, 0.55), alpha(pal.accent, 0.65), 1.5);
    } else if (hovered) {
        var shadow = c.pixels(card_r);
        shadow[1] += 2 * c.scale;
        try c.scene.shadow(shadow, 12 * c.scale, alpha(ui.theme.hex(0x121c2a), if (pal.dark) 0.28 else 0.06), 7 * c.scale, c.pixels(card_r), false);
        const fill = if (pal.dark) alpha(pal.surface_raised, 0.72) else alpha(white, 0.94);
        try c.border(card_r, 12, fill, pal.border_strong, 1 / c.scale);
    } else {
        try l.glassCard(c, card_r);
    }
    if (card_in.focused and c.focus_visible) try c.border(card_r, 12, @splat(0), pal.focus, 1.5 / c.scale);

    // 3. Top Header Row: 28x28 brand icon tile + 13.5px semibold Title + 11px mono ID + [Default] + Star
    const icon_r = rect(inner_x, card_r.y + 12, 28, 28);
    const tile_fill = if (pal.dark) alpha(white, 0.06) else alpha(pal.surface, 0.78);
    try c.border(icon_r, 8, tile_fill, pal.border_subtle, 1 / c.scale);
    const brand_slug = rich.ai_logo.catalogModelBrandSlug(m.fallback(prov.config.id, target), item.qualified, model.name);
    try c.brandSlug(brand_slug, l.centered(icon_r, 15.5, 15.5), null);

    // Top-right badges (laid out right-to-left)
    var top_right_x = star_r.x - 4;
    if (item.fav or hovered or star_in.hovered or star_in.focused) {
        if (star_in.hovered or star_in.pressed) try c.box(star_r, 6, ui.glass.glassHoverBg(pal));
        try c.icon(
            if (item.fav) .star_filled else .star,
            rect(star_r.x + 3.5, star_r.y + 3.5, 13, 13),
            if (item.fav) pal.accent2 else alpha(pal.icon_muted, if (star_in.hovered) 0.95 else 0.65),
        );
    }
    if (item.selected) {
        const def_lbl = s.local("Default", "默认");
        const dw = (try textWidth(c, def_lbl, 10.5, .medium)) + 12;
        if (top_right_x - dw > icon_r.right() + 40) {
            _ = try quietBadge(c, top_right_x - dw, card_r.y + 12, def_lbl, true);
            top_right_x -= dw + 6;
        }
    }

    const title_x = icon_r.right() + 10;
    const title_w = @max(10, top_right_x - title_x);
    const title_color = if (!model.enabled) pal.text_subtle else pal.text;
    try c.labelWeight(rect(title_x, card_r.y + 10, title_w, 18), m.fallback(model.name, model.key), 13.5, .semibold, title_color, false);
    try c.labelStyled(rect(title_x, card_r.y + 27, @max(10, inner_right - title_x - 22), 15), model.key, .{
        .px = 11,
        .mono = true,
        .color = pal.text_subtle,
    });

    // 4. Middle Row (y + 49): Compact 24x24 semantic capability icon tiles + right-aligned Effort pill if active
    var cx = inner_x;
    const cy = card_r.y + 49;
    if (model.is_group) {
        try capIconTile(c, rect(cx, cy, 24, 24), .shuffle, .info);
        cx += 29;
    }
    if (model.reasoning) {
        try capIconTile(c, rect(cx, cy, 24, 24), .brain, .primary);
        cx += 29;
    }
    if (model.vision) {
        try capIconTile(c, rect(cx, cy, 24, 24), .eye, .accent);
        cx += 29;
    }
    if (model.tools) {
        try capIconTile(c, rect(cx, cy, 24, 24), .wrench, .success);
        cx += 29;
    }
    if (model.ultrafast) {
        try capIconTile(c, rect(cx, cy, 24, 24), .rocket, .warning);
        cx += 29;
    } else if (model.fast) {
        try capIconTile(c, rect(cx, cy, 24, 24), .zap, .warning);
        cx += 29;
    }

    if (!effort_r.isEmpty()) {
        const ef_fill = if (effort_in.hovered) pal.accent_surface else pal.surface;
        const ef_edge = if (effort_in.hovered) alpha(pal.accent, 0.36) else pal.border_subtle;
        try c.border(effort_r, 6, ef_fill, ef_edge, 1 / c.scale);
        try c.labelWeight(effort_r, effort_txt, 11.5, .medium, if (effort_in.hovered) pal.accent else pal.text, true);
    }

    // 5. Bottom Footer Row (separated by 1px subtle hairline at y + 78)
    const div_y = card_r.y + 78;
    try c.box(rect(inner_x, div_y, inner_right - inner_x, 1 / c.scale), 0, pal.border_subtle);

    const foot_y = card_r.y + 83;

    // Measure right-side token specs first so left-side agent chips never collide
    const ctx_str = try context(f, model.tokens);
    const max_str = try context(f, model.max_tokens);
    const ctx_tw = if (ctx_str.len > 0) try textWidth(c, ctx_str, 10.5, .medium) else 0;
    const max_tw = if (max_str.len > 0) try textWidth(c, max_str, 10.5, .medium) else 0;
    var specs_w: f32 = 0;
    if (ctx_str.len > 0) specs_w += 11 + 3 + ctx_tw;
    if (max_str.len > 0) specs_w += (if (specs_w > 0) @as(f32, 7) else 0) + 11 + 2 + max_tw;

    var sx = inner_right - specs_w;
    if (ctx_str.len > 0) {
        try c.icon(.database, rect(sx, foot_y + 4.5, 10.5, 10.5), pal.text_subtle);
        sx += 14;
        try c.labelWeight(rect(sx, foot_y, ctx_tw + 2, 20), ctx_str, 10.5, .medium, pal.text_muted, false);
        sx += ctx_tw + 7;
    }
    if (max_str.len > 0) {
        try c.icon(.arrow_up, rect(sx, foot_y + 4.5, 10.5, 10.5), pal.text_subtle);
        sx += 13;
        try c.labelWeight(rect(sx, foot_y, max_tw + 2, 20), max_str, 10.5, .medium, pal.text_muted, false);
    }

    // Left-side bound Agent mini-chips with "+N" overflow pill when space is tight
    var agent_buf: [g.runtime_ids.len]m.Str = undefined;
    const card_agents = resolveCardAgents(s, prov, model, &agent_buf);
    var ax = inner_x;
    const agent_limit = inner_right - specs_w - (if (specs_w > 0) @as(f32, 8) else 0);
    var shown_agents: usize = 0;
    for (card_agents, 0..) |rid, idx| {
        const remaining_after = card_agents.len - idx - 1;
        const reserve: f32 = if (remaining_after > 0) 32 else 0;
        const avail = agent_limit - ax - reserve;
        if (avail < 36) break;
        const cw = try agentMiniChip(c, ax, foot_y, avail, rid);
        if (cw <= 0) break;
        ax += cw + 4;
        shown_agents += 1;
    }
    if (shown_agents < card_agents.len) {
        const more = try f.fmt("+{d}", .{card_agents.len - shown_agents});
        const mw = @min(@max(0, agent_limit - ax), 12 + try textWidth(c, more, 10.5, .medium));
        if (mw >= 22) {
            const fill = if (pal.dark) alpha(white, 0.055) else alpha(white, 0.78);
            try c.border(rect(ax, foot_y, mw, 20), 5.5, fill, pal.border_subtle, 1 / c.scale);
            try c.labelWeight(rect(ax, foot_y, mw, 20), more, 10.5, .medium, pal.text_subtle, true);
        }
    }

    // 6. Interactions
    if (card_in.clicked and item.available) {
        try saveDefault(f, item.pick);
        c.requestFrame();
    }
    if (star_in.clicked) {
        try f.emit(.{ .toggle_favorite_model = if (item.available) item.pick else .{ .provider = prov.config.id, .model = model.key } });
        c.requestFrame();
    }
    const menu_key = w.childId(mid, 2);
    if (effort_in.clicked and item.available and model.efforts.len > 0) {
        s.menu = menu_key;
        c.requestFrame();
    }
    if (s.menu == menu_key and model.efforts.len > 0) {
        const labels = try c.temp().alloc(m.Str, model.efforts.len);
        for (model.efforts, labels) |value, *label| label.* = effortLabel(s, value);
        var open = true;
        const anchor = if (!effort_r.isEmpty()) effort_r else rect(inner_right - 90, card_r.y + 50, 90, 22);
        const res = try w.contextMenu(c, menu_key, anchor, labels, l.selected(model.efforts, item.effort), &open);
        if (!open) s.menu = null;
        if (res.changed) {
            var updated = item.pick;
            updated.effort = model.efforts[res.index];
            try saveDefault(f, updated);
            c.requestFrame();
        }
    }
}

fn catalog(p: *l.Pane, prov: Provider, draft_cfg: *pcol.ProviderConfig, fill_height: bool) !void {
    const f = p.f;
    const s = f.s;
    const c = f.c;
    const pal = c.palette;

    // Resolve target runtime for default model routing
    const rt_choices = if (prov.builtin) RuntimeChoices{} else collectProviderRuntimes(s, prov);
    var target: m.Str = if (prov.builtin) prov.config.id else "";
    var rt_index: usize = 0;
    var rt_ed: ?*m.Editor = null;
    if (!prov.builtin and rt_choices.count > 0) {
        const ed = try s.editor(w.childId(prov.key, 11), rt_choices.ids[l.selected(rt_choices.ids[0..rt_choices.count], s.prefs.LastRuntime)], false);
        rt_ed = ed;
        rt_index = l.selected(rt_choices.ids[0..rt_choices.count], ed.text());
        target = rt_choices.ids[rt_index];
    }

    const query = try s.editor(id("model.search"), "", false);

    // 1. Model List Header Row: Left = "模型列表 (N)" (+ inline runtime selector for custom), Right = Compact Search Box
    // Process search input & capability filter chips BEFORE filtering `visible` so both the list and count update in 0 frames.
    const hdr_row = p.spacedRow(30, 8);
    const hdr_visible = !hdr_row.intersect(p.view).isEmpty();
    const search_w = @min(210, @max(120, hdr_row.w * 0.42));
    const search_r = rect(hdr_row.right() - search_w, hdr_row.y + 1, search_w, 28);
    if (hdr_visible) {
        _ = try glassSearchInput(c, id("model.search"), search_r, query, s.local("Search models…", "搜索模型..."));
    }

    // 2. Capability Filter Chips Row (6 icon+label compact pills matching Screenshot 3)
    const CapFilter = struct { label: m.Str, icon: ?w.IconId };
    const filters = [_]CapFilter{
        .{ .label = s.local("All capabilities", "全部能力"), .icon = null },
        .{ .label = s.local("Reasoning", "深度思考"), .icon = .brain },
        .{ .label = s.local("Vision", "视觉"), .icon = .eye },
        .{ .label = s.local("Tool calling", "工具调用"), .icon = .wrench },
        .{ .label = s.local("Long context", "长上下文"), .icon = .layers },
        .{ .label = s.local("Fast speed", "极速"), .icon = .zap },
    };
    var filter_row = p.spacedRow(26, 10);
    var fx = filter_row.x;
    var chip_rects: [filters.len]?w.Rect = @splat(null);
    var chip_inputs: [filters.len]w.Interaction = @splat(.{});
    for (filters, 0..) |flt, i| {
        const tw = try textWidth(c, flt.label, 11.5, .medium);
        const iw: f32 = if (flt.icon != null) 16 else 0;
        const cw = @min(filter_row.w, tw + iw + 18);
        if (fx > filter_row.x and fx + cw > filter_row.right()) {
            filter_row = p.spacedRow(26, 8);
            fx = filter_row.x;
        }
        const chip = rect(fx, filter_row.y, cw, 26);
        fx += cw + 6;
        if (chip.intersect(p.view).isEmpty()) continue;
        chip_rects[i] = chip;
        chip_inputs[i] = try c.control(w.childId(id("models.capability"), i), chip, true);
        if (chip_inputs[i].clicked) {
            s.capability_filter = if (i != 0 and s.capability_filter == i) 0 else i;
            c.requestFrame();
        }
    }
    for (filters, 0..) |_, i| {
        const chip = chip_rects[i] orelse continue;
        if (s.capability_filter == i) continue;
        if (chip_inputs[i].hovered) {
            try l.hoverGlass(c, chip, 8);
        } else {
            const bg = if (pal.dark) alpha(white, 0.05) else alpha(white, 0.72);
            try c.border(chip, 8, bg, pal.border_subtle, 1 / c.scale);
        }
    }
    if (chip_rects[@min(s.capability_filter, filters.len - 1)]) |sel_chip| {
        var pill = try c.elasticPillFor(id("models.capability.pill"), s.capability_filter, rect(sel_chip.x - p.body.x, sel_chip.y - p.start, sel_chip.w, sel_chip.h), true, 0.08, c.focus_visible);
        pill.x += p.body.x;
        pill.y += p.start;
        if (!pill.intersect(p.view).isEmpty()) try ui.glass.paintLiquidActivePill(c, pill, 8, 1);
    }
    for (filters, 0..) |flt, i| {
        const chip = chip_rects[i] orelse continue;
        const input = chip_inputs[i];
        const active = s.capability_filter == i;
        if (input.focused and c.focus_visible) try c.border(chip, 8, @splat(0), pal.focus, 1 / c.scale);
        const ink = if (active) pal.accent else if (input.hovered) pal.text else pal.text_muted;
        if (flt.icon) |ic| {
            try c.icon(ic, rect(chip.x + 8, chip.y + (chip.h - 12) / 2, 12, 12), ink);
            try c.labelWeight(rect(chip.x + 24, chip.y, @max(0, chip.w - 30), chip.h), flt.label, 11.5, .medium, ink, false);
        } else {
            try c.labelWeight(chip, flt.label, 11.5, .medium, ink, true);
        }
    }

    // Gather & filter visible models using the updated search query and capability filter
    const runtimes = if (prov.runtime) |rt| rt.Models orelse &.{} else &.{};
    const models = prov.config.models orelse &.{};
    const total_count = if (prov.builtin) runtimes.len else models.len;
    const cfg = if (s.data.settings.runtimes) |map| map.map.get(target) orelse pcol.RuntimeConfig{} else pcol.RuntimeConfig{};
    const chosen = s.data.selected_model;
    const legacy_custom = configuredProvider(&s.data, chosen.provider);
    const last_runtime = if (legacy_custom) s.prefs.LastRuntime else m.fallback(chosen.provider, s.prefs.LastRuntime);
    const same_runtime = target.len > 0 and m.equal(pcol.canonicalRuntimeId(last_runtime), target);
    const prefer_last = same_runtime and chosen.model.len > 0 and (!configuredProvider(&s.data, target) or cfg.model.len == 0);

    var visible: std.ArrayList(CardModelItem) = .empty;
    for (0..total_count) |i| {
        const model = if (prov.builtin) fromRuntime(runtimes[i]) else fromProvider(models[i]);
        if (!matches(model.name, query.text()) and !matches(model.key, query.text())) continue;
        const include = switch (s.capability_filter) {
            1 => model.reasoning,
            2 => model.vision,
            3 => model.tools,
            4 => model.tokens >= 200_000,
            5 => model.fast or model.ultrafast,
            else => true,
        };
        if (!include) continue;
        const mid = modelId(prov.key, model.key);
        const qualified = if (prov.builtin)
            model.key
        else
            routedModel(&s.data, prov.config.id, model.key, target) orelse try f.fmt("{s}/{s}", .{ prov.config.id, model.key });
        const available = target.len > 0 and (model.agents.len == 0 or hasAgent(model.agents, target));
        const legacy_match = !prov.builtin and m.equal(chosen.provider, prov.config.id) and m.equal(chosen.model, model.key);
        const selected = if (prefer_last)
            m.equal(chosen.model, qualified) or legacy_match
        else if (cfg.model.len > 0)
            m.equal(cfg.model, qualified)
        else
            model.default;
        const saved_effort = if (selected) (if (prefer_last) chosen.effort else cfg.effort) else "";
        const preferred = m.fallback(saved_effort, model.effort);
        const use_default = selected and (prefer_last or cfg.model.len > 0) and saved_effort.len == 0;
        const effort = if (!use_default and model.efforts.len > 0) model.efforts[l.selected(model.efforts, preferred)] else "";
        var fav = false;
        for (s.data.favorites) |v| {
            if ((m.equal(v.provider, target) and m.equal(v.model, qualified)) or (m.equal(v.provider, prov.config.id) and m.equal(v.model, model.key))) {
                fav = true;
                break;
            }
        }
        try visible.append(c.temp(), .{
            .model = model,
            .mid = mid,
            .qualified = qualified,
            .available = available,
            .selected = selected,
            .effort = effort,
            .pick = .{ .provider = target, .model = qualified, .effort = effort },
            .fav = fav,
        });
    }

    // Paint exact "模型列表 (N)" header count (+ inline runtime selector for custom) into `hdr_row`
    if (hdr_visible) {
        const list_hdr = try f.fmt("{s} ({d})", .{ s.local("Models", "模型列表"), visible.items.len });
        const hw = try textWidth(c, list_hdr, 13, .semibold);
        try c.labelWeight(rect(hdr_row.x + 2, hdr_row.y, @min(hw + 6, search_r.x - hdr_row.x - 8), 30), list_hdr, 13, .semibold, pal.text, false);

        if (!prov.builtin and rt_choices.count > 0) {
            const pick_x = hdr_row.x + hw + 14;
            const avail_w = search_r.x - pick_x - 10;
            if (avail_w >= 88) {
                const pick_r = rect(pick_x, hdr_row.y + 2, @min(148, avail_w), 26);
                if (try l.choiceWithIcons(f, w.childId(prov.key, 11), pick_r, rt_choices.labels[0..rt_choices.count], rt_index, .{ .runtimes = rt_choices.ids[0..rt_choices.count] })) |i| {
                    try rt_ed.?.setText(rt_choices.ids[i]);
                    c.requestFrame();
                }
            }
        }
    }

    // 3. 2-Column Model Cards Grid (Responsive: 2 cols >= 460px, 1 col narrower)
    const cols: usize = if (p.body.w >= 460) 2 else 1;
    const col_gap: f32 = 10;
    const card_h: f32 = 108;
    const card_w = if (cols == 2) (p.body.w - col_gap) / 2 else p.body.w;

    var idx: usize = 0;
    var effort_card: ?CardModelItem = null;
    while (idx < visible.items.len) : (idx += cols) {
        const row_r = p.spacedRow(card_h, 10);
        const end = @min(idx + cols, visible.items.len);
        for (idx..end, 0..) |mi, ci| {
            const item = visible.items[mi];
            const card_r = rect(row_r.x + l.num(ci) * (card_w + col_gap), row_r.y, card_w, card_h);
            try paintModelCard(p, prov, target, item, card_r);
            if (item.selected and item.available and item.model.efforts.len > 0) {
                effort_card = item;
            }
        }
    }
    // Render thinking level strip cleanly BELOW the full 2-column model grid so the card grid stays uninterrupted
    if (effort_card) |sel| {
        try p.beginSection();
        const track = m.keyed(m.keyed(id("catalog.effort"), target), sel.qualified);
        if (try @import("thinking_level.zig").control(p, track, sel.model.efforts, sel.effort)) |value| {
            try saveDefault(f, .{ .provider = target, .model = sel.qualified, .effort = value });
        }
        try p.endSection();
    }

    if (visible.items.len == 0) {
        try p.beginSection();
        try p.note(s.tr(.no_models));
        try p.endSection();
    } else if (target.len == 0) {
        try p.note(s.local("No runtime advertises these models yet.", "尚无运行时提供这些模型。"));
    }

    // 4. Custom model CRUD card (for custom providers, tucked cleanly below the grid)
    if (!prov.builtin) {
        try p.section(s.local("Manage custom models", "自定义模型管理"));
        try customModelCrudSection(p, prov, draft_cfg);
        try p.endSection();
    }

    // 5. Gateway & global routing flags card (tucked cleanly below the grid)
    p.y += 4;
    try p.section(s.local("Gateway & routing", "本地网关与跨智能体路由"));
    const magpie_desc = m.fallback(s.data.magpie_status, s.local("Detect a locally running Magpie gateway and import its routes.", "自动检测本地运行的 Magpie 网关并导入路由模型。"));
    const detect_r = try p.flatRow(s.local("Local Magpie gateway", "本地 Magpie 网关"), magpie_desc, 136, 28, true);
    if (!detect_r.intersect(p.view).isEmpty() and try l.settingsGlassButton(c, id("provider.detect_magpie"), detect_r, s.local("Auto-detect", "自动检测"), .radar, true)) {
        try f.emit(.provider_detect_magpie);
    }
    var auto_sync = s.data.settings.auto_sync_local_magpie orelse true;
    const sync_r = try p.flatRow(s.local("Auto-sync Local Magpie", "自动同步本地 Magpie"), s.local("Keep local gateway models synchronized automatically.", "自动保持本地网关模型列表同步。"), 44, 24, false);
    if (try p.toggleAt(id("provider.auto_sync_magpie"), sync_r, auto_sync)) |v| {
        auto_sync = v;
        s.data.settings.auto_sync_local_magpie = v;
        try f.emit(.{ .set_provider_global_flags = .{ .auto_sync_local_magpie = auto_sync, .bridge_codex_to_pi = false } });
    }
    try p.endSection();

    if (fill_height) p.y = @max(p.y, p.start + p.view.h - 42);
    const footer = p.spacedRow(24, 0);
    if (!footer.intersect(p.view).isEmpty()) {
        try w.divider(c, rect(footer.x, footer.y, footer.w, 1 / c.scale), false);
        const count_label = if (visible.items.len == total_count)
            try f.fmt("{d} {s}", .{ total_count, s.local(if (total_count == 1) "model" else "models", "个模型") })
        else
            try f.fmt("{d} / {d} {s}", .{ visible.items.len, total_count, s.local("models", "个模型") });
        try c.labelStyled(footer, count_label, .{ .px = 11, .color = pal.text_muted, .align_x = .right });
    }
}

const HeroActions = struct {
    test_clicked: bool = false,
    fetch_clicked: bool = false,
};

fn paintProviderHero(p: *l.Pane, prov: Provider) !HeroActions {
    const f = p.f;
    const c = f.c;
    const s = f.s;
    const pal = c.palette;
    var out = HeroActions{};

    const rt = prov.runtime orelse pcol.RuntimeInfo{};
    const is_pi = prov.builtin and std.ascii.eqlIgnoreCase(prov.config.id, "pi");
    const acc = rt.Account orelse pcol.AccountInfo{};
    const is_connected = if (is_pi) rt.Available else if (prov.builtin) (runtimeLoggedIn(rt) or rt.Available) else prov.config.enabled;

    const show_custom_actions = !prov.builtin;
    const stack_actions = show_custom_actions and p.body.w < 540;
    const card_h: f32 = if (stack_actions) 98 else 64;
    const card = p.spacedRow(card_h, 12);
    if (card.intersect(p.view).isEmpty()) return out;

    try l.glassCard(c, card);

    const title = if (prov.builtin)
        builtinDisplayName(prov.config.id, prov.config.name)
    else if (prov.creating)
        m.fallback(prov.config.name, s.local("New custom provider", "新自定义供应商"))
    else
        m.fallback(prov.config.name, prov.config.id);

    // Left 36x36 brand icon tile
    const tile_r = rect(card.x + 14, card.y + 14, 36, 36);
    try brandTile(c, prov.config.id, title, tile_r, if (is_connected) .success else .neutral);

    // Right action controls
    var actions_left = card.right() - 14;
    if (show_custom_actions) {
        const test_lbl = s.local("Test", "测试");
        const fetch_lbl = s.local("Fetch", "拉取");
        const cfg_lbl = if (s.provider_config_open) s.local("Hide", "收起") else s.local("Configure", "配置");
        const tw = try l.buttonWidth(c, test_lbl, .wifi);
        const fw = try l.buttonWidth(c, fetch_lbl, .refresh);
        const cw = try l.buttonWidth(c, cfg_lbl, .sliders);
        const ay = if (stack_actions) card.y + 62 else card.y + 19;
        const cfg_r = rect(card.right() - 14 - cw, ay, cw, 26);
        const fetch_r = rect(cfg_r.x - 6 - fw, ay, fw, 26);
        const test_r = rect(fetch_r.x - 6 - tw, ay, tw, 26);

        if (try l.glassButton(c, w.childId(prov.key, 3), test_r, test_lbl, .wifi, true)) out.test_clicked = true;
        if (try l.glassButton(c, w.childId(prov.key, 4), fetch_r, fetch_lbl, .refresh, true)) out.fetch_clicked = true;
        if (try l.glassButton(c, w.childId(prov.key, 12), cfg_r, cfg_lbl, .sliders, !prov.creating)) {
            s.provider_config_open = !s.provider_config_open;
            c.requestFrame();
        }
        if (!stack_actions) actions_left = test_r.x - 10;
    } else {
        // Serene built-in hero matching Screenshot 3: quiet configure icon only reveals on hover
        const cfg_r = rect(card.right() - 40, card.y + 19, 26, 26);
        const cfg_in = try c.control(w.childId(prov.key, 12), cfg_r, true);
        if (cfg_in.hovered or cfg_in.focused) {
            try l.hoverGlass(c, cfg_r, 7);
            try c.icon(.sliders, rect(cfg_r.x + 6, cfg_r.y + 6, 14, 14), pal.accent);
        }
        if (cfg_in.clicked) {
            s.runtime_index = l.selected(&g.runtime_ids, prov.config.id);
            s.show(.agents);
            try f.emit(.{ .select_tab = .agents });
        }
        actions_left = cfg_r.x - 8;
    }

    // Line 1: Bold Provider Name + optional [Pro] plan pill + [• Connected / Enabled] dot pill
    const text_x = tile_r.right() + 12;
    const avail_w = @max(40, actions_left - text_x);
    const name_w = @min(avail_w, try textWidth(c, title, 13.5, .semibold));
    try c.labelWeight(rect(text_x, card.y + 12, name_w + 4, 22), title, 13.5, .semibold, pal.text, false);

    const show_account_identity = prov.builtin and !is_pi;
    var bx = text_x + name_w + 8;
    if (show_account_identity and acc.plan.len > 0 and bx + 42 < actions_left) {
        const pw = try quietBadge(c, bx, card.y + 13.5, acc.plan, true);
        bx += pw + 6;
    }
    const status_lbl = if (is_pi)
        (if (rt.Available) s.local("Ready", "已就绪") else s.local("Not installed", "未安装"))
    else if (prov.builtin)
        (if (is_connected) s.local("Connected", "已连接") else s.local("Not installed", "未安装"))
    else if (prov.creating)
        s.local("Draft", "草稿")
    else if (prov.config.enabled)
        s.local("Enabled", "已启用")
    else
        s.local("Disabled", "已停用");
    if (bx + 68 <= actions_left) {
        const sw = try statusDotPill(c, bx, card.y + 13, status_lbl, is_connected);
        bx += sw + 6;
    }
    if (!prov.builtin and bx + 64 <= actions_left) {
        const proto_lbl = protocolShortLabel(s, prov.config.api);
        if (bx + (try textWidth(c, proto_lbl, 10.5, .medium)) + 14 <= actions_left) {
            _ = try quietBadge(c, bx, card.y + 13.5, proto_lbl, false);
        }
    }

    // Line 2: Subtitle (email for built-in subscription, version for Pi without OAuth info, or base_url for custom provider)
    const sub: m.Str = blk: {
        if (prov.builtin) {
            if (show_account_identity and acc.email.len > 0 and acc.workspace.len > 0 and !std.ascii.eqlIgnoreCase(acc.email, acc.workspace)) {
                break :blk try f.fmt("{s} · {s}", .{ acc.email, acc.workspace });
            }
            if (show_account_identity and acc.email.len > 0) break :blk acc.email;
            if (rt.Version.len > 0) break :blk rt.Version;
            break :blk if (is_pi)
                s.local("Model catalog synced from local Pi CLI.", "模型目录来自本地 Pi CLI。")
            else
                s.local("Manage sign-in and CLI status in Agent Providers.", "可在「Agent 供应商」中管理登录与 CLI 状态。");
        } else {
            break :blk m.fallback(prov.config.base_url, protocolShortLabel(s, prov.config.api));
        }
    };
    const show_copy_url = !prov.builtin and prov.config.base_url.len > 0 and avail_w > 60;
    try c.labelStyled(rect(text_x, card.y + 35, if (show_copy_url) avail_w - 22 else avail_w, 16), sub, .{
        .px = 11.5,
        .mono = !prov.builtin and prov.config.base_url.len > 0,
        .color = pal.text_muted,
    });
    if (show_copy_url) {
        const copy_r = rect(text_x + avail_w - 18, card.y + 34, 18, 18);
        if ((try w.iconButton(c, w.childId(prov.key, 19), copy_r, .copy, .{ .icon_size = 11.5, .tooltip = s.local("Copy base URL", "复制地址") })).clicked) {
            try l.copyText(f, prov.config.base_url);
        }
    }

    return out;
}

fn sameHeaders(a: ?pcol.Map(m.Str), b: ?pcol.Map(m.Str)) bool {
    const left = a orelse pcol.Map(m.Str){};
    const right = b orelse pcol.Map(m.Str){};
    if (left.map.count() != right.map.count()) return false;
    for (left.map.keys(), left.map.values()) |key, value| if (!m.equal(value, right.map.get(key) orelse return false)) return false;
    return true;
}
fn providerFooter(p: *l.Pane, prov: Provider, cfg: pcol.ProviderConfig) !void {
    const f = p.f;
    const s = f.s;
    const key = prov.key;
    const old = prov.config;
    const dirty = !m.equal(old.name, cfg.name) or !m.equal(m.fallback(old.api, "openai-responses"), cfg.api) or !m.equal(old.base_url, cfg.base_url) or !m.equal(old.api_key, cfg.api_key) or old.enabled != cfg.enabled or !sameHeaders(old.headers, cfg.headers) or maskFromAgents(old.agents orelse &.{}, old.api) != maskFromAgents(cfg.agents orelse &.{}, cfg.api) or
        ImageCompat.fromConfig(old.codex_tool_image_compat) != ImageCompat.fromConfig(cfg.codex_tool_image_compat);
    if (!dirty) {
        if (s.saving_provider == key) s.saving_provider = null;
        return;
    }
    const saving = s.saving_provider == key and s.data.settings_syncing;
    switch (try l.draftFooter(p, w.childId(key, 985), w.childId(key, 986), w.childId(key, 5), s.local("Revert", "撤销"), saving)) {
        .save => {
            s.saving_provider = key;
            try f.emit(.{ .provider_save = cfg });
        },
        .reset => {
            const values = [_]m.Str{ old.name, m.fallback(old.api, "openai-responses"), old.base_url, old.api_key };
            for ([_]usize{ 6, 7, 1, 2 }, values) |i, v| try (try s.editor(w.childId(key, i), v, false)).setText(v);
            const headers = old.headers orelse pcol.Map(m.Str){};
            for (0..@max(headers.map.count(), s.provider_header_rows)) |i| {
                const k = if (i < headers.map.count()) headers.map.keys()[i] else "";
                const v = if (i < headers.map.count()) headers.map.values()[i] else "";
                try (try s.editor(w.childId(w.childId(key, 42), i), k, false)).setText(k);
                try (try s.editor(w.childId(w.childId(key, 43), i), v, false)).setText(v);
            }
            s.provider_header_rows = headers.map.count();
            s.provider_draft_agents = maskFromAgents(old.agents orelse &.{}, old.api);
            s.provider_draft_enabled = old.enabled;
            s.provider_draft_image_compat = ImageCompat.fromConfig(old.codex_tool_image_compat);
            s.saving_provider = null;
            f.c.requestFrame();
        },
        .none => {},
    }
}
fn stage(p: *l.Pane, prov: Provider, fill_height: bool) !void {
    const f = p.f;
    const c = f.c;
    const s = f.s;

    // 1. Floating Provider Hero Header Card
    const slide = try l.PageSlide.begin(c, id("provider.detail.slide"), prov.key, 12, 0.21);
    defer slide.finish(c);
    const hero_act = try paintProviderHero(p, prov);

    if (s.data.provider_status.len > 0 and !prov.builtin) {
        try l.banner(p, s.data.provider_status, .info);
    }

    // 2. Custom Provider Config / 3-Step Add Wizard Card (when open or creating)
    var cfg = prov.config;
    if (!prov.builtin) {
        if (s.provider_config_open or prov.creating) {
            cfg = try editor(p, prov);
        } else {
            cfg = try readDraftConfig(s, c, prov);
        }
    }
    if (hero_act.test_clicked) try f.emit(if (prov.builtin) .refresh_runtimes else .{ .provider_test_connection = cfg });
    if (hero_act.fetch_clicked) try f.emit(if (prov.builtin) .refresh_runtimes else .{ .provider_fetch_models = cfg });

    // 3. Model List Header, Capability Filter Chips & 2-Column Model Cards Grid
    if (!prov.creating) {
        try catalog(p, prov, &cfg, fill_height);
        if (!prov.builtin) {
            if (!s.provider_config_open and s.provider_header_synced == m.keyed(prov.key, try f.fmt("hdr:{d}", .{if (prov.config.headers) |h| h.map.count() else 0}))) cfg.headers = try draftHeaders(s, c, prov.key, prov.config.headers);
            try providerFooter(p, prov, cfg);
        }
    }
}

fn wizardProvider(f: *m.Frame, n: usize) !Provider {
    const s = f.s;
    const temporary_id = try f.fmt("custom-{d}", .{n});
    // Keep editor and scroll keys stable when a preset supplies the final ID.
    const key = providerId(temporary_id, false);
    const draft_id = try s.editor(w.childId(key, id("preset.id")), temporary_id, false);
    return .{
        .key = key,
        .creating = true,
        .config = .{
            .id = draft_id.text(),
            .name = (try s.editor(w.childId(key, 6), "", false)).text(),
            .api = (try s.editor(w.childId(key, 7), "openai-responses", false)).text(),
            .base_url = (try s.editor(w.childId(key, 1), "", false)).text(),
            .enabled = true,
        },
    };
}

fn compactProviders(p: *l.Pane) !void {
    const f = p.f;
    const s = f.s;
    const c = f.c;
    const query = try s.editor(id("provider.search"), "", false);
    const providers = s.data.settings.model_providers orelse &.{};
    const bar = p.row(28);
    var agent_labels: [g.runtime_ids.len + 1]m.Str = undefined;
    var filter_ids: [g.runtime_ids.len + 1]m.Str = undefined;
    agent_labels[0] = s.local("All", "全部");
    filter_ids[0] = "";
    for (g.runtime_ids, 0..) |rid, idx| {
        agent_labels[idx + 1] = shortAgentName(rid);
        filter_ids[idx + 1] = rid;
    }
    if (s.provider_agent_filter >= filter_ids.len) s.provider_agent_filter = 0;
    const filter = rect(bar.x, bar.y, @min(bar.w, if (providers.len >= 4) bar.w / 2 else bar.w), 28);
    if (try l.choice(f, id("provider.strip.filter"), filter, &agent_labels, s.provider_agent_filter)) |i| s.provider_agent_filter = i;
    if (providers.len >= 4 or query.text().len > 0) _ = try glassSearchInput(c, id("provider.search"), rect(filter.right() + 8, bar.y, bar.right() - filter.right() - 8, 28), query, s.local("Search providers…", "搜索供应商…"));
    const selected_agent = filter_ids[s.provider_agent_filter];
    var cards: std.ArrayList(Provider) = .empty;
    for (g.runtime_ids, g.runtime_names) |rid, name| {
        const rt = g.runtime(&s.data, rid) orelse continue;
        if (std.ascii.eqlIgnoreCase(rid, "pi")) {
            if (!rt.Available) continue;
        } else if (!runtimeLoggedIn(rt)) continue;
        if (selected_agent.len > 0 and !m.equal(rid, selected_agent)) continue;
        if (!matches(name, query.text()) and !matches(rid, query.text())) continue;
        try cards.append(c.temp(), .{ .key = providerId(rid, true), .config = .{ .id = rid, .name = builtinDisplayName(rid, name) }, .runtime = rt, .builtin = true });
    }
    for (providers) |cfg| {
        if (selected_agent.len > 0 and !hasAgent(cfg.agents orelse protocolRuntimes(cfg.api), selected_agent)) continue;
        if (matches(cfg.name, query.text()) or matches(cfg.id, query.text()) or matches(cfg.base_url, query.text())) try cards.append(c.temp(), custom(cfg));
    }
    if (cards.items.len == 0) {
        try p.note(s.local("No matching providers", "没有匹配的供应商"));
        return;
    }
    var current = for (cards.items) |prov| {
        if (prov.key == s.provider) break prov;
    } else cards.items[0];
    const cols = @min(2, cards.items.len);
    var row: w.Rect = undefined;
    for (cards.items, 0..) |prov, i| {
        if (i % cols == 0) row = p.spacedRow(58, 8);
        const tile = l.column(row, i % cols, cols, 8);
        if (!tile.intersect(p.view).isEmpty()) try l.glassCard(c, tile);
        if (try providerCard(p, prov, current.key, tile)) current = prov;
    }
    p.y += 6;
    try stage(p, current, false);
}

pub fn paint(p: *l.Pane) !void {
    const f = p.f;
    const s = f.s;
    const c = f.c;
    if (s.new_provider) |n| {
        const draft = try wizardProvider(f, n);
        for (s.data.settings.model_providers orelse &.{}) |saved| if (m.equal(saved.id, draft.config.id)) {
            s.new_provider = null;
            s.provider = providerId(saved.id, false);
            break;
        };
    }
    if (s.new_provider) |number| {
        _ = try editor(p, try wizardProvider(f, number));
        return;
    }
    if (c.viewport.w < 840 or p.body.w < 620) return compactProviders(p);
    const height = @max(80, p.view.bottom() - (p.y + p.scroll.offset) - 16);
    const left = rect(p.body.x, p.y, 224, height);
    try l.glassCard(c, left);

    const rail_inner = left.inset(.all(8));
    const query = try s.editor(id("provider.search"), "", false);
    const search_changed = try glassSearchInput(c, id("provider.search"), rect(rail_inner.x, rail_inner.y, rail_inner.w, 30), query, s.local("Search providers…", "搜索供应商..."));
    if (search_changed) s.provider_scroll.offset = 0;

    // Subtle hairline separators inside the left provider card
    try c.box(rect(left.x + 1, rail_inner.y + 34, left.w - 2, 1 / c.scale), 0, c.palette.border_subtle);
    try c.box(rect(left.x + 1, rail_inner.bottom() - 36, left.w - 2, 1 / c.scale), 0, c.palette.border_subtle);

    // Pinned bottom full-width bordered "+ Add provider" button (bottom == rail_inner.bottom() - 1 == stage.bottom() - 1)
    try addProvider(f, rect(rail_inner.x, rail_inner.bottom() - 31, rail_inner.w, 30));

    const prov = blk: {
        const list = rail_inner.inset(.{ .top = 38, .bottom = 38 });
        var scroll = try l.Pane.begin(f, list, list.w, id("provider.list"), &s.provider_scroll);
        defer scroll.restore();
        const selected = try rail(&scroll, query.text());
        try scroll.finish();
        break :blk selected;
    };

    {
        // Floating right detail stage aligned cleanly with top of left card (zero outer double-border!)
        // inner.right() == p.body.right() - 8 and inner.bottom() == left.bottom() - 8 == page.bottom() - 24
        const inner = rect(left.right() + 14, left.y, p.body.right() - left.right() - 14, height - 8);
        var body = try l.Pane.begin(f, inner, inner.w, id("model.stage"), &s.model_scroll);
        defer body.restore();
        try stage(&body, prov, true);
        try body.finish();
        p.y = left.bottom();
    }
}
