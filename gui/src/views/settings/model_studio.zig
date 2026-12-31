const std = @import("std");
const ui = @import("ui");
const rich = @import("rich");
const w = ui.widgets;
const m = @import("mod.zig");
const l = @import("controls.zig");
const g = @import("tabs_general.zig");
const matches = @import("settings_modal.zig").matches;
const Query = @import("core").search.Query;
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
        .{ .id = "deepseek-reasoner", .name = "DeepSeek R1", .enabled = true, .reasoning = true, .efforts = &.{ "low", "high", "max" }, .context_window = 128_000, .max_tokens = 16384 },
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
    .{ .id = "magpie", .name = "Magpie (Local Gateway)", .name_zh = "Magpie (本地网关)", .category = .local, .api = "multi", .base_url = "http://127.0.0.1:3425" },
    .{ .id = "typesafe-jev", .name = "TypeSafe AI (Jev)", .name_zh = "TypeSafe AI (Jev 决策)", .category = .cloud, .api = "jev", .base_url = "https://api.typesafe.ai", .models = &.{
        .{ .id = "jev-latest", .name = "Jev Latest", .enabled = true, .context_window = 64_000 },
        .{ .id = "jev-1.16.0", .name = "Jev 1.16 (LTS)", .enabled = true, .context_window = 262_144, .input_images = true },
        .{ .id = "jev-1.14.0", .name = "Jev 1.14", .enabled = true, .context_window = 64_000, .input_images = true },
        .{ .id = "jev-1.13.0", .name = "Jev 1.13", .enabled = true, .context_window = 64_000 },
    } },
    .{ .id = "openjev", .name = "OpenJev / MuDe (Local)", .name_zh = "OpenJev / MuDe (本地)", .category = .local, .api = "jev", .base_url = "http://127.0.0.1:8790", .models = &.{
        .{ .id = "mude-1.0", .name = "MuDe 1.0", .enabled = true, .context_window = 32_000 },
        .{ .id = "openjev-9b", .name = "OpenJev 9B", .enabled = true, .context_window = 32_000 },
    } },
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

const TileTone = enum { neutral, accent, success, danger };

fn brandTile(c: *w.UiContext, brand_id: m.Str, display_name: m.Str, r: w.Rect, tone: TileTone) !void {
    if (r.isEmpty()) return;
    const pal = c.palette;
    const size = @min(r.w, r.h);
    const tile = rect(r.x + (r.w - size) / 2, r.y + (r.h - size) / 2, size, size);
    const radius: f32 = if (size >= 40) 11 else if (size <= 26) 7 else 9;
    const fill = switch (tone) {
        .success => pal.success_surface,
        .danger => pal.danger_surface,
        .accent => pal.accent_surface,
        .neutral => if (pal.dark) alpha(white, 0.06) else alpha(white, 0.78),
    };
    const edge = switch (tone) {
        .success => alpha(pal.success, 0.28),
        .danger => alpha(pal.danger, 0.34),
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
            .danger => pal.danger,
        });
        return;
    }
    const spec = rich.ai_logo.agentSpec(m.fallback(display_name, brand_id), pal.dark);
    const ink = switch (tone) {
        .success => pal.success,
        .danger => pal.danger,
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
            .danger => c.palette.danger,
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
    try c.border(r, w.ControlMetrics.radius(r.h), fill, edge, if (focused) ui.theme.focusRingWidth() else 1 / c.scale);
    try c.icon(.search, rect(r.x + 11, r.y + (r.h - 13) / 2, 13, 13), if (focused) pal.accent else pal.text_subtle);
    const has_text = ed.text().len > 0;
    const text_r = r.inset(.{ .left = 22, .right = if (has_text) 24 else 4 });
    const res = try w.textInput(c, key, text_r, ed, .{
        .placeholder = placeholder,
        .font = .{ .px = 12.5 },
        .borderless = true,
    });
    var changed = res.changed;
    if (has_text) {
        const clear_r = rect(r.right() - 22, r.y + (r.h - 20) / 2, 20, 20);
        const clear_id = w.childId(key, 98);
        const clr = try c.control(clear_id, clear_r, true);
        _ = try l.hoverGlassTween(c, w.childId(clear_id, 777), clear_r, 5, clr.hovered and c.pressed == null);
        try c.icon(.x, rect(clear_r.x + 4, clear_r.y + 4, 12, 12), if (clr.hovered) pal.text else pal.text_subtle);
        if (clr.clicked) {
            try ed.setText("");
            changed = true;
            c.requestFrame();
        }
    }
    return changed;
}

const PillTone = enum { neutral, success, warning, danger };

fn statusDotPillTone(c: *w.UiContext, x: f32, y: f32, label: m.Str, tone: PillTone) !f32 {
    const pal = c.palette;
    const has_dot = tone != .neutral;
    const tw = try textWidth(c, label, 11, .medium);
    const pw = tw + (if (has_dot) @as(f32, 25) else 16);
    const pill = rect(x, y, pw, 20);
    const fill = switch (tone) {
        .success => pal.success_surface,
        .warning => pal.warning_surface,
        .danger => pal.danger_surface,
        .neutral => pal.surface,
    };
    const edge = switch (tone) {
        .success => alpha(pal.success, 0.28),
        .warning => alpha(pal.warning, 0.34),
        .danger => alpha(pal.danger, 0.34),
        .neutral => pal.border_subtle,
    };
    const ink = switch (tone) {
        .success => pal.success,
        .warning => pal.warning,
        .danger => pal.danger,
        .neutral => pal.text_subtle,
    };
    try c.border(pill, 10, fill, edge, 1 / c.scale);
    if (has_dot) {
        try c.box(rect(pill.x + 7, pill.y + 7, 6, 6), 3, ink);
        try c.labelWeight(rect(pill.x + 17, pill.y, tw + 2, pill.h), label, 11, .medium, ink, false);
    } else {
        try c.labelWeight(pill, label, 11, .medium, ink, true);
    }
    return pw;
}

fn statusDotPill(c: *w.UiContext, x: f32, y: f32, label: m.Str, active: bool) !f32 {
    return statusDotPillTone(c, x, y, label, if (active) .success else .neutral);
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

/// Sleek Liquid Glass capsule badge for the active/default model ("默认" / "Default").
fn defaultGlassPill(c: *w.UiContext, x: f32, y: f32, label: m.Str) !f32 {
    const pal = c.palette;
    const tw = try textWidth(c, label, 10.5, .semibold);
    const pw = tw + 22;
    const pill = rect(x, y, pw, 19);
    const rad: f32 = pill.h * 0.5;
    const fill = if (pal.dark)
        alpha(pal.accent, 0.18)
    else if (pal.glass_level > 0.005 and !ui.theme.system_high_contrast)
        alpha(white, 0.68)
    else
        pal.accent_surface;
    const edge = alpha(pal.accent, if (pal.dark) 0.36 else 0.28);
    try c.border(pill, rad, fill, edge, 1 / c.scale);
    if (pal.glass_level > 0.005 and !ui.theme.system_high_contrast) {
        try ui.glass.paintGlassOpticalSheen(c, pill, rad, alpha(white, if (pal.dark) 0.10 else 0.42), alpha(white, if (pal.dark) 0.22 else 0.75));
    }
    try c.box(rect(pill.x + 6.5, pill.y + (pill.h - 5) * 0.5, 5, 5), 2.5, pal.accent);
    try c.labelWeight(rect(pill.x + 14.5, pill.y, tw + 2, pill.h), label, 10.5, .semibold, pal.accent, false);
    return pw;
}

/// Molded Atelier Liquid Glass active surface for the selected Model Studio card:
/// replaces flat solid accent outlines with Kephal's theme-matched crystal cushion,
/// floating elevation shadow, dual-direction Fresnel glass rim, subtle theme caustic
/// contour kiss, and brief landing specular light — strictly 0 FPS at rest.
fn paintLiquidSelectedModelCard(c: *w.UiContext, r: w.Rect, radius: f32, opacity: f32, glow: ui.liquid.LightSample) !void {
    const op = std.math.clamp(opacity, 0, 1);
    if (r.isEmpty() or op <= 0.01) return;
    const pal = c.palette;
    if (pal.glass_level <= 0.005 or ui.theme.system_high_contrast) {
        try c.border(r, radius, alpha(pal.accent_surface, 0.72 * op), alpha(pal.accent, 0.85 * op), 1.5);
        return;
    }
    // 1. Molded luminous crystal cushion + floating elevation shadow + Dinggao Fresnel rim.
    try ui.glass.paintLiquidActivePillMotion(c, r, radius, op, 0, 0, 0);
    // 2. Delicate inner liquid crystal caustic wash & whisper-thin theme-accent contour kiss
    //    so the selected model reads instantaneously across dense 2-column grids without flat outlines.
    const wash_a = (if (pal.dark) @as(f32, 0.14) else 0.085) * op;
    try c.scene.gradient(c.pixels(r), radius * c.scale, false, .{ 0, 0, 1, 1 }, &.{
        .{ .at = 0, .color = alpha(pal.accent, wash_a * 0.55) },
        .{ .at = 0.55, .color = alpha(pal.accent, wash_a * 0.25) },
        .{ .at = 1, .color = alpha(ui.glass.dinggaoCaustic(pal), wash_a * 1.15) },
    });
    try c.border(r, radius, @splat(0), alpha(pal.accent, (if (pal.dark) @as(f32, 0.42) else 0.30) * op), 1 / c.scale);
    // 3. Soft overhead studio glass catchlight across the larger 108px card face.
    const sheen = if (pal.dark) alpha(white, 0.08 * op) else alpha(white, 0.38 * op);
    const spec = if (pal.dark) alpha(white, 0.22 * op) else alpha(white, 0.78 * op);
    try ui.glass.paintGlassOpticalSheen(c, r, radius, sheen, spec);
    // 4. Silky radial landing glow (`GLOW_BRIEF`) after 2D Liquid Glass glide settles.
    if (glow.active() and ui.liquid.optics(c)) {
        try ui.glass.paintPressLight(c, r, radius, glow);
    }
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

fn normalizeDisplayApi(raw: m.Str) m.Str {
    if (m.equal(raw, "magpie")) return "multi";
    if (pcol.isJevApi(raw)) return "jev";
    return m.fallback(raw, "openai-responses");
}

fn protocolShortLabel(s: *const m.SettingsState, api: m.Str) m.Str {
    if (m.equal(api, "openai-responses")) return "Responses";
    if (m.equal(api, "openai-completions")) return "OpenAI";
    if (m.equal(api, "anthropic-messages")) return "Anthropic";
    if (m.equal(api, "google-generative-ai") or m.equal(api, "google")) return "Gemini";
    if (pcol.isJevApi(api)) return "Jev";
    if (m.equal(api, "multi") or m.equal(api, "magpie")) return s.local("Multi-protocol", "多协议");
    return m.fallback(api, s.local("Custom", "自定义"));
}

fn protocolDisplayLabel(s: *const m.SettingsState, api: m.Str) m.Str {
    if (m.equal(api, "openai-responses")) return s.local("OpenAI Responses", "OpenAI 响应协议 (Responses)");
    if (m.equal(api, "openai-completions")) return s.local("OpenAI Chat Completions", "OpenAI 兼容协议 (Completions)");
    if (m.equal(api, "anthropic-messages")) return s.local("Anthropic Messages", "Anthropic 消息协议 (Messages)");
    if (m.equal(api, "google-generative-ai") or m.equal(api, "google")) return s.local("Google Gemini", "Google Gemini 协议");
    if (pcol.isJevApi(api)) return s.local("Jev (System One)", "Jev 决策协议 (System One)");
    if (m.equal(api, "multi") or m.equal(api, "magpie")) return s.local("Multi-protocol (Auto)", "多协议 (自动路由)");
    return m.fallback(api, s.local("Custom", "自定义协议"));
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
    if (rt.Account) |acc| return acc.isUsable();
    return false;
}

fn runtimeAccountExpired(rid: m.Str, rt: pcol.RuntimeInfo) bool {
    const acc = rt.Account orelse return false;
    if (acc.isExpired()) return true;
    if (std.ascii.eqlIgnoreCase(rid, "pi") or std.ascii.eqlIgnoreCase(rid, "opencode")) {
        return acc.hasExpiredOAuthProvider();
    }
    return false;
}

fn runtimeModelVisible(rid: m.Str, rt: pcol.RuntimeInfo, rt_model: pcol.ModelInfo) bool {
    if (rt_model.custom_provider_id.len > 0) return true;
    const acc = rt.Account orelse return true;
    if (std.ascii.eqlIgnoreCase(rid, "opencode")) {
        return rt.Available and !pcol.modelBelongsToExpiredOAuthProvider(rid, rt_model.id, acc);
    }
    if (!rt.Available or !acc.isUsable()) return false;
    if (std.ascii.eqlIgnoreCase(rid, "pi") and pcol.modelBelongsToExpiredOAuthProvider(rid, rt_model.id, acc)) return false;
    return true;
}

/// The credential's bytes never enter the glyph atlas, text layout or clipboard copy path unless explicitly revealed.
fn password(f: *m.Frame, key: u64, r: w.Rect, initial: m.Str) !m.Str {
    const c = f.c;
    const s = f.s;
    const e = try s.editor(key, initial, false);
    const eye_w: f32 = 28;
    const input_r = rect(r.x, r.y, @max(40, r.w - eye_w - w.ControlMetrics.glass_gap), r.h);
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
    try c.border(input_r, w.ControlMetrics.radius(input_r.h), ui.glass.glassControlBg(c.palette, c.hovered == key or focused), if (focused) alpha(c.palette.accent, 0.75) else if (c.hovered == key) c.palette.border_strong else ui.glass.glassCardBorder(c.palette), 1 / c.scale);
    const inner = input_r.inset(.symmetric(12, 1));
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

fn opencodeInstalled(data: *const m.SettingsData) bool {
    return @import("app").model_policy.opencodeInstalled(data.runtimes);
}

const isOpenCodeGoConfig = @import("app").model_policy.isOpenCodeGoProvider;

/// Primary OpenCode Go custom provider merged into built-in `opencode` when OpenCode CLI is installed.
fn mergedOpenCodeGoConfig(data: *const m.SettingsData) ?pcol.ProviderConfig {
    if (!opencodeInstalled(data)) return null;
    const saved = data.settings.model_providers orelse return null;
    for (saved) |cfg| {
        if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, cfg.id, " \t\r\n"), "opencode-go")) return cfg;
    }
    for (saved) |cfg| {
        if (isOpenCodeGoConfig(cfg)) return cfg;
    }
    return null;
}

fn isMergedIntoOpenCode(data: *const m.SettingsData, cfg: pcol.ProviderConfig) bool {
    const merged = mergedOpenCodeGoConfig(data) orelse return false;
    return std.ascii.eqlIgnoreCase(merged.id, cfg.id);
}

const Provider = struct {
    key: u64,
    config: pcol.ProviderConfig,
    builtin: bool = false,
    creating: bool = false,
    runtime: ?pcol.RuntimeInfo = null,
    /// Attached OpenCode Go custom provider merged into built-in `opencode` when OpenCode CLI is installed.
    attached_custom: ?pcol.ProviderConfig = null,

    fn customProvider(self: Provider) ?Provider {
        if (!self.builtin) return self;
        const cfg = self.attached_custom orelse return null;
        return .{ .key = providerId(cfg.id, false), .config = cfg };
    }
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
            s.provider_wizard_defaults = &.{};
            s.provider = providerId(candidate, false);
            s.menu = null;
            s.provider_config_open = true;
            s.provider_wizard_step = 0;
            s.provider_add_model_open = false;
            s.provider_fetch_drawer_open = false;
            s.provider_fetch_show_all = false;
            s.provider_editing_model = null;
            s.model_scroll = .{};
            s.pages[@backingInt(m.SettingsTab.model_providers)].offset = 0;
            break;
        }
    }
    f.c.requestFrame();
}

const ProviderRow = struct {
    prov: Provider,
    tile: w.Rect,
    input: w.Interaction,

    fn init(p: *l.Pane, prov: Provider, tile: w.Rect) !ProviderRow {
        const input = if (tile.intersect(p.view).isEmpty()) w.Interaction{} else try p.f.c.control(prov.key, tile, true);
        return .{ .prov = prov, .tile = tile, .input = input };
    }
};

fn selectProvider(f: *m.Frame, prov: Provider) void {
    const s = f.s;
    const models = prov.config.models orelse &.{};
    const expired = !prov.builtin and pcol.providerOAuthExpired(prov.config, s.data.provider_oauth);
    f.c.instant_transition = true;
    s.provider = prov.key;
    s.model_scroll = .{};
    if (f.c.smooth_scrolls.getPtr(id("model.stage"))) |scroll| scroll.reset(0);
    s.capability_filter = 0;
    s.provider_config_open = !prov.builtin and (expired or models.len <= 1 or prov.config.base_url.len == 0);
    s.provider_wizard_step = 0;
    s.provider_add_model_open = false;
    s.provider_fetch_drawer_open = false;
    s.provider_fetch_show_all = false;
    s.provider_editing_model = null;
    s.new_provider = null;
    s.menu = null;
}

fn paintProviderCard(p: *l.Pane, row: ProviderRow, current: u64, paint_active_bg: bool) !void {
    const f = p.f;
    const s = f.s;
    const c = f.c;
    const pal = c.palette;
    const r = row.tile;
    if (r.intersect(p.view).isEmpty()) return;
    const prov = row.prov;
    const input = row.input;
    const active = prov.key == current;
    const ht = try c.tweenInteractive(w.childId(prov.key, 777), if (!active and input.hovered) 1.0 else 0.0, 0.13, .disclosureOpen);
    if (active) {
        if (paint_active_bg) try ui.glass.paintLiquidActivePill(c, r, 9, 1);
    } else if (ht > 0.005) {
        try l.hoverGlassAlpha(c, r, 9, ht);
    }
    if (input.focused and c.focus_visible) try c.border(r, 9, @splat(0), pal.focus, 1 / c.scale);

    const rt = prov.runtime orelse pcol.RuntimeInfo{};
    const runtime_models = rt.Models orelse &.{};
    const attached_expired = if (prov.attached_custom) |ac| pcol.providerOAuthExpired(ac, s.data.provider_oauth) else false;
    const attached_models = if (prov.attached_custom) |ac| (if (attached_expired) @as([]const pcol.CustomModelEntry, &.{}) else (ac.models orelse &.{})) else &.{};
    const custom_expired = !prov.builtin and pcol.providerOAuthExpired(prov.config, s.data.provider_oauth);
    const custom_models = if (custom_expired) @as([]const pcol.CustomModelEntry, &.{}) else (prov.config.models orelse &.{});
    var usable_runtime_count: usize = 0;
    if (prov.builtin) {
        for (runtime_models) |rm| {
            if (prov.attached_custom != null and rm.custom_provider_id.len > 0) continue;
            if (runtimeModelVisible(prov.config.id, rt, rm)) usable_runtime_count += 1;
        }
    }
    const count = if (prov.builtin) usable_runtime_count + attached_models.len else custom_models.len;

    const title = if (prov.builtin)
        builtinDisplayName(prov.config.id, prov.config.name)
    else
        m.fallback(prov.config.name, prov.config.id);

    const is_pi = prov.builtin and std.ascii.eqlIgnoreCase(prov.config.id, "pi");
    const is_opencode = prov.builtin and std.ascii.eqlIgnoreCase(prov.config.id, "opencode");
    const is_expired = if (prov.builtin)
        (runtimeAccountExpired(prov.config.id, rt) or attached_expired)
    else
        custom_expired;
    const partial = is_expired and (is_pi or is_opencode) and g.oauthSummary(rt.Account orelse .{}).count != 0;
    const tile_tone: TileTone = if (is_expired and !partial) .danger else if (active) .accent else .neutral;
    try brandTile(c, prov.config.id, title, rect(r.x + 8, r.y + 10, 26, 26), tile_tone);

    const is_connected = if (is_expired)
        false
    else if (is_pi or is_opencode)
        rt.Available
    else if (prov.builtin)
        (runtimeLoggedIn(rt) or (rt.Available and rt.Account == null))
    else
        prov.config.enabled;
    const dot_color = if (partial) pal.warning else if (is_expired) pal.danger else if (is_connected) pal.success else alpha(pal.text_subtle, 0.36);

    // Title line + right-aligned 6x6 status dot
    const text_x = r.x + 42;
    const dot_r = rect(r.right() - 14, r.y + 13, 6, 6);
    const title_w = @max(10, dot_r.x - text_x - 6);
    const title_color = if (active or input.hovered) pal.text else pal.text_muted;
    try c.labelWeight(rect(text_x, r.y + 6, title_w, 18), title, 12.5, if (active) .medium else .regular, title_color, false);
    try c.box(dot_r, 3, dot_color);

    // Subtitle line (expired notice, email for logged-in subscription, or model count)
    const subtitle: m.Str = blk: {
        if ((is_pi or is_opencode) and rt.Available) {
            const identity = try g.oauthSummary(rt.Account orelse .{}).text(f);
            if (identity.len > 0) break :blk identity;
        }
        if (is_expired) {
            break :blk s.local("Expired · Sign in again", "登录已失效，请重新登录");
        }
        if (prov.builtin) {
            if (!is_pi and !is_opencode) {
                if (rt.Account) |acc| {
                    if (acc.isUsable()) {
                        if (acc.email.len > 0) break :blk acc.email;
                        break :blk m.fallback(acc.workspace, s.local("Connected", "已连接"));
                    }
                }
            }
            if (prov.attached_custom) |ac| {
                const oauth = findProviderOAuth(&s.data, ac.id);
                if (oauth != null and oauth.?.connected) {
                    break :blk try f.fmt("Go OAuth · {d} {s}", .{ count, s.local(if (count == 1) "model" else "models", "个模型") });
                }
                break :blk try f.fmt("Go · {d} {s}", .{ count, s.local(if (count == 1) "model" else "models", "个模型") });
            }
            if (count > 0) break :blk try f.fmt("{d} {s}", .{ count, s.local(if (count == 1) "model" else "models", "个模型") });
            if (rt.Available and !is_pi and !is_opencode and rt.Account != null and !rt.Account.?.isUsable()) {
                break :blk s.local("Signed out", "未登录");
            }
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
        .color = if (is_expired and !partial) pal.danger else pal.text_subtle,
    });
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
    const press = try w.ButtonPress.begin(c, id("provider.add"), input);
    defer press.apply(c, area);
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
}

fn rail(p: *l.Pane, query: m.Str) !Provider {
    const names = try Query.init(p.f.c.temp(), query);
    const f = p.f;
    const s = f.s;
    const c = f.c;
    const pal = c.palette;
    const saved = s.data.settings.model_providers orelse &.{};
    var current = s.provider orelse providerId("codex", true);
    {
        if (mergedOpenCodeGoConfig(&s.data)) |merged| {
            if (providerId(merged.id, false) == current) {
                current = providerId("opencode", true);
                s.provider = current;
            }
        }
        const builtin = for (g.runtime_ids) |rid| {
            if (providerId(rid, true) == current) break true;
        } else false;
        const exists = for (saved) |cfg| {
            if (!isMergedIntoOpenCode(&s.data, cfg) and providerId(cfg.id, false) == current) break true;
        } else false;
        if (!builtin and !exists) {
            current = providerId("codex", true);
            s.provider = current;
        }
    }

    var selected: ?Provider = null;
    var rows: std.ArrayList(ProviderRow) = .empty;

    var order: [g.runtime_ids.len]usize = undefined;
    var order_len: usize = 0;
    var visible_builtins: usize = 0;
    // Pass 1: logged-in or available runtimes first
    for (g.runtime_ids, g.runtime_names, 0..) |rid, label, i| {
        const display = builtinDisplayName(rid, label);
        const attached = if (m.equal(rid, "opencode")) mergedOpenCodeGoConfig(&s.data) else null;
        const attached_hit = if (attached) |ac| (names.matches(ac.name) or matches(ac.id, query) or matches(ac.base_url, query)) else false;
        if (names.matches(display) or names.matches(label) or matches(rid, query) or attached_hit) visible_builtins += 1;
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
        const attached = if (m.equal(rid, "opencode")) mergedOpenCodeGoConfig(&s.data) else null;
        const prov = Provider{
            .key = providerId(rid, true),
            .config = .{ .id = rid, .name = display },
            .builtin = true,
            .runtime = g.runtime(&s.data, rid),
            .attached_custom = attached,
        };
        const attached_hit = if (attached) |ac| (names.matches(ac.name) or matches(ac.id, query) or matches(ac.base_url, query)) else false;
        const hit_query = names.matches(display) or names.matches(label) or matches(rid, query) or attached_hit;
        if (hit_query) try rows.append(c.temp(), try ProviderRow.init(p, prov, p.spacedRow(46, 3)));
        if (selected == null or prov.key == current) selected = prov;
    }

    // Section 2: Custom providers (N) with inline quick '+' icon button
    if (visible_builtins > 0 or query.len == 0) p.y += 8;
    var unmerged_count: usize = 0;
    for (saved) |cfg| {
        if (!isMergedIntoOpenCode(&s.data, cfg)) unmerged_count += 1;
    }
    const sec2 = p.spacedRow(22, 4);
    if (!sec2.intersect(p.view).isEmpty()) {
        const hdr = if (unmerged_count > 0)
            try f.fmt("{s} ({d})", .{ s.local("Custom providers", "自定义供应商"), unmerged_count })
        else
            s.local("Custom providers", "自定义供应商");
        try c.labelWeight(rect(sec2.x + 6, sec2.y, @max(10, sec2.w - 30), sec2.h), hdr, 11, .medium, pal.text_subtle, false);
        const add_btn = rect(sec2.right() - 22, sec2.y + 1, 20, 20);
        _ = try w.iconButton(c, id("provider.rail_quick_add"), add_btn, .plus, .{ .icon_size = 12 });
    }

    for (saved) |cfg| {
        if (isMergedIntoOpenCode(&s.data, cfg)) continue;
        const prov = custom(cfg);
        const hit_query = names.matches(cfg.name) or matches(cfg.id, query) or matches(cfg.base_url, query);
        if (hit_query) try rows.append(c.temp(), try ProviderRow.init(p, prov, p.spacedRow(46, 3)));
        if (current == prov.key) selected = prov;
    }

    // Resolve clicks and drag releases before painting either the old or new
    // selection. Both the rail and the detail pane use the same provider.
    const scrub_items = try c.temp().alloc(ui.liquid.ScrubItem, rows.items.len);
    var active_scrub_idx: ?usize = null;
    var clicked: ?usize = null;
    for (rows.items, scrub_items, 0..) |row, *item, i| {
        item.* = .{ .id = row.prov.key, .key = row.prov.key, .index = i, .doc_y = row.tile.y - p.start, .h = row.tile.h };
        if (row.prov.key == current) active_scrub_idx = i;
        if (row.input.clicked) clicked = i;
    }
    const prov_scroll_y = p.view.y - p.start;
    const prov_max_scroll = @max(@as(f32, 0), (p.y - p.start) - p.view.h);
    const prov_scrub = try ui.liquid.scrubList(c, id("provider.rail.scrub"), scrub_items, .{
        .viewport = p.view,
        .scroll_y = prov_scroll_y,
        .max_scroll = prov_max_scroll,
        .active_index = active_scrub_idx,
        .snap_on_release = true,
        .pad_x = 44,
        .pad_y = 40,
    });
    if (prov_scrub.auto_scroll_dy != 0) {
        p.scroll.offset = std.math.clamp(p.scroll.offset + prov_scrub.auto_scroll_dy, 0, prov_max_scroll);
    }
    const pick = if (prov_scrub.consumed_click) prov_scrub.commit_index else clicked;
    if (pick) |i| {
        const prov = rows.items[i].prov;
        selectProvider(f, prov);
        current = prov.key;
        selected = prov;
        active_scrub_idx = i;
    }
    const active_rel = if (active_scrub_idx) |i| rect(0, scrub_items[i].doc_y, p.body.w, scrub_items[i].h) else null;
    if (s.reveal_added_provider) {
        s.reveal_added_provider = false;
        if (active_rel) |tile| {
            if (tile.y < prov_scroll_y or tile.bottom() > prov_scroll_y + p.view.h) {
                p.scroll.offset = std.math.clamp(tile.bottom() + 8 - p.view.h, 0, prov_max_scroll);
                c.requestFrame();
            }
        }
    }
    var lens_start: ?usize = null;
    const prov_has_bud = prov_scrub.bud_amount > 0.01 and prov_scrub.bud_index != null and !prov_scrub.dragging;
    if (prov_scrub.dragging) {
        const drag_key: u64 = if (prov_scrub.preview_index) |pi| scrub_items[pi].key else current;
        const rel = rect(0, prov_scrub.drag_doc_y.?, p.body.w, @max(10, prov_scrub.drag_h));
        var pill_motion = try ui.liquid.travel(c, id("provider.rail.pill"), drag_key, rel, .{
            .horizontal = false,
            .squeeze = 0.05,
            .held = true,
            .dragging = true,
            .list_pill = true,
        });
        pill_motion.rest_alpha = prov_scrub.rest_alpha;
        var pill = pill_motion.bounds;
        pill.x += p.body.x;
        pill.y += p.start;
        if (!pill.intersect(p.view).isEmpty()) {
            try pill_motion.paint(c, pill, 9, 1);
            lens_start = c.scene.items.items.len;
        }
    } else if (active_rel) |rel| {
        var pill_motion = try ui.liquid.travel(c, id("provider.rail.pill"), current, rel, .{
            .horizontal = false,
            .squeeze = 0.05,
            .keyboard = c.focus_visible,
            .held = prov_scrub.held,
            .dragging = false,
            .list_pill = true,
        });
        pill_motion.rest_alpha = prov_scrub.rest_alpha;
        if (prov_has_bud) {
            pill_motion.bud_bounds = rect(p.body.x, p.start + prov_scrub.bud_doc_y, p.body.w, prov_scrub.bud_h);
            pill_motion.bud_amount = prov_scrub.bud_amount;
        }
        var pill = pill_motion.bounds;
        pill.x += p.body.x;
        pill.y += p.start;
        if (!pill.intersect(p.view).isEmpty() or prov_has_bud) {
            try pill_motion.paint(c, pill, 9, 1);
            lens_start = c.scene.items.items.len;
        }
    }
    for (rows.items) |row| try paintProviderCard(p, row, current, false);
    if (lens_start) |start| _ = c.refraction.markInk(c.scene, start);
    return selected.?;
}

fn cloneCustomModelEntry(aa: std.mem.Allocator, entry: pcol.CustomModelEntry) !pcol.CustomModelEntry {
    var copy = entry;
    copy.id = try aa.dupe(u8, entry.id);
    copy.name = try aa.dupe(u8, entry.name);
    copy.default_service_tier = try aa.dupe(u8, entry.default_service_tier);
    copy.owned_by = try aa.dupe(u8, entry.owned_by);
    if (entry.efforts) |list| {
        const dup = try aa.alloc(m.Str, list.len);
        for (list, dup) |s_in, *dst| dst.* = try aa.dupe(u8, s_in);
        copy.efforts = dup;
    }
    if (entry.service_tiers) |tiers| {
        const dup = try aa.alloc(pcol.ServiceTierOption, tiers.len);
        for (tiers, dup) |t_in, *dst| {
            dst.* = .{
                .tier = try aa.dupe(u8, t_in.tier),
                .name = try aa.dupe(u8, t_in.name),
                .description = try aa.dupe(u8, t_in.description),
            };
        }
        copy.service_tiers = dup;
    }
    if (entry.native_endpoints) |eps| {
        const dup = try aa.alloc(m.Str, eps.len);
        for (eps, dup) |ep, *dst| dst.* = try aa.dupe(u8, ep);
        copy.native_endpoints = dup;
    }
    if (entry.agents) |agents| {
        const dup = try aa.alloc(m.Str, agents.len);
        for (agents, dup) |ag, *dst| dst.* = try aa.dupe(u8, ag);
        copy.agents = dup;
    }
    return copy;
}

fn syncModelsDraft(s: *m.SettingsState, key: u64, saved: []const pcol.CustomModelEntry) !void {
    var h: u64 = key;
    for (saved) |entry| {
        h = m.keyed(h, entry.id);
        h = m.keyed(h, entry.name);
        const flags: [1]u8 = .{
            (@as(u8, @intFromBool(entry.enabled)) << 0) |
                (@as(u8, @intFromBool(entry.reasoning)) << 1) |
                (@as(u8, @intFromBool(entry.input_images)) << 2) |
                (@as(u8, @intFromBool(entry.tool_calling orelse false)) << 3),
        };
        h = m.keyed(h, &flags);
        h = m.keyed(h, std.mem.asBytes(&entry.context_window));
        h = m.keyed(h, std.mem.asBytes(&entry.max_tokens));
        for (entry.efforts orelse &.{}) |ef| h = m.keyed(h, ef);
        for (entry.agents orelse &.{}) |ag| h = m.keyed(h, ag);
    }
    if (s.provider_models_key == key and s.provider_models_source_hash == h) return;
    s.provider_models_key = key;
    s.provider_models_source_hash = h;
    s.provider_models_draft.clearRetainingCapacity();
    if (s.provider_models_arena) |*arena| arena.deinit();
    s.provider_models_arena = std.heap.ArenaAllocator.init(s.allocator);
    const aa = s.provider_models_arena.?.allocator();
    for (saved) |entry| {
        try s.provider_models_draft.append(s.allocator, try cloneCustomModelEntry(aa, entry));
    }
}

fn ensureModelsArena(s: *m.SettingsState) std.mem.Allocator {
    if (s.provider_models_arena == null) s.provider_models_arena = std.heap.ArenaAllocator.init(s.allocator);
    return s.provider_models_arena.?.allocator();
}

/// Canonical agents eligible for third-party custom providers: every agent except `agy`.
pub const custom_provider_agents = pcol.custom_provider_agents;

/// Agents permitted to reuse shared Codex OAuth sessions (ONLY Codex OAuth may be shared; never `agy`).
pub const codex_oauth_shared_agents = @import("app").model_policy.codex_oauth_shared_agents;

fn isAgyId(raw: m.Str) bool {
    return m.equal(pcol.canonicalRuntimeId(raw), "agy");
}

fn maskFromAgents(agents: []const m.Str, api: m.Str) u32 {
    var mask: u32 = 0;
    const list = if (agents.len > 0) agents else protocolRuntimes(api);
    for (g.runtime_ids, 0..) |rid, i| {
        if (isAgyId(rid)) continue;
        if (hasAgent(list, rid)) mask |= (@as(u32, 1) << @intCast(i));
    }
    return mask;
}

fn agentsFromMask(c: *w.UiContext, mask: u32) ![]const m.Str {
    var list: std.ArrayList(m.Str) = .empty;
    for (g.runtime_ids, 0..) |rid, i| {
        if (isAgyId(rid)) continue;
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
    const oauth_expired = !running and st.isExpired();

    const title_r = p.spacedRow(18, 4);
    if (!title_r.intersect(p.view).isEmpty()) {
        try c.labelWeight(title_r, s.local("Provider OAuth", "供应商 OAuth 认证"), 11.5, .medium, c.palette.text_subtle, false);
    }
    const desc = if (st.connected)
        m.fallback(st.email, m.fallback(st.org_name, s.local("Connected via OAuth", "已通过 OAuth 连接")))
    else if (running)
        m.fallback(st.message, s.local("Complete sign-in in browser…", "请在浏览器中完成登录…"))
    else if (oauth_expired)
        m.fallback(st.last_error, s.local("OAuth session expired. Sign in again to restore models.", "OAuth 登录已失效，请重新登录以恢复模型。"))
    else
        s.local("Sign in with provider OAuth instead of a static API key.", "使用供应商 OAuth 登录以替代静态 API 密钥。");
    const row = try p.flatRow(s.local("OAuth status", "OAuth 状态"), desc, 198, 28, running or st.@"error".len > 0 or st.last_error.len > 0);
    if (!row.intersect(p.view).isEmpty()) {
        const tone: w.Tone = if (st.connected) .success else if (running) .accent else if (oauth_expired) .danger else .neutral;
        const badge_txt = if (st.connected) s.local("Connected", "已连接") else if (running) s.local("Signing in…", "登录中…") else if (oauth_expired) s.local("Expired", "已失效") else s.local("Disconnected", "未连接");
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
        } else if (oauth_expired) {
            if (try l.accentButton(c, m.keyed(id("prov.oauth.relogin"), prov.config.id), btn_r, s.local("Sign in again", "重新登录"), .link, true)) {
                try f.emit(.{ .provider_oauth_start = .{ .provider_id = prov.config.id, .base_url = base_url } });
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
    s.provider_wizard_defaults = pre.models;
    s.provider_wizard_step = 1;
    s.model_scroll.offset = 0;
    s.pages[@backingInt(m.SettingsTab.model_providers)].offset = 0;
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

fn presetHost(raw_url: m.Str) m.Str {
    var s = std.mem.trim(u8, raw_url, " \t\r\n");
    if (std.mem.startsWith(u8, s, "https://")) {
        s = s["https://".len..];
    } else if (std.mem.startsWith(u8, s, "http://")) {
        s = s["http://".len..];
    }
    if (std.mem.indexOfScalar(u8, s, '/')) |slash| s = s[0..slash];
    return s;
}

fn presetCatalog(p: *l.Pane, key: u64) !void {
    const f = p.f;
    const c = f.c;
    const s = f.s;
    const pal = c.palette;
    try p.section(s.local("Preset providers", "预设供应商"));
    p.pad(18);
    const saved_body = p.body;
    const extra_x: f32 = if (p.body.w >= 420) 6 else 0;
    p.body = p.body.inset(.symmetric(extra_x, 0));
    defer p.body = saved_body;

    const search_key = w.childId(key, id("preset.search"));
    const search = try s.editor(search_key, "", false);
    const filter_key = w.childId(key, id("preset.category"));
    var category: PresetCategory = @fromBackingInt(@intCast((try c.memory(filter_key)).index));
    const labels = [_]m.Str{ s.local("All", "全部"), s.local("Cloud", "主流云端"), s.local("Anthropic API", "Anthropic 协议"), s.local("Gateway & local", "网关与本地") };

    const single_bar = p.body.w >= 640;
    var pill_tiles: [labels.len]w.Rect = undefined;
    var pill_ids: [labels.len]u64 = undefined;
    var pill_hits: [labels.len]w.Interaction = @splat(.{});
    var pill_count: usize = 0;
    if (single_bar) {
        const bar = p.spacedRow(34, 18);
        const search_w = std.math.clamp(bar.w * 0.32, 220, 280);
        const search_r = rect(bar.right() - search_w, bar.y, search_w, 34);
        if (!search_r.intersect(p.view).isEmpty()) {
            _ = try glassSearchInput(c, search_key, search_r, search, s.local("Search preset providers…", "搜索预设供应商…"));
        }
        var x = bar.x;
        const pills_right = search_r.x - 14;
        for (labels, std.enums.values(PresetCategory)) |label, cat| {
            const width = @min(@max(0, pills_right - x), 24 + try textWidth(c, label, 11.5, .medium));
            if (width < 28) break;
            pill_tiles[pill_count] = rect(x, bar.y + 3, width, 28);
            pill_ids[pill_count] = w.childId(filter_key, @backingInt(cat));
            pill_count += 1;
            x += width + 6;
        }
    } else {
        const search_r = p.spacedRow(34, 12);
        if (!search_r.intersect(p.view).isEmpty()) {
            _ = try glassSearchInput(c, search_key, search_r, search, s.local("Search preset providers…", "搜索预设供应商…"));
        }
        var filters = p.spacedRow(30, 14);
        var x = filters.x;
        for (labels, std.enums.values(PresetCategory)) |label, cat| {
            const width = @min(filters.w, 24 + try textWidth(c, label, 11.5, .medium));
            if (x > filters.x and x + width > filters.right()) {
                filters = p.spacedRow(30, 10);
                x = filters.x;
            }
            pill_tiles[pill_count] = rect(x, filters.y, width, filters.h);
            pill_ids[pill_count] = w.childId(filter_key, @backingInt(cat));
            pill_count += 1;
            x += width + 6;
        }
    }
    if (pill_count > 0) {
        const cur_cat_idx = @min(@backingInt(category), pill_count - 1);
        const choice = try ui.liquid.choose(c, w.childId(filter_key, 99), pill_tiles[0..pill_count], cur_cat_idx, .{
            .bar = true,
            .ids = pill_ids[0..pill_count],
            .hits = pill_hits[0..pill_count],
        });
        if (choice.activated and choice.changed) {
            category = std.enums.values(PresetCategory)[choice.index];
            (try c.memory(filter_key)).index = choice.index;
            c.requestFrame();
        }
        const active_ci = choice.index;
        var ep_lens = choice.lens;
        ep_lens.track_bounds = null;
        const ep_raised = ep_lens.raised(c);
        const ep_rest_k = 1 - ep_raised;
        const pill_rad = pill_tiles[0].h * 0.5;
        for (pill_tiles[0..pill_count], pill_ids[0..pill_count], pill_hits[0..pill_count]) |pill, pid, hit| {
            if (pill.intersect(p.view).isEmpty()) continue;
            const face = 1 - ep_lens.coverage(pill) * ep_rest_k;
            if (face <= 0.005) continue;
            const first = c.scene.items.items.len;
            const clip = c.scene.clips.items.len;
            const ht = try c.tweenInteractive(w.childId(pid, 777), if (hit.hovered and c.pressed == null) 1.0 else 0.0, 0.13, .disclosureOpen);
            const bg = ui.theme.mixSurface(ui.glass.glassControlBg(pal, false), ui.glass.glassHoverBg(pal), ht);
            const edge = ui.theme.mix(pal.border, ui.glass.glassHoverBorder(pal), ht);
            try c.border(pill, pill_rad, bg, edge, 1 / c.scale);
            if (face < 1) c.scene.applyPoseAndOpacity(first, clip, 0, 0, 1, 1, 0, 0, face);
        }
        if (ep_rest_k > 0.01 and !ep_lens.bounds.intersect(p.view).isEmpty()) {
            try ep_lens.paintRest(c, ep_lens.bounds, pill_rad, 1);
            try c.border(ep_lens.bounds, pill_rad, @splat(0), alpha(pal.border_strong, (if (pal.dark) @as(f32, 0.65) else 0.55) * ep_rest_k), 1 / c.scale);
        }
        for (labels[0..pill_count], pill_tiles[0..pill_count], pill_hits[0..pill_count], 0..) |label, pill, hit, ci| {
            if (pill.intersect(p.view).isEmpty()) continue;
            const active = active_ci == ci;
            if (hit.focused and c.focus_visible) try c.border(pill, pill_rad, @splat(0), pal.focus, 1 / c.scale);
            try c.labelWeight(pill, label, 11.5, if (active) .semibold else .medium, if (active or hit.hovered) pal.text else pal.text_muted, true);
        }
        if (!ep_lens.bounds.intersect(p.view).isEmpty()) {
            try ep_lens.paintTravelOverlay(c, ep_lens.bounds, pill_rad, 1);
        }
    }

    const cols: usize = if (p.body.w >= 620) 3 else if (p.body.w >= 380) 2 else 1;
    const gap: f32 = 14;
    const card_h: f32 = 94;
    var visible: usize = 0;
    var row: w.Rect = .{};
    const names = try Query.init(c.temp(), search.text());
    const query = names.literal;
    for (provider_presets, 0..) |base, i| {
        const pre = filteredPreset(base, category) orelse continue;
        const label = pre.label(s);
        if (!names.matches(pre.name) and !names.matches(label) and !matches(pre.id, query) and !matches(pre.base_url, query)) continue;
        const col = visible % cols;
        if (col == 0) row = p.spacedRow(card_h, gap);
        visible += 1;
        const width = (row.w + gap) / @as(f32, @floatFromInt(cols)) - gap;
        const card = rect(row.x + @as(f32, @floatFromInt(col)) * (width + gap), row.y, width, row.h);
        if (card.intersect(p.view).isEmpty()) continue;
        const preset_key = w.childId(id("provider.preset"), i);
        const hit = try c.control(preset_key, card, true);
        const press = try w.ButtonPress.begin(c, preset_key, hit);
        defer press.apply(c, card);
        const hover = press.hover;
        const rest_fill = if (pal.dark) alpha(white, 0.035) else alpha(white, 0.84);
        const hover_fill = if (pal.dark) pal.surface_raised else alpha(white, 0.96);
        const edge = if (hit.focused and c.focus_visible) pal.focus else ui.glass.glassCardBorder(pal);
        if (hover > 0.01) {
            var sh = c.pixels(card);
            sh[1] += 2 * c.scale;
            try c.scene.shadow(sh, 11 * c.scale, alpha(ui.theme.hex(0x121c2a), hover * (if (pal.dark) @as(f32, 0.28) else 0.06)), 7 * c.scale, c.pixels(card), false);
        }
        try c.border(card, 11, mix(rest_fill, hover_fill, hover), mix(edge, alpha(pal.accent, 0.58), hover), 1 / c.scale);

        const pad_x: f32 = 14;
        const running = m.equal(pre.id, "magpie") and s.data.magpie_base_url.len != 0;
        const tile_r = rect(card.x + pad_x, card.y + 13, 34, 34);
        try brandTile(c, pre.id, label, tile_r, if (running) .success else .neutral);

        const title_x = tile_r.right() + 11;
        const title_w = @max(10, card.right() - pad_x - title_x);
        try c.labelWeight(rect(title_x, card.y + 12, title_w, 19), label, 13, .semibold, pal.text, false);
        const host_url = if (m.equal(pre.id, "magpie")) m.fallback(s.data.magpie_base_url, pre.base_url) else pre.base_url;
        try c.labelStyled(rect(title_x, card.y + 32, title_w, 15), presetHost(host_url), .{
            .px = 11,
            .mono = true,
            .color = pal.text_subtle,
        });

        try c.divider(rect(card.x + pad_x, card.y + 56, @max(0, card.w - 2 * pad_x), 1 / c.scale));

        const agents = protocolRuntimes(pre.api);
        const mark: f32 = 13;
        const icon_gap: f32 = 5;
        const right = card.right() - pad_x;
        const proto_lbl = protocolShortLabel(s, pre.api);
        const badge_need = 16 + try textWidth(c, proto_lbl, 10.5, .medium);
        const max_icons_w = @max(0, card.w - 2 * pad_x - 10 - badge_need);
        const max_icons: usize = @intFromFloat(@floor((max_icons_w + icon_gap) / (mark + icon_gap)));
        const shown_icons = if (agents.len <= max_icons) agents.len else @min(agents.len, max_icons -| 1);
        const overflow = agents.len - shown_icons;
        const overflow_txt = if (overflow > 0) try f.fmt("+{d}", .{overflow}) else "";
        const overflow_w = if (overflow > 0) 6 + try textWidth(c, overflow_txt, 10, .medium) else 0;
        const icons_total_w = (if (shown_icons > 0) @as(f32, @floatFromInt(shown_icons)) * mark + @as(f32, @floatFromInt(shown_icons - 1)) * icon_gap else 0) + (if (overflow > 0 and shown_icons > 0) icon_gap else 0) + overflow_w;
        var ax = right - icons_total_w;
        const badge_w = @min(@max(0, ax - (card.x + pad_x) - 10), badge_need);
        const badge = rect(card.x + pad_x, card.y + 64, badge_w, 20);
        try c.border(badge, 6, pal.accent_surface, alpha(pal.accent, 0.16), 1 / c.scale);
        try c.labelWeight(badge, proto_lbl, 10.5, .medium, pal.text_muted, true);
        if (pcol.isJevApi(pre.api)) {
            const sys_lbl = s.local("System One", "决策引擎");
            const sw = (try textWidth(c, sys_lbl, 10, .medium)) + 16;
            const sx = @max(badge.right() + 6, right - sw);
            if (sx + sw <= right + 1) {
                try c.icon(.sparkles, rect(sx, badge.y + 4, 12, 12), pal.accent);
                try c.labelWeight(rect(sx + 15, badge.y, sw - 15, badge.h), sys_lbl, 10, .medium, pal.text_subtle, false);
            }
        } else {
            for (agents[0..shown_icons], 0..) |agent, ai| {
                try c.runtimeBrand(agent, rect(ax, badge.y + 3.5, mark, mark), pal.text);
                ax += mark + (if (ai + 1 < shown_icons or overflow > 0) icon_gap else 0);
            }
            if (overflow > 0) {
                try c.labelWeight(rect(ax + 1, badge.y, overflow_w, badge.h), overflow_txt, 10, .medium, pal.text_subtle, false);
            }
        }
    }
    if (visible == 0) try c.label(p.spacedRow(36, 12), s.local("No matching providers", "没有匹配的供应商"), 12.5, pal.text_muted, true);
    p.pad(6);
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
    const hdr_r = p.spacedRow(32, 8);
    if (!hdr_r.intersect(p.view).isEmpty()) {
        try c.label(rect(hdr_r.x, hdr_r.y, @max(40, hdr_r.w - 160), 30), try f.fmt("{s} ({d})", .{ s.local("HTTP headers", "HTTP 请求头"), s.provider_header_rows }), 12.5, c.palette.text_muted, false);
        const bw: f32 = 72;
        if (try l.glassButton(c, w.childId(key, 40), rect(hdr_r.right() - bw * 2 - 8, hdr_r.y + 2, bw, 28), if (s.provider_headers_open) s.local("Hide", "收起") else s.local("Edit", "编辑"), null, true)) {
            s.provider_headers_open = !s.provider_headers_open;
            c.requestFrame();
        }
        if (try l.glassButton(c, w.childId(key, 41), rect(hdr_r.right() - bw, hdr_r.y + 2, bw, 28), s.local("Add", "添加"), .plus, true)) {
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
            const gap = w.ControlMetrics.glass_gap;
            const fw = @max(40, (r.w - 28 - gap * 2) / 2);
            _ = try w.textInput(c, kid, rect(r.x, r.y, fw, 30), ked, .{ .placeholder = "Header-Name", .font = .{ .px = 12.5, .mono = true } });
            _ = try w.textInput(c, vid, rect(r.x + fw + gap, r.y, fw, 30), ved, .{ .placeholder = "Value", .font = .{ .px = 12.5, .mono = true } });
            const rm_id = w.childId(w.childId(key, 44), hi);
            if ((try w.iconButton(c, rm_id, rect(r.right() - 28, r.y + 1, 28, 28), .trash, .{
                .tooltip = s.local("Remove header", "移除请求头"),
                .icon_color = if (c.hovered == rm_id) c.palette.danger else c.palette.icon_muted,
            })).clicked) remove_idx = hi;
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
    if (pcol.isJevApi(cfg.api)) {
        const note_r = p.spacedRow(28, 10);
        if (!note_r.intersect(p.view).isEmpty()) {
            try c.icon(.sparkles, rect(note_r.x, note_r.y + 7, 13, 13), c.palette.accent);
            try c.labelStyled(note_r.inset(.{ .left = 18 }), s.local(
                "System One decision protocol: used for opt-in DAG Judge, agent-handoff pruning, and Bot auto-approval (not chat agents).",
                "Jev System One 决策协议：用于手动开启的 DAG 评审、Agent 切换上下文裁剪与 Bot 自动审批（不加入对话 Agent 列表）。",
            ), .{ .px = 11.5, .color = c.palette.text_muted });
        }
        return &.{};
    }
    if (s.provider_draft_agents_key != key) {
        s.provider_draft_agents_key = key;
        s.provider_draft_agents = maskFromAgents(cfg.agents orelse &.{}, cfg.api);
    }
    const compat = protocolRuntimes(cfg.api);
    const head_r = p.spacedRow(32, 10);
    const lbl_w: f32 = @min(96, head_r.w * 0.25);
    const chips_start_x = head_r.x + lbl_w + 6;
    const chips_avail_w = @max(60, head_r.right() - chips_start_x);
    if (!head_r.intersect(p.view).isEmpty()) {
        try c.label(rect(head_r.x, head_r.y, lbl_w, 32), s.local("Agents", "绑定智能体"), 12.5, c.palette.text_muted, false);
    }
    var x = chips_start_x;
    var y = head_r.y;
    for (g.runtime_ids, g.runtime_names, 0..) |rid, name, i| {
        const bit: u32 = @as(u32, 1) << @intCast(i);
        const supported = compat.len == 0 or hasAgent(compat, rid);
        const on = supported and (s.provider_draft_agents & bit) != 0;
        const bw = @min(chips_avail_w, 13 + 6 + (try textWidth(c, name, 11.5, .medium)) + 20);
        if (x > chips_start_x and x + bw > head_r.right()) {
            const next_r = p.spacedRow(32, 8);
            x = chips_start_x;
            y = next_r.y;
        }
        const chip = rect(x, y, bw, 32);
        x += bw + 8;
        if (chip.intersect(p.view).isEmpty()) continue;
        const act = try c.control(w.childId(w.childId(key, 50), i), chip, supported);
        const chip_rad = w.ControlMetrics.radius(chip.h);
        if (!supported) {
            try c.border(chip, chip_rad, l.glassTint(c.palette, 0.30, 0.22), c.palette.border_subtle, 1 / c.scale);
        } else {
            if (!on) try l.choiceSurface(c, chip, act, false);
            try ui.liquid.latch(c, w.childId(w.childId(key, 50), i), chip, chip_rad, on, act);
        }
        try c.runtimeBrand(rid, rect(chip.x + 8, chip.y + 9.5, 13, 13), if (!supported) c.palette.text_subtle else null);
        try c.labelWeight(chip.inset(.{ .left = 26, .right = 6 }), name, 11.5, .medium, if (!supported) c.palette.text_subtle else if (on) c.palette.text else c.palette.text_muted, false);
        if (!supported and act.hovered and isAgyId(rid)) {
            const hover_age = c.now - c.hover_since;
            if (hover_age >= 0.35) {
                try w.tooltip(c, chip, s.local(
                    "AGY only uses its own OAuth account and does not support third-party custom providers.",
                    "AGY 仅支持自身 OAuth 登录，不支持三方自定义供应商。",
                ));
            } else {
                c.scheduleWake(0.35 - hover_age);
            }
        }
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

    try paintCustomModelToolbar(p, prov, cfg, .wizard);

    // Inline capability toggles + Delete for each custom model
    var del_idx: ?usize = null;
    for (s.provider_models_draft.items, 0..) |*entry, mi| {
        const mr = p.row(30);
        if (mr.intersect(p.view).isEmpty()) continue;
        const mkey = w.childId(w.childId(key, 80), mi);
        const del_w: f32 = 26;
        const cap_w: f32 = 54;
        const right_used: f32 = del_w + 3 * (cap_w + 4) + 60;
        const entry_title = try m.model_name.resolveDisplayName(c.temp(), entry.name, entry.id);
        try c.labelWeight(rect(mr.x, mr.y, @max(40, mr.w - right_used), 28), entry_title, 12, .medium, if (entry.enabled) c.palette.text else c.palette.text_subtle, false);
        var cx = mr.right() - right_used + 4;
        const en_in = try c.control(w.childId(mkey, 0), rect(cx, mr.y + 3, 50, 22), true);
        try w.badge(c, rect(cx, mr.y + 3, 50, 22), if (entry.enabled) s.local("On", "开") else s.local("Off", "关"), if (entry.enabled) .success else .neutral);
        if (en_in.clicked) {
            entry.enabled = !entry.enabled;
            c.requestFrame();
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
                c.requestFrame();
            }
            cx += cap_w + 4;
        }
        if ((try w.iconButton(c, w.childId(mkey, 9), rect(mr.right() - del_w, mr.y + 1, del_w, 26), .trash, .{})).clicked) {
            del_idx = mi;
        }
    }
    if (del_idx) |di| {
        _ = s.provider_models_draft.orderedRemove(di);
        c.requestFrame();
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
    const display_api = normalizeDisplayApi(cfg.api);
    const name_ed = try s.editor(w.childId(key, 6), cfg.name, false);
    const proto_ed = try s.editor(w.childId(key, 7), display_api, false);
    const url_ed = try s.editor(w.childId(key, 1), cfg.base_url, false);
    const key_ed = try s.editor(w.childId(key, 2), cfg.api_key, false);
    cfg.name = name_ed.text();
    cfg.api = normalizeDisplayApi(proto_ed.text());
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
    const sync = s.data.providerSync(cfg.id);
    const saving = prov.creating and sync.busy();
    const interactive = c.layer.interactive;
    if (saving) c.layer.interactive = false;
    defer c.layer.interactive = interactive;

    try p.beginSection();
    // Generous internal card padding (beginSection provides 16px horizontal inset and 0 vertical inset).
    p.pad(18);
    const saved_body = p.body;
    const extra_x: f32 = if (p.body.w >= 420) 6 else 0;
    p.body = p.body.inset(.symmetric(extra_x, 0));
    defer p.body = saved_body;

    // Top row of Config Card: Title + Enabled toggle (or Wizard 3-step indicator)
    if (prov.creating) {
        const steps = [_]m.Str{ s.local("Choose provider", "选择供应商"), s.local("Connect & test", "连接与测试"), s.local("Choose models", "选择模型") };
        const row = p.spacedRow(30, 14);
        var x = row.x;
        for (steps, 0..) |label, i| {
            const done = i < s.provider_wizard_step;
            const active_step = i == s.provider_wizard_step;
            const badge_lbl = if (done) label else try f.fmt("{d}. {s}", .{ i + 1, label });
            const width = @min((row.w - 40) / 3, (try textWidth(c, badge_lbl, 12, .medium)) + (if (done) @as(f32, 34) else 28));
            const tile = rect(x, row.y, width, 30);
            const step_id = w.childId(w.childId(key, 30), i);
            const base = if (c.palette.dark) alpha(white, 0.04) else alpha(c.palette.surface, 0.72);
            const ink = if (done) c.palette.success else if (active_step) c.palette.accent else c.palette.text_muted;
            const fill = if (done) c.palette.success_surface else if (active_step) c.palette.accent_surface else base;
            const edge = if (done) alpha(c.palette.success, 0.34) else if (active_step) alpha(c.palette.accent, 0.42) else c.palette.border_subtle;
            try c.border(tile, 15, fill, edge, 1 / c.scale);
            if (done) {
                try c.icon(.check, rect(tile.x + 10, tile.y + 9.5, 11, 11), ink);
                try c.labelWeight(tile.inset(.{ .left = 20, .right = 8 }), badge_lbl, 12, .medium, ink, true);
            } else {
                try c.labelWeight(tile, badge_lbl, 12, if (active_step) .semibold else .medium, ink, true);
            }
            _ = try c.control(step_id, tile, true);
            x = tile.right();
            if (i + 1 < steps.len) {
                try c.icon(.chevron_right, rect(x + 4, row.y + 9, 12, 12), c.palette.text_subtle);
                x += 20;
            }
        }
        try c.divider(rect(saved_body.x - 16, p.y, saved_body.w + 32, 1 / c.scale));
        p.pad(18);
    }

    if (s.provider_draft_enabled_key != key) {
        s.provider_draft_enabled_key = key;
        s.provider_draft_enabled = cfg.enabled;
    }
    const enabled_val = s.provider_draft_enabled orelse cfg.enabled;
    if (!prov.creating) {
        const head_r = p.spacedRow(28, 12);
        if (!head_r.intersect(p.view).isEmpty()) {
            const sw_w = w.ControlMetrics.switch_w;
            try c.labelWeight(rect(head_r.x, head_r.y, @max(40, head_r.w - 138), head_r.h), s.local("Connection & protocol", "连接与协议配置"), 13.5, .semibold, c.palette.text, false);
            const en_lbl = s.local("Enabled", "启用");
            const ew = try textWidth(c, en_lbl, 12, .medium);
            try c.label(rect(head_r.right() - sw_w - 10 - ew, head_r.y, ew, head_r.h), en_lbl, 12, c.palette.text_muted, false);
            if (try p.toggleAt(w.childId(key, 31), rect(head_r.right() - sw_w, head_r.y + (head_r.h - 24) / 2, sw_w, 24), enabled_val)) |v| {
                s.provider_draft_enabled = v;
                c.requestFrame();
            }
        }
        try c.divider(rect(saved_body.x - 16, p.y, saved_body.w + 32, 1 / c.scale));
        p.pad(14);
    }
    cfg.enabled = s.provider_draft_enabled orelse cfg.enabled;

    const display_api = normalizeDisplayApi(cfg.api);
    const protocols = [_]m.Str{ "openai-responses", "openai-completions", "anthropic-messages", "google-generative-ai", "multi", "jev", display_api };
    const protocol_count: usize = if (display_api.len > 0 and l.selected(&protocols, display_api) == 6) 7 else 6;
    const choices = protocols[0..protocol_count];
    var choice_labels_buf: [7]m.Str = undefined;
    for (choices, 0..) |api, idx| choice_labels_buf[idx] = protocolDisplayLabel(s, api);
    const choice_labels = choice_labels_buf[0..protocol_count];
    // A new provider's current values come from these editors. Keep their
    // binding source stable until a saved provider arrives from the daemon.
    const source: pcol.ProviderConfig = if (prov.creating) .{} else prov.config;
    const name_ed = try s.editor(w.childId(key, 6), source.name, false);
    const proto_ed = try s.editor(w.childId(key, 7), normalizeDisplayApi(source.api), false);
    const url_ed = try s.editor(w.childId(key, 1), source.base_url, false);
    const current_proto_idx = l.selected(choices, normalizeDisplayApi(proto_ed.text()));

    if (!prov.creating or s.provider_wizard_step <= 1) {
        if (p.body.w >= 460) {
            // Spacious 2-column form layout on a clean 4/8px vertical rhythm.
            const gap: f32 = 20;
            const col_w = (p.body.w - gap) / 2;

            const lbl1 = p.spacedRow(18, 6);
            if (!lbl1.intersect(p.view).isEmpty()) {
                try c.labelWeight(rect(lbl1.x, lbl1.y, col_w, 18), s.local("Name", "名称"), 12, .medium, c.palette.text_muted, false);
                try c.labelWeight(rect(lbl1.x + col_w + gap, lbl1.y, col_w, 18), s.local("Protocol", "协议"), 12, .medium, c.palette.text_muted, false);
            }
            const row1 = p.spacedRow(36, 16);
            if (!row1.intersect(p.view).isEmpty()) {
                _ = try w.textInput(c, w.childId(key, 6), rect(row1.x, row1.y, col_w, 36), name_ed, .{ .placeholder = s.local("Provider name", "供应商名称"), .font = .{ .px = 13 } });
                if (try l.choice(f, w.childId(key, 7), rect(row1.x + col_w + gap, row1.y, col_w, 36), choice_labels, current_proto_idx)) |i|
                    try selectProtocol(proto_ed, url_ed, choices[i]);
            }

            const lbl2 = p.spacedRow(18, 6);
            if (!lbl2.intersect(p.view).isEmpty()) {
                try c.labelWeight(rect(lbl2.x, lbl2.y, col_w, 18), s.tr(.base_url), 12, .medium, c.palette.text_muted, false);
                try c.labelWeight(rect(lbl2.x + col_w + gap, lbl2.y, col_w, 18), s.tr(.api_key), 12, .medium, c.palette.text_muted, false);
            }
            const row2 = p.spacedRow(36, 12);
            if (!row2.intersect(p.view).isEmpty()) {
                _ = try w.textInput(c, w.childId(key, 1), rect(row2.x, row2.y, col_w, 36), url_ed, .{ .placeholder = "https://…", .font = .{ .px = 13, .mono = true } });
                cfg.api_key = try password(f, w.childId(key, 2), rect(row2.x + col_w + gap, row2.y, col_w, 36), cfg.api_key);
            } else {
                cfg.api_key = (try s.editor(w.childId(key, 2), cfg.api_key, false)).text();
            }
        } else {
            // Narrow single-column stacked layout
            const nr = try p.flatRow(s.local("Name", "名称"), "", 240, 34, true);
            if (!nr.intersect(p.view).isEmpty()) _ = try w.textInput(c, w.childId(key, 6), nr, name_ed, .{ .placeholder = s.local("Provider name", "供应商名称"), .font = .{ .px = 12.5 } });
            if (try l.choice(f, w.childId(key, 7), try p.flatRow(s.local("Protocol", "协议"), "", 240, 34, true), choice_labels, current_proto_idx)) |i| try selectProtocol(proto_ed, url_ed, choices[i]);
            const ur = try p.flatRow(s.tr(.base_url), "", 240, 34, true);
            if (!ur.intersect(p.view).isEmpty()) _ = try w.textInput(c, w.childId(key, 1), ur, url_ed, .{ .placeholder = "https://…", .font = .{ .px = 12.5, .mono = true } });
            cfg.api_key = try password(f, w.childId(key, 2), try p.flatRow(s.tr(.api_key), "", 240, 34, false), cfg.api_key);
        }
    } else {
        cfg.api_key = (try s.editor(w.childId(key, 2), cfg.api_key, false)).text();
    }
    cfg.name = name_ed.text();
    cfg.api = proto_ed.text();
    cfg.base_url = url_ed.text();

    // Provider OAuth + Headers + Agent Bindings
    if (!prov.creating or s.provider_wizard_step == 1) {
        p.pad(6);
        try providerOAuthSection(p, prov, cfg.base_url);
        cfg.headers = try headersEditor(p, key, cfg.headers);
        cfg.agents = try agentBindingsRow(p, key, cfg);
        if (showsCodexToolImageCompat(cfg)) cfg.codex_tool_image_compat = try toolImageCompatRow(p, key, cfg);
    } else {
        cfg.agents = try agentsFromMask(c, if (s.provider_draft_agents_key == key) s.provider_draft_agents else maskFromAgents(cfg.agents orelse &.{}, cfg.api));
    }

    // Hidden form sections must still contribute to the final connection.
    if (prov.creating and s.provider_wizard_step != 1) {
        if (s.provider_header_synced == m.keyed(key, "hdr:0")) cfg.headers = try draftHeaders(s, c, key, null);
        if (s.provider_draft_image_compat_key == key) if (s.provider_draft_image_compat) |mode| {
            cfg.codex_tool_image_compat = mode.wire();
        };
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
        const footer_h: f32 = 54;
        _ = p.spacedRow(footer_h, 0);
        const bar = rect(p.view.x, p.view.bottom() - footer_h, p.view.w, footer_h);
        try c.box(bar, 0, c.palette.surface);
        try c.divider(rect(bar.x, bar.y, bar.w, 1));
        break :blk rect(p.body.x, bar.y + 11, p.body.w, 32);
    } else blk: {
        p.pad(8);
        try c.divider(rect(saved_body.x - 16, p.y, saved_body.w + 32, 1 / c.scale));
        p.pad(14);
        break :blk p.spacedRow(32, 0);
    };
    if (!action_r.intersect(p.view).isEmpty()) {
        if (prov.creating) {
            var left_x = action_r.x;
            if (s.provider_wizard_step > 0) {
                const back_lbl = s.local("Back", "上一步");
                const back_w = @max(@as(f32, 88), try l.buttonWidth(c, back_lbl, .arrow_left));
                _ = try l.glassButton(c, w.childId(key, 32), rect(left_x, action_r.y, back_w, 32), back_lbl, .arrow_left, true);
                left_x += back_w + 10;
            }
            if (s.provider_wizard_step < 2) {
                const next_lbl = s.local("Next", "下一步");
                const next_w = @max(@as(f32, 92), try l.buttonWidth(c, next_lbl, .arrow_right));
                _ = try l.glassButton(c, w.childId(key, 33), rect(left_x, action_r.y, next_w, 32), next_lbl, .arrow_right, true);
            }
            const save_lbl = if (saving) s.local("Saving…", "保存中…") else if (sync.phase == .save_failed) s.local("Retry", "重试") else s.tr(.save);
            const save_w = @min(action_r.w, @max(@as(f32, 88), try l.buttonWidth(c, save_lbl, .save)));
            const save_rect = rect(action_r.right() - save_w, action_r.y, save_w, 32);
            const save_tr = try l.ViewTransition.beginVertical(c, w.childId(key, id("provider.save.state")), @backingInt(sync.phase), save_rect, 6, 0.16, 0.14);
            if (try l.accentButtonState(c, w.childId(key, 5), save_rect, save_lbl, .save, true, saving)) {
                try f.emit(.{ .provider_save = cfg });
            }
            save_tr.finish(c);
        } else {
            const del_lbl = s.tr(.delete);
            const dw = @max(@as(f32, 84), try l.buttonWidth(c, del_lbl, .trash));
            if (try l.dangerGlassButton(c, w.childId(key, 8), rect(action_r.x, action_r.y, @min(dw, action_r.w), 32), del_lbl, .trash, true)) {
                s.setProviderConfirmDelete(cfg.id, m.fallback(cfg.name, cfg.id));
                c.requestFrame();
            }
        }
    }
    if (!pin_footer) p.pad(16);
    p.body = saved_body;
    try p.endSection();
    if (prov.creating and s.provider_wizard_step == 0) {
        p.pad(8);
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

fn fromRuntime(a: std.mem.Allocator, model: pcol.ModelInfo) !Model {
    const ctx = model.context_window orelse pcol.ContextWindowInfo{};
    const spd = serviceTierSpeed(model.service_tiers);
    return .{
        .key = model.id,
        .name = try m.model_name.resolveDisplayName(a, model.name, model.id),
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

fn fromProvider(a: std.mem.Allocator, model: pcol.CustomModelEntry) !Model {
    const spd = serviceTierSpeed(model.service_tiers);
    return .{
        .key = model.id,
        .name = try m.model_name.resolveDisplayName(a, model.name, model.id),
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

const protocolRuntimes = pcol.defaultProviderAgents;

const RuntimeChoices = struct {
    ids: [g.runtime_ids.len]m.Str = undefined,
    labels: [g.runtime_ids.len]m.Str = undefined,
    count: usize = 0,
};

fn collectProviderRuntimes(s: *const m.SettingsState, prov: Provider) RuntimeChoices {
    var out = RuntimeChoices{};
    if (pcol.isJevApi(prov.config.api)) return out;
    for (g.runtime_ids, g.runtime_names) |rid, label| {
        if (isAgyId(rid)) continue;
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
            if (isAgyId(rid) or !hasAgent(compatible, rid)) continue;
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
        // ONLY Codex OAuth is shared with other agents (enabled by default; all other OAuth logins stay isolated).
        if (m.equal(prov.config.id, "codex")) {
            for (codex_oauth_shared_agents) |shared_rid| {
                if (n < buf.len) {
                    buf[n] = shared_rid;
                    n += 1;
                }
            }
        }
        return buf[0..n];
    }
    if (!prov.builtin and pcol.isJevApi(prov.config.api)) return buf[0..0];
    const src = if (model.agents.len > 0)
        model.agents
    else if (prov.config.agents) |a|
        (if (a.len > 0) a else protocolRuntimes(prov.config.api))
    else
        protocolRuntimes(prov.config.api);
    for (src) |raw| {
        const cid = pcol.canonicalRuntimeId(raw);
        if (cid.len == 0 or isAgyId(cid) or n >= buf.len) continue;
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

fn hasDraftModel(s: *const m.SettingsState, model_id: m.Str) bool {
    for (s.provider_models_draft.items) |entry| {
        if (m.equal(entry.id, model_id)) return true;
    }
    return false;
}

fn importFetchedModel(s: *m.SettingsState, fm: pcol.CustomModelEntry) !void {
    if (hasDraftModel(s, fm.id)) return;
    const aa = ensureModelsArena(s);
    var cp = try cloneCustomModelEntry(aa, fm);
    if (m.model_name.looksLikeRawId(cp.name, fm.id)) cp.name = try m.model_name.resolveDisplayNameAlloc(aa, cp.name, fm.id);
    cp.enabled = true;
    try s.provider_models_draft.append(s.allocator, cp);
}

test "repeated model imports preserve the current draft" {
    const t = std.testing;
    var state = m.SettingsState.init(t.allocator);
    defer state.deinit();
    const model: pcol.CustomModelEntry = .{ .id = "example", .name = "Example", .enabled = false };
    try importFetchedModel(&state, model);
    try t.expect(state.provider_models_draft.items[0].enabled);
    state.provider_models_draft.items[0].enabled = false;
    try importFetchedModel(&state, model);
    try t.expectEqual(1, state.provider_models_draft.items.len);
    try t.expect(!state.provider_models_draft.items[0].enabled);
}

fn paintCustomModelToolbar(p: *l.Pane, prov: Provider, cfg: *pcol.ProviderConfig, layout: enum { wizard, cards }) !void {
    const f = p.f;
    const c = f.c;
    const s = f.s;
    const key = prov.key;

    const wizard = layout == .wizard;
    const button_h: f32 = if (wizard) 28 else 26;
    const bar = if (wizard) p.row(30) else p.spacedRow(28, 8);
    const has_fetched = s.data.fetched_models.len > 0 and (s.data.fetched_provider_id.len == 0 or std.ascii.eqlIgnoreCase(s.data.fetched_provider_id, prov.config.id));
    if (!bar.intersect(p.view).isEmpty()) {
        var x = bar.x;
        const add_lbl = s.local("Add model", "添加模型");
        const aw = @min(bar.w, try l.buttonWidth(c, add_lbl, .plus));
        if (try l.glassButton(c, w.childId(key, 60), rect(x, bar.y, aw, button_h), add_lbl, .plus, true)) {
            s.provider_add_model_open = !s.provider_add_model_open;
            c.requestFrame();
        }
        x += aw + 6;
        const en_lbl = s.local("Enable all", "全部启用");
        const ew = @min(bar.right() - x, try l.buttonWidth(c, en_lbl, null));
        if (ew > 36 and try l.glassButton(c, w.childId(key, 61), rect(x, bar.y, ew, button_h), en_lbl, null, s.provider_models_draft.items.len > 0)) {
            for (s.provider_models_draft.items) |*entry| entry.enabled = true;
            cfg.models = s.provider_models_draft.items;
            if (wizard) c.requestFrame() else try f.emit(.{ .provider_save = cfg.* });
        }
        x += ew + 6;
        const dis_lbl = s.local("Disable all", "全部停用");
        const dw = @min(bar.right() - x, try l.buttonWidth(c, dis_lbl, null));
        if (dw > 36 and try l.glassButton(c, w.childId(key, 62), rect(x, bar.y, dw, button_h), dis_lbl, null, s.provider_models_draft.items.len > 0)) {
            for (s.provider_models_draft.items) |*entry| entry.enabled = false;
            cfg.models = s.provider_models_draft.items;
            if (wizard) c.requestFrame() else try f.emit(.{ .provider_save = cfg.* });
        }
        x += dw + 6;
        var unimported: usize = 0;
        if (has_fetched) {
            for (s.data.fetched_models) |fm| {
                if (!hasDraftModel(s, fm.id)) unimported += 1;
            }
        }
        if (unimported > 0) {
            const imp_lbl = try f.fmt("{s} ({d})", .{ s.local("Import fetched", "导入拉取"), unimported });
            const iw = @min(bar.right() - x, try l.buttonWidth(c, imp_lbl, .download));
            if (iw > 36 and try l.glassButton(c, w.childId(key, 63), rect(x, bar.y, iw, button_h), imp_lbl, .download, true)) {
                s.provider_fetch_drawer_open = !s.provider_fetch_drawer_open;
                c.requestFrame();
            }
        }
    }

    if (s.provider_add_model_open) {
        if (!wizard) try p.beginSection();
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
            if (try l.accentButton(c, w.childId(key, 74), rect(r2.right() - 84, r2.y, 84, 30), s.local("Add", "添加"), .plus, trimmed_id.len > 0 and !hasDraftModel(s, trimmed_id))) {
                const aa = ensureModelsArena(s);
                const ctx_val = std.fmt.parseInt(i64, std.mem.trim(u8, ctx_ed.text(), " \t"), 10) catch 128_000;
                const max_val = std.fmt.parseInt(i64, std.mem.trim(u8, max_ed.text(), " \t"), 10) catch 16_384;
                const dname = std.mem.trim(u8, mname_ed.text(), " \t");
                try s.provider_models_draft.append(s.allocator, .{
                    .id = try aa.dupe(u8, trimmed_id),
                    .name = try m.model_name.resolveDisplayNameAlloc(aa, dname, trimmed_id),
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
                if (wizard) c.requestFrame() else try f.emit(.{ .provider_save = cfg.* });
            }
        }
        if (!wizard) try p.endSection();
    }

    if (s.provider_fetch_drawer_open and has_fetched) {
        if (!wizard) try p.beginSection();
        const cap_r = p.spacedRow(20, 4);
        if (!cap_r.intersect(p.view).isEmpty()) {
            try c.labelWeight(cap_r, s.local("Fetched models ready to import into this provider:", "已拉取到以下模型，可导入当前供应商："), 11.5, .medium, c.palette.text_muted, false);
        }
        const imp_all = p.row(28);
        if (!imp_all.intersect(p.view).isEmpty() and try l.glassButton(c, w.childId(key, 75), rect(imp_all.x, imp_all.y, @min(imp_all.w, 150), 28), s.local("Import all", "全部导入"), .download, true)) {
            for (s.data.fetched_models) |fm| try importFetchedModel(s, fm);
            s.provider_fetch_drawer_open = false;
            s.provider_fetch_show_all = false;
            cfg.models = s.provider_models_draft.items;
            if (wizard) c.requestFrame() else try f.emit(.{ .provider_save = cfg.* });
        }
        const imp_lbl = s.local("Import", "导入");
        const imp_w = try l.buttonWidth(c, imp_lbl, .plus);
        const fetched = s.data.fetched_models;
        const shown = if (s.provider_fetch_show_all) fetched.len else @min(fetched.len, fetched_preview);
        for (fetched[0..shown], 0..) |fm, fi| {
            const fr = p.row(28);
            if (fr.intersect(p.view).isEmpty()) continue;
            const fm_title = try m.model_name.resolveDisplayName(c.temp(), fm.name, fm.id);
            try c.label(rect(fr.x, fr.y, @max(40, fr.w - imp_w - 8), 28), fm_title, 12, c.palette.text, false);
            if (try l.glassButton(c, w.childId(w.childId(key, 76), fi), rect(fr.right() - imp_w, fr.y, imp_w, 26), imp_lbl, .plus, !hasDraftModel(s, fm.id))) {
                try importFetchedModel(s, fm);
                cfg.models = s.provider_models_draft.items;
                if (wizard) c.requestFrame() else try f.emit(.{ .provider_save = cfg.* });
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
        if (!wizard) try p.endSection();
    }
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
    model_index: ?usize = null,
    /// True when this card comes from a custom provider (standalone or merged OpenCode Go inside OpenCode 2).
    from_custom: bool = false,
};

const CardEditAction = enum { none, updated, deleted };

fn paintCapToggleTile(c: *w.UiContext, key: u64, r: w.Rect, icon_id: w.IconId, tone: CapTone, active: bool, tip: m.Str) !bool {
    const pal = c.palette;
    const hit = try c.control(key, r, true);
    const press = try w.ButtonPress.begin(c, key, hit);
    const amount = try ui.liquid.selectedAmount(c, key, active);
    const ht = try c.tweenInteractive(w.childId(key, 777), if (hit.hovered and c.pressed == null) 1.0 else 0.0, 0.13, .disclosureOpen);
    if (active) {
        try capIconTile(c, r, icon_id, tone);
        if (ht > 0.005) try c.border(r, 6, alpha(white, (if (pal.dark) @as(f32, 0.08) else 0.25) * ht), alpha(pal.border_strong, pal.border_strong[3] * ht), 1 / c.scale);
    } else {
        const rest_bg = if (pal.dark) alpha(white, 0.03) else alpha(pal.surface, 0.45);
        const bg = ui.theme.mixSurface(rest_bg, ui.glass.glassHoverBg(pal), ht);
        const bd = ui.theme.mix(pal.border_subtle, pal.border, ht);
        try c.border(r, 6, bg, bd, 1 / c.scale);
        const isz: f32 = 12.5;
        const fg = ui.theme.mix(alpha(pal.text_subtle, 0.48), pal.text_muted, ht);
        try c.icon(icon_id, rect(r.x + (r.w - isz) / 2, r.y + (r.h - isz) / 2, isz, isz), fg);
    }
    if (amount > 0.001 and amount < 0.999) try ui.glass.paintControlLens(c, r, 6, 4 * amount * (1 - amount), 2 * amount - 1, amount);
    try press.lens(c, r, 6, 0);
    press.apply(c, r);
    if (hit.focused and c.focus_visible) try c.border(r, 6, @splat(0), pal.focus, 1 / c.scale);
    if (hit.hovered and tip.len > 0) {
        const hover_age = c.now - c.hover_since;
        if (hover_age >= 0.4) try w.tooltip(c, r, tip) else c.scheduleWake(0.4 - hover_age);
    }
    return hit.clicked;
}

const ModelCardSlot = struct {
    card_r: w.Rect = .{},
    rel_r: w.Rect = .{},
    target: m.Str = "",
    in_view: bool = false,
    can_select: bool = false,
    editable: bool = false,
    card_in: w.Interaction = .{},
    del_r: w.Rect = .{},
    del_in: w.Interaction = .{},
    en_r: w.Rect = .{},
    en_in: w.Interaction = .{},
    fp_r: w.Rect = .{},
    fp_in: w.Interaction = .{},
    can_fingerprint: bool = false,
    star_r: w.Rect = .{},
    star_in: w.Interaction = .{},
    effort_r: w.Rect = .{},
    effort_in: w.Interaction = .{},
    effort_txt: m.Str = "",
    hovered: bool = false,
};

fn prepareModelCard(p: *l.Pane, prov: Provider, target: m.Str, item: CardModelItem, card_r: w.Rect, rel_r: w.Rect) !ModelCardSlot {
    const f = p.f;
    const c = f.c;
    const s = f.s;
    const model = item.model;
    const mid = item.mid;
    const editable = item.from_custom and item.model_index != null;
    const card_prov: Provider = if (item.from_custom) (prov.customProvider() orelse prov) else prov;
    const is_codex_builtin = !item.from_custom and prov.builtin and m.equal(prov.config.id, "codex") and (if (prov.runtime) |rt| (if (rt.Account) |acc| acc.logged_in else false) else false);
    const can_fingerprint = (editable and !pcol.isJevApi(card_prov.config.api) and !model.is_group) or is_codex_builtin;
    const can_select = item.available and model.enabled;
    const in_view = !card_r.intersect(p.view).isEmpty();
    var slot = ModelCardSlot{
        .card_r = card_r,
        .rel_r = rel_r,
        .target = target,
        .in_view = in_view,
        .can_select = can_select,
        .editable = editable,
        .can_fingerprint = can_fingerprint,
    };
    if (!in_view) return slot;

    // Register main card hit target FIRST, then top-right / middle-right child controls ON TOP.
    slot.card_in = try c.control(mid, card_r, can_select);

    const inner_right = card_r.right() - 12;
    var ctrl_right = inner_right;
    if (editable) {
        slot.del_r = rect(ctrl_right - 20, card_r.y + 11, 20, 20);
        slot.del_in = try c.control(w.childId(mid, 5), slot.del_r, true);
        ctrl_right = slot.del_r.x - 4;

        const en_lbl = if (model.enabled) s.local("On", "开") else s.local("Off", "关");
        const en_w = @max(@as(f32, 28), (try textWidth(c, en_lbl, 10.5, .medium)) + 14);
        slot.en_r = rect(ctrl_right - en_w, card_r.y + 11, en_w, 20);
        slot.en_in = try c.control(w.childId(mid, 4), slot.en_r, true);
        ctrl_right = slot.en_r.x - 4;
    }

    if (can_fingerprint) {
        slot.fp_r = rect(ctrl_right - 20, card_r.y + 11, 20, 20);
        slot.fp_in = try c.control(w.childId(mid, 6), slot.fp_r, true);
        ctrl_right = slot.fp_r.x - 4;
    }

    // Favorite star button (always registered at childId(mid, 0) for toggle_favorite_model!)
    slot.star_r = rect(ctrl_right - 20, card_r.y + 11, 20, 20);
    slot.star_in = try c.control(w.childId(mid, 0), slot.star_r, true);

    // Middle-right compact Liquid Glass effort selector pill (childId(mid, 1)) when selected & supported
    const show_effort_pill = item.selected and can_select and model.efforts.len > 0;
    const effort_txt = if (show_effort_pill) effortLabel(s, item.effort) else "";
    if (show_effort_pill and effort_txt.len > 0) {
        const ew = @min(118, (try textWidth(c, effort_txt, 11.5, .medium)) + 26);
        slot.effort_r = rect(inner_right - ew, card_r.y + 49, ew, 23);
        slot.effort_in = try c.control(w.childId(mid, 1), slot.effort_r, true);
        slot.effort_txt = effort_txt;
    }

    slot.hovered = slot.card_in.hovered or slot.star_in.hovered or slot.fp_in.hovered or slot.effort_in.hovered or slot.en_in.hovered or slot.del_in.hovered;
    return slot;
}

fn paintModelCardSurface(p: *l.Pane, item: CardModelItem, slot: *const ModelCardSlot, face_opacity: f32, suppress_selected_surface: bool) !void {
    if (!slot.in_view) return;
    const c = p.f.c;
    const pal = c.palette;
    const model = item.model;
    const mid = item.mid;
    const card_r = slot.card_r;
    const is_selected_card = item.selected and model.enabled;
    const card_ht = try c.tweenInteractive(w.childId(mid, 777), if (slot.hovered and !is_selected_card and c.pressed == null) 1.0 else 0.0, 0.13, .disclosureOpen);

    if (!model.enabled) {
        const muted_bg = ui.theme.surfaceFor(pal, .inset);
        try c.border(card_r, 12, muted_bg, pal.border_subtle, 1 / c.scale);
        if (card_ht > 0.005) try l.hoverGlassAlpha(c, card_r, 12, card_ht * 0.75);
        return;
    }

    const op = std.math.clamp(face_opacity, 0, 1);
    if (op > 0.005) {
        const first = c.scene.items.items.len;
        const clips = c.scene.clips.items.len;
        try l.glassCard(c, card_r);
        if (card_ht > 0.005) {
            var sh = c.pixels(card_r);
            sh[1] += 2 * c.scale;
            try c.scene.shadow(sh, 12 * c.scale, alpha(ui.theme.hex(0x121c2a), (if (pal.dark) @as(f32, 0.28) else 0.06) * card_ht), 7 * c.scale, c.pixels(card_r), false);
            try l.hoverGlassAlpha(c, card_r, 12, card_ht);
        }
        if (op < 0.995) c.scene.applyPoseAndOpacity(first, clips, 0, 0, 1, 1, 0, 0, op);
    }

    if (!suppress_selected_surface and is_selected_card) {
        const sel_t = try c.tweenInteractive(w.childId(mid, 780), 1.0, 0.22, .disclosureOpen);
        if (sel_t > 0.005) try paintLiquidSelectedModelCard(c, card_r, 12, sel_t, .{});
    }
}

fn paintModelCardContent(p: *l.Pane, prov: Provider, item: CardModelItem, slot: *const ModelCardSlot, active_selected: bool) !CardEditAction {
    if (!slot.in_view) return .none;
    const f = p.f;
    const c = f.c;
    const s = f.s;
    const pal = c.palette;
    const model = item.model;
    const mid = item.mid;
    const card_r = slot.card_r;
    const card_prov: Provider = if (item.from_custom) (prov.customProvider() orelse prov) else prov;
    var edit_action: CardEditAction = .none;

    const pad_x: f32 = 12;
    const inner_x = card_r.x + pad_x;
    const inner_right = card_r.right() - pad_x;
    const is_selected_card = active_selected and model.enabled;
    const sel_t = try c.tweenInteractive(w.childId(mid, 780), if (is_selected_card) 1.0 else 0.0, 0.22, .disclosureOpen);
    const card_light = try ui.liquid.surfaceLight(
        c,
        w.childId(mid, 781),
        card_r,
        slot.can_select and (slot.card_in.down or slot.card_in.clicked),
        slot.can_select and slot.card_in.pressed,
        if (c.pointer.x >= 0) c.pointer else .{ .x = card_r.x + card_r.w * 0.5, .y = card_r.y + card_r.h * 0.5 },
        true,
    );
    if (card_light.active() and ui.liquid.optics(c)) try ui.glass.paintPressLight(c, card_r, 12, card_light);
    if (slot.card_in.focused and c.focus_visible) try c.border(card_r, 12, @splat(0), pal.focus, 1.5 / c.scale);

    // 3. Top Header Row: 28x28 crystal brand icon tile + 13.5px semibold Title + 11px mono ID + [Default] + Star + [On/Off] + [Trash]
    const icon_r = rect(inner_x, card_r.y + 12, 28, 28);
    const base_tile_fill = if (pal.dark) alpha(white, 0.06) else alpha(pal.surface, 0.78);
    const sel_tile_fill = if (pal.dark) alpha(white, 0.11) else alpha(white, 0.92);
    const tile_fill = mix(base_tile_fill, sel_tile_fill, sel_t);
    const tile_edge = mix(pal.border_subtle, alpha(pal.accent, if (pal.dark) 0.34 else 0.24), sel_t);
    try c.border(icon_r, 8, tile_fill, tile_edge, 1 / c.scale);
    const brand_slug = rich.ai_logo.catalogModelBrandSlug(m.fallback(card_prov.config.id, slot.target), item.qualified, model.name);
    try c.brandSlug(brand_slug, l.centered(icon_r, 15.5, 15.5), null);

    // Top-right badges & controls
    if (slot.editable) {
        if (slot.del_in.hovered or slot.del_in.pressed or (slot.del_in.focused and c.focus_visible)) try ui.glass.paintLiquidButton(c, slot.del_r, slot.del_r.h / 2, .danger, slot.del_in.hovered, slot.del_in.pressed, slot.del_in.focused, false, 0, 0, .{});
        try c.icon(.trash, rect(slot.del_r.x + 3.75, slot.del_r.y + 3.75, 12.5, 12.5), if (slot.del_in.hovered or slot.del_in.focused) ui.glass.buttonInk(pal, .danger, false) else alpha(pal.icon_muted, if (slot.hovered) 0.85 else 0.50));
        if (slot.del_in.hovered) {
            const hover_age = c.now - c.hover_since;
            if (hover_age >= 0.4) try w.tooltip(c, slot.del_r, s.local("Delete model", "删除模型")) else c.scheduleWake(0.4 - hover_age);
        }
        if (slot.del_in.clicked) edit_action = .deleted;

        const en_lbl = if (model.enabled) s.local("On", "开") else s.local("Off", "关");
        const en_bg = if (model.enabled) pal.success_surface else if (slot.en_in.hovered) ui.glass.glassHoverBg(pal) else pal.surface;
        const en_bd = if (model.enabled) alpha(pal.success, if (slot.en_in.hovered) 0.50 else 0.28) else pal.border_subtle;
        const en_fg = if (model.enabled) pal.success else pal.text_subtle;
        try c.border(slot.en_r, 6, en_bg, en_bd, 1 / c.scale);
        try c.labelWeight(slot.en_r, en_lbl, 10.5, .medium, en_fg, true);
        if (slot.en_in.hovered) {
            const hover_age = c.now - c.hover_since;
            if (hover_age >= 0.4) try w.tooltip(c, slot.en_r, if (model.enabled) s.local("Disable model", "停用模型") else s.local("Enable model", "启用模型")) else c.scheduleWake(0.4 - hover_age);
        }
        if (slot.en_in.clicked) {
            s.provider_models_draft.items[item.model_index.?].enabled = !model.enabled;
            edit_action = .updated;
        }
    }

    if (slot.can_fingerprint) {
        const show_fp = slot.hovered or slot.fp_in.hovered or slot.fp_in.focused;
        if (show_fp) {
            _ = try l.hoverGlassTween(c, w.childId(mid, 779), slot.fp_r, 6, slot.fp_in.hovered or slot.fp_in.pressed);
            try c.icon(
                .radar,
                rect(slot.fp_r.x + 3.5, slot.fp_r.y + 3.5, 13, 13),
                if (slot.fp_in.hovered or slot.fp_in.focused) pal.accent else alpha(pal.icon_muted, 0.72),
            );
        }
        if (slot.fp_in.hovered) {
            const hover_age = c.now - c.hover_since;
            if (hover_age >= 0.4) try w.tooltip(c, slot.fp_r, s.local("Model fingerprint detection", "模型指纹检测")) else c.scheduleWake(0.4 - hover_age);
        }
        if (slot.fp_in.clicked) {
            const is_codex = !item.from_custom and prov.builtin and m.equal(prov.config.id, "codex");
            try m.fingerprint_modal.open(f, .{
                .provider = if (is_codex) .{ .id = "codex_oauth" } else card_prov.config,
                .model = model.key,
                .effort = item.effort,
                .codex_oauth = is_codex,
            });
        }
    }

    const show_star = item.fav or slot.hovered or slot.star_in.hovered or slot.star_in.focused;
    var top_right_x = if (show_star or slot.editable or slot.can_fingerprint) slot.star_r.x - 4 else inner_right;
    if (show_star) {
        _ = try l.hoverGlassTween(c, w.childId(mid, 778), slot.star_r, 6, slot.star_in.hovered or slot.star_in.pressed);
        try c.icon(
            if (item.fav) .star_filled else .star,
            rect(slot.star_r.x + 3.5, slot.star_r.y + 3.5, 13, 13),
            if (item.fav) pal.accent2 else alpha(pal.icon_muted, if (slot.star_in.hovered) 0.95 else 0.65),
        );
    }
    if (sel_t > 0.02 and model.enabled) {
        const def_lbl = s.local("Default", "默认");
        const dw = (try textWidth(c, def_lbl, 10.5, .semibold)) + 22;
        if (top_right_x - dw > icon_r.right() + 40) {
            const b_first = c.scene.items.items.len;
            const b_clips = c.scene.clips.items.len;
            _ = try defaultGlassPill(c, top_right_x - dw, card_r.y + 12, def_lbl);
            if (sel_t < 0.995) c.scene.applyPoseAndOpacity(b_first, b_clips, 0, (1.0 - sel_t) * 3.0 * c.scale, 1, 1, 0, 0, sel_t);
            top_right_x -= dw + 6;
        }
    }

    const title_x = icon_r.right() + 10;
    const title_w = @max(10, top_right_x - title_x);
    const title_color = if (!model.enabled) pal.text_subtle else pal.text;
    try c.labelWeight(rect(title_x, card_r.y + 10, title_w, 18), m.fallback(model.name, model.key), 13.5, .semibold, title_color, false);
    try c.labelStyled(rect(title_x, card_r.y + 27, @max(10, top_right_x - title_x), 15), model.key, .{
        .px = 11,
        .mono = true,
        .color = pal.text_subtle,
    });

    // 4. Middle Row (y + 49): Compact 24x24 semantic capability icon tiles (clickable toggles on custom providers!)
    var cx = inner_x;
    const cy = card_r.y + 49;
    if (model.is_group) {
        try capIconTile(c, rect(cx, cy, 24, 24), .shuffle, .info);
        cx += 29;
    }
    if (slot.editable) {
        const entry = &s.provider_models_draft.items[item.model_index.?];
        const reason_tip = if (entry.reasoning) s.local("Reasoning: On", "深度思考：已开启") else s.local("Reasoning: Off", "深度思考：已关闭");
        if (try paintCapToggleTile(c, w.childId(mid, 10), rect(cx, cy, 24, 24), .brain, .primary, entry.reasoning, reason_tip)) {
            entry.reasoning = !entry.reasoning;
            edit_action = .updated;
        }
        cx += 29;
        const vision_tip = if (entry.input_images) s.local("Vision: On", "视觉理解：已开启") else s.local("Vision: Off", "视觉理解：已关闭");
        if (try paintCapToggleTile(c, w.childId(mid, 11), rect(cx, cy, 24, 24), .eye, .accent, entry.input_images, vision_tip)) {
            entry.input_images = !entry.input_images;
            edit_action = .updated;
        }
        cx += 29;
        const tools_on = entry.tool_calling orelse false;
        const tools_tip = if (tools_on) s.local("Tool calling: On", "工具调用：已开启") else s.local("Tool calling: Off", "工具调用：已关闭");
        if (try paintCapToggleTile(c, w.childId(mid, 12), rect(cx, cy, 24, 24), .wrench, .success, tools_on, tools_tip)) {
            entry.tool_calling = !tools_on;
            edit_action = .updated;
        }
        cx += 29;
    } else {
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
    }
    if (model.ultrafast) {
        try capIconTile(c, rect(cx, cy, 24, 24), .rocket, .warning);
        cx += 29;
    } else if (model.fast) {
        try capIconTile(c, rect(cx, cy, 24, 24), .zap, .warning);
        cx += 29;
    }

    if (!slot.effort_r.isEmpty() and is_selected_card) {
        const ef_key = w.childId(mid, 1);
        const ef_press = try w.ButtonPress.begin(c, ef_key, slot.effort_in);
        const ef_rad = slot.effort_r.h * 0.5;
        const menu_open = s.menu == w.childId(mid, 2);
        try ui.glass.paintLiquidButtonEx(
            c,
            slot.effort_r,
            ef_rad,
            .subtle,
            slot.effort_in.hovered or menu_open,
            slot.effort_in.pressed or menu_open,
            slot.effort_in.focused,
            false,
            if (menu_open) 1 else ef_press.hover,
            ef_press.lean(c, slot.effort_r),
            std.math.clamp(ef_press.amount, 0, 1),
            ef_press.light,
        );
        const ef_ink = ui.glass.buttonInk(pal, .subtle, false);
        try c.labelWeight(rect(slot.effort_r.x + 8, slot.effort_r.y, @max(0, slot.effort_r.w - 22), slot.effort_r.h), slot.effort_txt, 11, .medium, ef_ink, true);
        try c.icon(.chevron_down, rect(slot.effort_r.right() - 14.5, slot.effort_r.y + (slot.effort_r.h - 9.5) * 0.5, 9.5, 9.5), alpha(ef_ink, 0.72));
        ef_press.apply(c, slot.effort_r);
    }

    // 5. Bottom Footer Row (separated by 1px subtle hairline at y + 78)
    const div_y = card_r.y + 78;
    try c.divider(rect(inner_x, div_y, inner_right - inner_x, 1 / c.scale));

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
    const card_agents = resolveCardAgents(s, card_prov, model, &agent_buf);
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

    // 6. Child control interactions (card selection & 2D drag-to-select are coordinated by the grid lens)
    if (slot.star_in.clicked) {
        try f.emit(.{ .toggle_favorite_model = if (item.available) item.pick else .{ .provider = card_prov.config.id, .model = model.key } });
        c.requestFrame();
    }
    const menu_key = w.childId(mid, 2);
    if (slot.effort_in.clicked and slot.can_select and model.efforts.len > 0) {
        s.menu = menu_key;
        c.requestFrame();
    }
    if (s.menu == menu_key and model.efforts.len > 0) {
        const labels = try c.temp().alloc(m.Str, model.efforts.len);
        for (model.efforts, labels) |value, *label| label.* = effortLabel(s, value);
        var open = true;
        const anchor = if (!slot.effort_r.isEmpty()) slot.effort_r else rect(inner_right - 90, card_r.y + 49, 90, 23);
        const res = try w.contextMenu(c, menu_key, anchor, labels, l.selected(model.efforts, item.effort), &open);
        if (!open) s.menu = null;
        if (res.changed) {
            var updated = item.pick;
            updated.effort = model.efforts[res.index];
            try saveDefault(f, updated);
            c.requestFrame();
        }
    }
    return edit_action;
}

fn catalog(p: *l.Pane, prov: Provider, draft_cfg: *pcol.ProviderConfig, fill_height: bool) !void {
    const f = p.f;
    const s = f.s;
    const c = f.c;
    const pal = c.palette;
    const custom_prov = prov.customProvider();

    // Resolve target runtimes for default model routing (built-in runtime vs attached/standalone custom provider)
    const rt_choices = if (custom_prov) |cp| collectProviderRuntimes(s, cp) else RuntimeChoices{};
    const builtin_target: m.Str = if (prov.builtin) prov.config.id else "";
    var custom_target: m.Str = "";
    var rt_index: usize = 0;
    var rt_ed: ?*m.Editor = null;
    if (custom_prov) |cp| if (rt_choices.count > 0) {
        const pref_rt = if (prov.builtin and hasAgent(rt_choices.ids[0..rt_choices.count], prov.config.id))
            m.fallback(s.prefs.LastRuntime, prov.config.id)
        else
            s.prefs.LastRuntime;
        const ed = try s.editor(w.childId(cp.key, 11), rt_choices.ids[l.selected(rt_choices.ids[0..rt_choices.count], pref_rt)], false);
        rt_ed = ed;
        rt_index = l.selected(rt_choices.ids[0..rt_choices.count], ed.text());
        custom_target = rt_choices.ids[rt_index];
    };
    const primary_target: m.Str = if (prov.builtin) builtin_target else custom_target;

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
    var chip_tiles: [filters.len]w.Rect = undefined;
    var chip_ids: [filters.len]u64 = undefined;
    var chip_inputs: [filters.len]w.Interaction = @splat(.{});
    for (filters, 0..) |flt, i| {
        const tw = try textWidth(c, flt.label, 11.5, w.numericWeight(600));
        const iw: f32 = if (flt.icon != null) 12 + 5 else 0;
        const cw = @min(filter_row.w, tw + iw + 18);
        if (fx > filter_row.x and fx + cw > filter_row.right()) {
            filter_row = p.spacedRow(26, 8);
            fx = filter_row.x;
        }
        chip_tiles[i] = rect(fx, filter_row.y, cw, 26);
        chip_ids[i] = w.childId(id("models.capability"), i);
        fx += cw + w.ControlMetrics.glass_gap;
    }
    const prev_cap = @min(s.capability_filter, filters.len - 1);
    const cap_choice = try ui.liquid.choose(c, id("models.capability.strip"), &chip_tiles, prev_cap, .{
        .bar = true,
        .ids = &chip_ids,
        .hits = &chip_inputs,
    });
    if (cap_choice.activated) {
        if (cap_choice.changed) {
            s.capability_filter = cap_choice.index;
        } else if (prev_cap != 0 and chip_inputs[prev_cap].clicked) {
            s.capability_filter = 0;
        }
        c.requestFrame();
    }
    const active_cap = if (cap_choice.activated) @min(s.capability_filter, filters.len - 1) else cap_choice.index;
    const cap_rad: f32 = 13;
    var cap_lens = cap_choice.lens;
    cap_lens.track_bounds = null;
    const cap_raised = cap_lens.raised(c);
    const cap_rest_k = 1 - cap_raised;
    for (chip_tiles, chip_inputs, 0..) |chip, input, ci| {
        if (chip.intersect(p.view).isEmpty()) continue;
        const face = 1 - cap_lens.coverage(chip) * cap_rest_k;
        if (face <= 0.005) continue;
        const first = c.scene.items.items.len;
        const clip = c.scene.clips.items.len;
        const bg = if (pal.dark) alpha(white, 0.05) else alpha(white, 0.72);
        try c.border(chip, cap_rad, bg, pal.border, 1 / c.scale);
        _ = try l.hoverGlassTween(c, w.childId(id("models.capability.hover"), ci), chip, cap_rad, input.hovered and c.pressed == null);
        if (face < 1) c.scene.applyPoseAndOpacity(first, clip, 0, 0, 1, 1, 0, 0, face);
    }
    if (cap_rest_k > 0.01 and !cap_lens.bounds.intersect(p.view).isEmpty()) {
        try cap_lens.paintRest(c, cap_lens.bounds, cap_rad, 1);
    }
    for (filters, chip_tiles, chip_inputs, 0..) |flt, chip, input, i| {
        if (chip.intersect(p.view).isEmpty()) continue;
        const active = active_cap == i;
        if (input.focused and c.focus_visible) try ui.glass.buttonFocus(c, chip, cap_rad);
        const ink = if (active or input.hovered) pal.text else pal.text_muted;
        const weight = if (active) w.numericWeight(600) else w.numericWeight(540);
        if (flt.icon) |ic| {
            const tw = @min(@max(0, chip.w - 35), try textWidth(c, flt.label, 11.5, weight));
            const start_x = chip.x + (chip.w - (12 + 5 + tw)) * 0.5;
            try c.icon(ic, rect(start_x, chip.y + (chip.h - 12) / 2, 12, 12), ink);
            try c.labelWeight(rect(start_x + 17, chip.y, tw + 1, chip.h), flt.label, 11.5, weight, ink, false);
        } else {
            try c.labelWeight(chip, flt.label, 11.5, weight, ink, true);
        }
    }
    if (!cap_lens.bounds.intersect(p.view).isEmpty()) {
        try cap_lens.paintTravelOverlay(c, cap_lens.bounds, cap_rad, 1);
    }

    // Sync live editable custom models draft before rendering toolbar + cards.
    if (custom_prov) |cp| {
        try syncModelsDraft(s, cp.key, cp.config.models orelse &.{});
        try paintCustomModelToolbar(p, cp, draft_cfg, .cards);
    }

    // Gather & filter visible models using the updated search query and capability filter
    const names = try Query.init(c.temp(), query.text());
    const runtimes = if (prov.runtime) |rt| rt.Models orelse &.{} else &.{};
    const custom_models = if (custom_prov != null) s.provider_models_draft.items else &.{};
    const chosen = s.data.selected_model;
    const legacy_custom = configuredProvider(&s.data, chosen.provider);
    const last_runtime = if (legacy_custom) s.prefs.LastRuntime else m.fallback(chosen.provider, s.prefs.LastRuntime);

    var total_count: usize = 0;
    var visible: std.ArrayList(CardModelItem) = .empty;

    const builtin_rt = prov.runtime orelse pcol.RuntimeInfo{};
    const builtin_acc = builtin_rt.Account orelse pcol.AccountInfo{};
    const builtin_expired = prov.builtin and runtimeAccountExpired(builtin_target, builtin_rt);
    const custom_oauth_expired = if (custom_prov) |cp| pcol.providerOAuthExpired(cp.config, s.data.provider_oauth) else false;

    if (prov.builtin) {
        const cfg = if (s.data.settings.runtimes) |map| map.map.get(builtin_target) orelse pcol.RuntimeConfig{} else pcol.RuntimeConfig{};
        const same_runtime = builtin_target.len > 0 and m.equal(pcol.canonicalRuntimeId(last_runtime), builtin_target);
        const prefer_last = same_runtime and chosen.model.len > 0 and (!configuredProvider(&s.data, builtin_target) or cfg.model.len == 0);
        for (runtimes) |rt_model| {
            if (custom_prov != null and rt_model.custom_provider_id.len > 0) continue;
            if (!runtimeModelVisible(builtin_target, builtin_rt, rt_model)) continue;
            total_count += 1;
            const model = try fromRuntime(c.temp(), rt_model);
            if (!names.matches(model.name) and !matches(model.key, query.text())) continue;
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
            const qualified = model.key;
            const available = builtin_target.len > 0 and (model.agents.len == 0 or hasAgent(model.agents, builtin_target));
            const selected = if (prefer_last)
                m.equal(chosen.model, qualified)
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
                if ((m.equal(v.provider, builtin_target) and m.equal(v.model, qualified)) or (m.equal(v.provider, prov.config.id) and m.equal(v.model, model.key))) {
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
                .pick = .{ .provider = builtin_target, .model = qualified, .effort = effort },
                .fav = fav,
                .model_index = null,
                .from_custom = false,
            });
        }
    }

    if (if (custom_oauth_expired) null else custom_prov) |cp| {
        const cfg = if (s.data.settings.runtimes) |map| map.map.get(custom_target) orelse pcol.RuntimeConfig{} else pcol.RuntimeConfig{};
        const same_runtime = custom_target.len > 0 and m.equal(pcol.canonicalRuntimeId(last_runtime), custom_target);
        const prefer_last = same_runtime and chosen.model.len > 0 and (!configuredProvider(&s.data, custom_target) or cfg.model.len == 0);
        total_count += custom_models.len;
        for (custom_models, 0..) |cm, i| {
            const model = try fromProvider(c.temp(), cm);
            if (!names.matches(model.name) and !matches(model.key, query.text())) continue;
            const include = switch (s.capability_filter) {
                1 => model.reasoning,
                2 => model.vision,
                3 => model.tools,
                4 => model.tokens >= 200_000,
                5 => model.fast or model.ultrafast,
                else => true,
            };
            if (!include) continue;
            const mid = modelId(cp.key, model.key);
            const qualified = routedModel(&s.data, cp.config.id, model.key, custom_target) orelse try f.fmt("{s}/{s}", .{ cp.config.id, model.key });
            const available = custom_target.len > 0 and (model.agents.len == 0 or hasAgent(model.agents, custom_target));
            const legacy_match = m.equal(chosen.provider, cp.config.id) and m.equal(chosen.model, model.key);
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
                if ((m.equal(v.provider, custom_target) and m.equal(v.model, qualified)) or (m.equal(v.provider, cp.config.id) and m.equal(v.model, model.key))) {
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
                .pick = .{ .provider = custom_target, .model = qualified, .effort = effort },
                .fav = fav,
                .model_index = i,
                .from_custom = true,
            });
        }
    }

    // Paint exact "模型列表 (N)" header count (+ inline runtime selector for custom) into `hdr_row`
    if (hdr_visible) {
        const list_hdr = try f.fmt("{s} ({d})", .{ s.local("Models", "模型列表"), visible.items.len });
        const hw = try textWidth(c, list_hdr, 13, .semibold);
        try c.labelWeight(rect(hdr_row.x + 2, hdr_row.y, @min(hw + 6, search_r.x - hdr_row.x - 8), 30), list_hdr, 13, .semibold, pal.text, false);

        if (custom_prov) |cp| if (rt_choices.count > 0) {
            const pick_x = hdr_row.x + hw + 14;
            const avail_w = search_r.x - pick_x - 10;
            if (avail_w >= 88) {
                const pick_r = rect(pick_x, hdr_row.y + 2, @min(148, avail_w), 26);
                if (try l.choiceWithIcons(f, w.childId(cp.key, 11), pick_r, rt_choices.labels[0..rt_choices.count], rt_index, .{ .runtimes = rt_choices.ids[0..rt_choices.count] })) |i| {
                    try rt_ed.?.setText(rt_choices.ids[i]);
                    c.requestFrame();
                }
            }
        };
    }

    // 3. 2-Column Model Cards Grid with 2D Traveling & Press-and-Drag Liquid Glass Selection Lens
    const cols: usize = if (p.body.w >= 460) 2 else 1;
    const col_gap: f32 = 10;
    const card_h: f32 = 108;
    const card_w = if (cols == 2) (p.body.w - col_gap) / 2 else p.body.w;

    const slots = try c.temp().alloc(ModelCardSlot, visible.items.len);
    var grid_bounds = w.Rect{};
    var grid_doc_top: f32 = 0;
    var grid_doc_bottom: f32 = 0;
    var selected_idx: ?usize = null;
    var pressed_idx: ?usize = null;

    var idx: usize = 0;
    while (idx < visible.items.len) : (idx += cols) {
        const row_r = p.spacedRow(card_h, 10);
        const end = @min(idx + cols, visible.items.len);
        for (idx..end, 0..) |mi, ci| {
            const item = visible.items[mi];
            const card_r = rect(row_r.x + l.num(ci) * (card_w + col_gap), row_r.y, card_w, card_h);
            const rel_r = rect(card_r.x - p.body.x, card_r.y - p.start, card_r.w, card_r.h);
            if (mi == 0) {
                grid_bounds = card_r;
                grid_doc_top = rel_r.y;
                grid_doc_bottom = rel_r.bottom();
            } else {
                grid_bounds = grid_bounds.united(card_r);
                grid_doc_top = @min(grid_doc_top, rel_r.y);
                grid_doc_bottom = @max(grid_doc_bottom, rel_r.bottom());
            }
            const card_target = if (item.from_custom) custom_target else builtin_target;
            slots[mi] = try prepareModelCard(p, prov, card_target, item, card_r, rel_r);
            if (item.selected and item.model.enabled and selected_idx == null) selected_idx = mi;
            if (slots[mi].can_select and slots[mi].card_in.pressed) pressed_idx = mi;
        }
    }

    // Coordinate 2D click, hold-to-bud (100ms), and press-and-drag Liquid Glass lens scrubbing across the grid.
    const grid_lens_id = w.childId(id("models.grid.lens"), prov.key);
    // Both pointers are used together. Inserting pending state must not
    // reallocate the table that owns the pointer capture.
    try c.state.ensureUnusedCapacity(c.a, 2);
    const capture = try c.memory(w.childId(grid_lens_id, 0x11f7));
    const pending_mem = try c.memory(w.childId(grid_lens_id, 0x5e10));
    const live_selected_mid: u64 = if (selected_idx) |si| visible.items[si].mid else 0;
    if (pending_mem.scrub_id != 0) {
        if (live_selected_mid == pending_mem.scrub_id or live_selected_mid != pending_mem.last_click_ms or c.now - pending_mem.stamp >= 1.5) {
            pending_mem.scrub_id = 0;
        }
    }
    var committed_idx: ?usize = selected_idx;
    if (pending_mem.scrub_id != 0) {
        for (visible.items, 0..) |it, mi| {
            if (it.mid == pending_mem.scrub_id and it.model.enabled) {
                committed_idx = mi;
                break;
            }
        }
    }
    var committed_now = false;
    for (c.events.items) |ev| {
        const src = ev.target orelse continue;
        for (visible.items, slots, 0..) |item, slot, mi| {
            if (!slot.can_select or src != item.mid) continue;
            switch (ev.input) {
                .down => |pt| {
                    capture.scroll_x = pt.x;
                    capture.scalar = pt.y;
                    capture.stamp = c.now;
                    capture.flag = false;
                    capture.scrub_id = item.mid;
                },
                .move => |pt| if (ev.dragging and capture.scrub_id == item.mid and
                    @max(@abs(pt.x - capture.scroll_x), @abs(pt.y - capture.scalar)) > 4)
                {
                    capture.flag = true;
                },
                .up => |pt| if (capture.scrub_id == item.mid) {
                    if (capture.flag and grid_bounds.outset(.all(44)).contains(pt)) {
                        var best_idx: ?usize = null;
                        var best_d2: f32 = std.math.inf(f32);
                        for (slots, 0..) |cand, ci| {
                            if (!cand.can_select or !cand.in_view) continue;
                            const dx = pt.x - (cand.card_r.x + cand.card_r.w * 0.5);
                            const dy = pt.y - (cand.card_r.y + cand.card_r.h * 0.5);
                            const d2 = dx * dx + dy * dy;
                            if (d2 < best_d2) {
                                best_d2 = d2;
                                best_idx = ci;
                            }
                        }
                        if (best_idx) |bi| {
                            committed_idx = bi;
                            committed_now = true;
                            pending_mem.scrub_id = visible.items[bi].mid;
                            pending_mem.last_click_ms = live_selected_mid;
                            pending_mem.stamp = c.now;
                            try saveDefault(f, visible.items[bi].pick);
                            c.requestFrame();
                        }
                    } else if (ev.clicked) {
                        committed_idx = mi;
                        committed_now = true;
                        pending_mem.scrub_id = item.mid;
                        pending_mem.last_click_ms = live_selected_mid;
                        pending_mem.stamp = c.now;
                        try saveDefault(f, item.pick);
                        c.requestFrame();
                    }
                    capture.flag = false;
                    capture.scrub_id = 0;
                },
                .blur => if (capture.scrub_id == item.mid) {
                    capture.flag = false;
                    capture.scrub_id = 0;
                },
                else => {},
            }
            break;
        }
    }
    if (pressed_idx == null) {
        capture.flag = false;
        capture.scrub_id = 0;
    }

    const dragging = pressed_idx != null and capture.flag;
    var preview_idx: ?usize = committed_idx;
    if (dragging) {
        // Gentle edge auto-scroll when scrubbing near top/bottom viewport boundaries
        const edge_zone: f32 = 28;
        const max_scroll = @max(@as(f32, 0), (p.y - p.start) - p.view.h);
        if (c.pointer.y < p.view.y + edge_zone and p.scroll.offset > 0) {
            const k = std.math.clamp((p.view.y + edge_zone - c.pointer.y) / edge_zone, 0, 1);
            p.scroll.offset = @max(0, p.scroll.offset - k * 9.0);
            c.animateVelocity(280);
        } else if (c.pointer.y > p.view.bottom() - edge_zone and p.scroll.offset < max_scroll) {
            const k = std.math.clamp((c.pointer.y - (p.view.bottom() - edge_zone)) / edge_zone, 0, 1);
            p.scroll.offset = @min(max_scroll, p.scroll.offset + k * 9.0);
            c.animateVelocity(280);
        }
        var best_idx: ?usize = committed_idx;
        var best_d2: f32 = std.math.inf(f32);
        for (slots, 0..) |cand, ci| {
            if (!cand.can_select or !cand.in_view) continue;
            const dx = c.pointer.x - (cand.card_r.x + cand.card_r.w * 0.5);
            const dy = c.pointer.y - (cand.card_r.y + cand.card_r.h * 0.5);
            const d2 = dx * dx + dy * dy;
            if (d2 < best_d2) {
                best_d2 = d2;
                best_idx = ci;
            }
        }
        preview_idx = best_idx;
    }

    // Hold-to-bud-apart (`HOLD = 100ms`) on an unselected model card.
    var budding = false;
    var bud_idx: usize = 0;
    if (pressed_idx) |pi| {
        if (!dragging and committed_idx != pi) {
            if (c.now - capture.stamp >= 0.1) {
                budding = true;
                bud_idx = pi;
            } else {
                c.scheduleRefresh(0.1 - (c.now - capture.stamp));
            }
        }
    }

    const bud_fx_key = w.childId(grid_lens_id, 0x7ab0);
    var bud_amount: f32 = 0;
    var bud_vp: ?w.Rect = null;
    var rest_alpha: f32 = 1;
    const want_bud_fx = !c.scheduler.reduce_motion and !c.paused() and (budding or c.fxGet(bud_fx_key) != null);
    if (want_bud_fx) {
        const slot_fx = try c.fx(bud_fx_key, .{ .tab = .{} });
        const fdt = slot_fx.stepDelta(c.now, false);
        const tf = &slot_fx.payload.tab;
        if (budding) {
            tf.bud_index = bud_idx;
            tf.bud_active = true;
        } else if (tf.bud_active and (dragging or committed_now or pressed_idx == null)) {
            tf.bud_active = false;
        }
        const bud_target: f32 = if (tf.bud_active) 1 else 0;
        const bud_moving = tf.bud.step(bud_target, ui.liquid.press, fdt, 0.012);
        if (!tf.bud_active and tf.bud.x < 0.01) tf.bud.snap(0);
        const fade_target: f32 = if (tf.bud_active) 0 else 1;
        const fade_step: f32 = @floatCast(@min(1.0, fdt / 0.14));
        if (tf.highlight_fade != fade_target) {
            if (fade_target < tf.highlight_fade) tf.highlight_fade = @max(0, tf.highlight_fade - fade_step) else tf.highlight_fade = @min(1, tf.highlight_fade + fade_step);
        }
        bud_amount = std.math.clamp(tf.bud.x, 0, 1.12);
        rest_alpha = tf.highlight_fade;
        if (bud_amount > 0.01 and tf.bud_index < slots.len) bud_vp = slots[tf.bud_index].card_r;
        const fx_active = bud_moving or tf.highlight_fade != fade_target;
        slot_fx.active = fx_active;
        if (fx_active) {
            c.animateVelocity(220);
        } else if (!tf.bud_active and tf.bud.x == 0 and tf.highlight_fade == 1) {
            c.removeFx(bud_fx_key);
        }
    }

    const lens_target_idx: ?usize = if (dragging) preview_idx else committed_idx;
    var has_lens = false;
    var grid_lens: ui.liquid.Pose = .{ .bounds = .{} };
    var lens_vp = w.Rect{};
    var grid_raised: f32 = 0;
    var grid_rest_k: f32 = 1;
    if (lens_target_idx) |ti| {
        has_lens = true;
        var goal = slots[ti].rel_r;
        if (dragging) {
            const px = c.pointer.x - p.body.x - card_w * 0.5;
            const py = c.pointer.y - p.start - card_h * 0.5;
            goal.x = std.math.clamp(px, 0, @max(@as(f32, 0), p.body.w - goal.w));
            goal.y = std.math.clamp(py, grid_doc_top, @max(grid_doc_top, grid_doc_bottom - goal.h));
        }
        var is_horiz = true;
        if (c.state.getPtr(grid_lens_id)) |mem| if (mem.rect_anim) |ra| {
            const adx = @abs(goal.x - ra.from.x);
            const ady = @abs(goal.y - ra.from.y);
            if (adx > 1 or ady > 1) is_horiz = adx >= ady;
        };
        const held = dragging or (pressed_idx != null and pressed_idx == committed_idx);
        grid_lens = try ui.liquid.travel(c, grid_lens_id, visible.items[ti].mid, goal, .{
            .horizontal = is_horiz,
            .squeeze = 0.045,
            .keyboard = c.focus_visible,
            .held = held,
            .dragging = dragging,
            .bar = true,
        });
        grid_lens.track_bounds = null;
        grid_lens.rest_alpha = rest_alpha;
        if (bud_vp) |br| {
            grid_lens.bud_bounds = br;
            grid_lens.bud_amount = bud_amount;
        }
        lens_vp = rect(p.body.x + grid_lens.bounds.x, p.start + grid_lens.bounds.y, grid_lens.bounds.w, grid_lens.bounds.h);
        grid_raised = grid_lens.raised(c);
        grid_rest_k = 1.0 - grid_raised;
    }

    // Pass 1: Underlying frosted Atelier glass card faces (fade smoothly beneath resting Liquid Glass card).
    for (visible.items, slots) |item, *slot| {
        const cov = if (has_lens) grid_lens.coverage(slot.rel_r) else @as(f32, 0);
        const face = 1.0 - cov * grid_rest_k * rest_alpha;
        try paintModelCardSurface(p, item, slot, face, has_lens);
    }

    // Pass 2: Molded Liquid Glass active card cushion behind the selected card's content (0 FPS at rest).
    if (has_lens and grid_rest_k * rest_alpha > 0.01 and !lens_vp.intersect(p.view).isEmpty()) {
        try paintLiquidSelectedModelCard(c, lens_vp, 12, grid_rest_k * rest_alpha, grid_lens.glow);
    }

    // Pass 3: Crisp card typography, brand icon tiles, Liquid Glass default/effort pills, & interactive controls.
    var models_dirty = false;
    var delete_model_idx: ?usize = null;
    for (visible.items, slots, 0..) |item, *slot, mi| {
        const is_active_card = if (dragging) (preview_idx == mi) else (committed_idx == mi);
        switch (try paintModelCardContent(p, prov, item, slot, is_active_card)) {
            .none => {},
            .updated => models_dirty = true,
            .deleted => if (item.model_index) |del_i| {
                delete_model_idx = del_i;
            },
        }
    }

    // Pass 4: Overhanging crystal-clear GPU refracting Liquid Glass droplet lens during 2D glide/hold/drag.
    if (has_lens and (!lens_vp.intersect(p.view).isEmpty() or bud_amount > 0.01)) {
        try grid_lens.paintTravelOverlay(c, lens_vp, 12, 1);
    }
    if (custom_prov != null) {
        if (delete_model_idx) |di| {
            if (di < s.provider_models_draft.items.len) {
                _ = s.provider_models_draft.orderedRemove(di);
                models_dirty = true;
            }
        }
        if (models_dirty) {
            draft_cfg.models = s.provider_models_draft.items;
            try f.emit(.{ .provider_save = draft_cfg.* });
            c.requestFrame();
        }
    }

    if (visible.items.len == 0) {
        try p.beginSection();
        if (builtin_expired and builtin_acc.isExpired()) {
            const msg = m.fallback(builtin_acc.status_message, s.local(
                "Account session expired. Models from expired logins are hidden — sign in again to restore them.",
                "账号登录已失效，失效登录的模型已隐藏，请重新登录以恢复使用。",
            ));
            try l.banner(p, msg, .danger);
            const relogin_lbl = s.local("Sign in again", "重新登录");
            const rw = try l.buttonWidth(c, relogin_lbl, null);
            const br = p.spacedRow(30, 6);
            if (!br.intersect(p.view).isEmpty()) {
                if (try l.accentButton(c, m.keyed(id("studio.relogin"), prov.config.id), rect(br.x, br.y, @min(br.w, rw), 28), relogin_lbl, null, true)) {
                    const is_multi = std.ascii.eqlIgnoreCase(prov.config.id, "pi") or std.ascii.eqlIgnoreCase(prov.config.id, "opencode");
                    if (is_multi) {
                        s.runtime_index = l.selected(&g.runtime_ids, prov.config.id);
                        s.show(.agents);
                        try f.emit(.{ .select_tab = .agents });
                    } else {
                        try f.emit(.{ .runtime_login = prov.config.id });
                    }
                }
            }
        } else if (custom_oauth_expired) {
            try l.banner(p, s.local(
                "Provider OAuth session expired. Models are hidden until you sign in again.",
                "供应商 OAuth 登录已失效，模型已隐藏，请重新登录以恢复。",
            ), .danger);
            if (custom_prov) |cp| {
                const relogin_lbl = s.local("Sign in again", "重新登录");
                const rw = try l.buttonWidth(c, relogin_lbl, .link);
                const br = p.spacedRow(30, 6);
                if (!br.intersect(p.view).isEmpty()) {
                    if (try l.accentButton(c, m.keyed(id("studio.oauth.relogin"), cp.config.id), rect(br.x, br.y, @min(br.w, rw), 28), relogin_lbl, .link, true)) {
                        try f.emit(.{ .provider_oauth_start = .{ .provider_id = cp.config.id, .base_url = cp.config.base_url } });
                    }
                }
            }
        } else {
            const loading = if (custom_prov) |cp| s.data.providerSync(cp.config.id).busy() else false;
            if (loading) {
                const row = p.spacedRow(36, 6);
                const label = s.local("Fetching latest models…", "正在拉取最新模型…");
                const x = row.x + @max(0, (row.w - try textWidth(c, label, 12, .medium) - 22) * 0.5);
                try l.loadingIcon(c, .loader_circle, rect(x, row.y + 11, 14, 14), pal.text_muted);
                try c.labelWeight(rect(x + 22, row.y, @max(0, row.right() - x - 22), row.h), label, 12, .medium, pal.text_muted, false);
            } else try p.note(s.tr(.no_models));
        }
        try p.endSection();
    } else if (primary_target.len == 0 and custom_target.len == 0 and !pcol.isJevApi(prov.config.api)) {
        try p.note(s.local("No runtime advertises these models yet.", "尚无运行时提供这些模型。"));
    }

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

pub fn selectedProvider(data: *const m.SettingsData, selected: ?u64) ?pcol.ProviderConfig {
    const key = selected orelse return null;
    if (key == providerId("opencode", true)) return mergedOpenCodeGoConfig(data);
    for (data.settings.model_providers orelse &.{}) |cfg| if (providerId(cfg.id, false) == key) return cfg;
    return null;
}

/// The subtitle doubles as sync feedback, keeping the hero and grid in place.
fn syncSubtitle(f: *m.Frame, sync: m.ProviderSync) !?m.Str {
    const s = f.s;
    return switch (sync.phase) {
        .fetching => if (sync.added) s.local("Saved · Fetching models…", "已保存 · 正在拉取最新模型…") else s.local("Fetching models…", "正在拉取最新模型…"),
        .reading, .updating => s.local("Updating models…", "正在更新模型列表…"),
        .ready => blk: {
            const remaining = sync.completed_at + 2.6 - f.c.now;
            if (remaining <= 0) break :blk null;
            f.c.scheduleRefresh(remaining);
            break :blk if (s.language() == .en) try f.fmt("Synced {d} models", .{sync.count}) else try f.fmt("已同步 {d} 个模型", .{sync.count});
        },
        .empty => s.local("No models returned", "供应商未返回模型"),
        .fetch_failed => s.local("Model sync failed", "模型同步失败"),
        else => null,
    };
}

fn paintProviderHero(p: *l.Pane, prov: Provider) !HeroActions {
    const f = p.f;
    const c = f.c;
    const s = f.s;
    const pal = c.palette;
    var out = HeroActions{};

    const rt = prov.runtime orelse pcol.RuntimeInfo{};
    const is_pi = prov.builtin and std.ascii.eqlIgnoreCase(prov.config.id, "pi");
    const is_opencode = prov.builtin and std.ascii.eqlIgnoreCase(prov.config.id, "opencode");
    const acc = rt.Account orelse pcol.AccountInfo{};
    const custom_prov = prov.customProvider();
    const attached_expired = if (prov.attached_custom) |ac| pcol.providerOAuthExpired(ac, s.data.provider_oauth) else false;
    const is_expired = if (prov.builtin)
        (runtimeAccountExpired(prov.config.id, rt) or attached_expired)
    else
        pcol.providerOAuthExpired(prov.config, s.data.provider_oauth);
    const is_connected = if (is_expired)
        false
    else if (is_pi or is_opencode)
        rt.Available
    else if (prov.builtin)
        (runtimeLoggedIn(rt) or (rt.Available and rt.Account == null))
    else
        prov.config.enabled;

    const show_custom_actions = custom_prov != null;
    const sync = if (custom_prov) |cp| s.data.providerSync(cp.config.id) else m.ProviderSync{};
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
    const partial = is_expired and (is_pi or is_opencode) and g.oauthSummary(acc).count != 0;
    try brandTile(c, prov.config.id, title, tile_r, if (partial) .neutral else if (is_expired) .danger else if (is_connected) .success else .neutral);

    // Right action controls
    var actions_left = card.right() - 14;
    if (custom_prov) |cp| {
        const test_lbl = s.local("Test", "测试");
        const fetch_lbl = if (sync.phase == .fetch_failed or sync.phase == .empty) s.local("Retry", "重试") else s.local("Fetch", "拉取");
        const cfg_lbl = if (s.provider_config_open) s.local("Hide", "收起") else s.local("Configure", "配置");
        const tw = try l.buttonWidth(c, test_lbl, .wifi);
        const fw = try l.buttonWidth(c, fetch_lbl, .refresh);
        const cw = try l.buttonWidth(c, cfg_lbl, .sliders);
        const ay = if (stack_actions) card.y + 62 else card.y + 19;
        const cfg_r = rect(card.right() - 14 - cw, ay, cw, 26);
        const fetch_r = rect(cfg_r.x - 6 - fw, ay, fw, 26);
        const test_r = rect(fetch_r.x - 6 - tw, ay, tw, 26);

        if (try l.glassButton(c, w.childId(cp.key, 3), test_r, test_lbl, .wifi, true)) out.test_clicked = true;
        if (try l.glassButtonState(c, w.childId(cp.key, 4), fetch_r, fetch_lbl, .refresh, true, sync.busy())) out.fetch_clicked = true;
        if (try l.glassButton(c, w.childId(cp.key, 12), cfg_r, cfg_lbl, .sliders, !cp.creating)) {
            s.provider_config_open = !s.provider_config_open;
            c.requestFrame();
        }
        if (!stack_actions) actions_left = test_r.x - 10;
    } else {
        // Serene built-in hero matching Screenshot 3; surface direct Re-login CTA when expired.
        const cfg_r = rect(card.right() - 42, card.y + 18, 28, 28);
        if ((try w.iconButton(c, w.childId(prov.key, 12), cfg_r, .sliders, .{
            .tooltip = s.local("Configure runtime", "配置运行时"),
            .icon_size = 14,
        })).clicked) {
            s.runtime_index = l.selected(&g.runtime_ids, prov.config.id);
            s.show(.agents);
            try f.emit(.{ .select_tab = .agents });
        }
        actions_left = cfg_r.x - w.ControlMetrics.glass_gap;
        if (is_expired) {
            const rel_lbl = if (partial) s.local("Manage accounts", "管理账号") else s.local("Sign in again", "重新登录");
            const rel_w = @min(124, try l.buttonWidth(c, rel_lbl, null));
            const rel_r = rect(actions_left - rel_w, card.y + 19, rel_w, 26);
            if (try l.accentButton(c, w.childId(prov.key, 13), rel_r, rel_lbl, null, true)) {
                if (is_pi or is_opencode) {
                    s.runtime_index = l.selected(&g.runtime_ids, prov.config.id);
                    s.show(.agents);
                    try f.emit(.{ .select_tab = .agents });
                } else {
                    try f.emit(.{ .runtime_login = prov.config.id });
                }
            }
            actions_left = rel_r.x - 8;
        }
    }

    // Line 1: Bold Provider Name + optional [Pro] plan pill + [• Connected / Expired / Enabled] dot pill
    const text_x = tile_r.right() + 12;
    const avail_w = @max(40, actions_left - text_x);
    const name_w = @min(avail_w, try textWidth(c, title, 13.5, .semibold));
    try c.labelWeight(rect(text_x, card.y + 12, name_w + 4, 22), title, 13.5, .semibold, pal.text, false);

    const show_account_identity = prov.builtin and !is_pi and !is_opencode;
    const identity = if ((is_pi or is_opencode) and rt.Available) try g.oauthSummary(acc).text(f) else "";
    var bx = text_x + name_w + 8;
    if (show_account_identity and acc.isUsable() and acc.plan.len > 0 and bx + 42 < actions_left) {
        const pw = try quietBadge(c, bx, card.y + 13.5, acc.plan, true);
        bx += pw + 6;
    }
    const status_lbl = if (partial)
        s.local("Some accounts expired", "部分账号失效")
    else if (is_expired)
        (if (acc.isVerificationRequired()) s.local("Verify required", "需要验证") else s.local("Expired", "登录已失效"))
    else if (is_pi or is_opencode)
        (if (rt.Available) s.local("Ready", "已就绪") else s.local("Not installed", "未安装"))
    else if (prov.builtin)
        (if (is_connected) s.local("Connected", "已连接") else if (rt.Available) s.local("Signed out", "未登录") else s.local("Not installed", "未安装"))
    else if (prov.creating)
        s.local("Draft", "草稿")
    else if (prov.config.enabled)
        s.local("Enabled", "已启用")
    else
        s.local("Disabled", "已停用");
    if (bx + @max(68, try textWidth(c, status_lbl, 11, .medium) + 25) <= actions_left) {
        const pill_tone: PillTone = if (partial) .warning else if (is_expired) .danger else if (is_connected) .success else .neutral;
        const sw = try statusDotPillTone(c, bx, card.y + 13, status_lbl, pill_tone);
        bx += sw + 6;
    }
    if (prov.builtin) {
        if (prov.attached_custom) |ac| {
            const go_lbl = m.fallback(ac.name, "OpenCode Go");
            if (bx + (try textWidth(c, go_lbl, 10.5, .medium)) + 14 <= actions_left) {
                _ = try quietBadge(c, bx, card.y + 13.5, go_lbl, true);
            }
        }
    } else if (bx + 64 <= actions_left) {
        const proto_lbl = protocolShortLabel(s, prov.config.api);
        if (bx + (try textWidth(c, proto_lbl, 10.5, .medium)) + 14 <= actions_left) {
            _ = try quietBadge(c, bx, card.y + 13.5, proto_lbl, false);
        }
    }

    // Native OAuth accounts and attached Go credentials are separate sign-ins.
    const sub: m.Str = blk: {
        if (prov.builtin) {
            if (show_account_identity and acc.email.len > 0 and acc.workspace.len > 0 and !std.ascii.eqlIgnoreCase(acc.email, acc.workspace)) {
                break :blk try f.fmt("{s} · {s}", .{ acc.email, acc.workspace });
            }
            if (show_account_identity and acc.email.len > 0) break :blk acc.email;
            if (prov.attached_custom) |ac| {
                const oauth = findProviderOAuth(&s.data, ac.id);
                const go_info: m.Str = if (oauth != null and oauth.?.connected)
                    m.fallback(oauth.?.email, m.fallback(oauth.?.org_name, s.local("Go OAuth connected", "Go OAuth 已连接")))
                else
                    m.fallback(ac.base_url, m.fallback(ac.name, "OpenCode Go"));
                if (identity.len > 0) break :blk try f.fmt("{s} · {s}", .{ identity, go_info });
                if (rt.Version.len > 0) break :blk try f.fmt("{s} · {s}", .{ rt.Version, go_info });
                break :blk go_info;
            }
            if (identity.len > 0) break :blk if (rt.Version.len > 0) try f.fmt("{s} · {s}", .{ identity, rt.Version }) else identity;
            if (rt.Version.len > 0) break :blk rt.Version;
            break :blk if (is_pi)
                s.local("Model catalog synced from local Pi CLI.", "模型目录来自本地 Pi CLI。")
            else
                s.local("Manage sign-in and CLI status in Agent Providers.", "可在「Agent 供应商」中管理登录与 CLI 状态。");
        } else {
            break :blk m.fallback(prov.config.base_url, protocolShortLabel(s, prov.config.api));
        }
    };
    const feedback = try syncSubtitle(f, sync);
    const line = rect(text_x, card.y + 35, avail_w, 16);
    const transition = try l.ViewTransition.beginVertical(c, w.childId(prov.key, id("provider.sync.status")), if (feedback != null) @backingInt(sync.phase) else 0, line, 6, 0.18, 0.15);
    defer transition.finish(c);
    if (feedback) |label| {
        const ink = if (sync.busy()) pal.text_muted else if (sync.phase == .ready) pal.success else pal.warning;
        const glyph = rect(line.x, line.y + 2, 12, 12);
        try c.icon(if (sync.busy()) .download else if (sync.phase == .ready) .check_circle else .alert_triangle, glyph, ink);
        try c.labelWeight(line.inset(.{ .left = 17 }), label, 11.5, .medium, ink, false);
        return out;
    }
    const show_copy_url = !prov.builtin and prov.config.base_url.len > 0 and avail_w > 60;
    try c.labelStyled(rect(text_x, card.y + 35, if (show_copy_url) avail_w - 22 else avail_w, 16), sub, .{
        .px = 11.5,
        .mono = !prov.builtin and prov.config.base_url.len > 0,
        .ellipsis = true,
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
    const dirty = !m.equal(old.name, cfg.name) or !m.equal(normalizeDisplayApi(old.api), normalizeDisplayApi(cfg.api)) or !m.equal(old.base_url, cfg.base_url) or !m.equal(old.api_key, cfg.api_key) or old.enabled != cfg.enabled or !sameHeaders(old.headers, cfg.headers) or maskFromAgents(old.agents orelse &.{}, old.api) != maskFromAgents(cfg.agents orelse &.{}, cfg.api) or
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
            const values = [_]m.Str{ old.name, normalizeDisplayApi(old.api), old.base_url, old.api_key };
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
/// Opt-in Jev (System One) integration switches shared between General settings and the Jev
/// provider detail stage. Every switch stays locked until an enabled Jev provider is configured.
pub fn paintJevIntegrationSection(p: *l.Pane, key_prefix: m.Str, show_config_cta: bool) !void {
    const f = p.f;
    const c = f.c;
    const s = f.s;
    const configured = pcol.hasConfiguredJevProvider(s.data.settings.model_providers);
    const cfg = &s.data.settings.jev;
    const base_key = m.keyed(id("jev.integrations"), key_prefix);

    try p.section(s.local("Jev System One Integrations", "Jev 决策能力接入 (System One)"));

    if (!configured) {
        const msg = s.local(
            "Configure and enable a Jev protocol provider in Model Providers before turning on these capabilities.",
            "需先在「模型供应商」中配置并启用 Jev 协议供应商后，才可手动开启以下能力。",
        );
        if (show_config_cta) {
            const btn_lbl = s.local("Configure Jev", "配置 Jev 供应商");
            const bw = try l.buttonWidth(c, btn_lbl, .sparkles);
            const r = try p.flatRow(s.local("Jev provider required", "尚未配置 Jev 供应商"), msg, bw, 28, true);
            if (!r.intersect(p.view).isEmpty() and try l.glassButton(c, w.childId(base_key, 0), r, btn_lbl, .sparkles, true)) {
                var existing_jev: ?u64 = null;
                for (s.data.settings.model_providers orelse &.{}) |prov| {
                    if (pcol.isJevApi(prov.api)) {
                        existing_jev = providerId(prov.id, false);
                        break;
                    }
                }
                s.show(.model_providers);
                if (existing_jev) |pkey| {
                    s.new_provider = null;
                    s.provider = pkey;
                    s.provider_config_open = true;
                } else {
                    try startNewProvider(f);
                }
                try f.emit(.{ .select_tab = .model_providers });
            }
        } else {
            try l.banner(p, msg, .info);
        }
    } else {
        // Optional default Jev model selector across all enabled Jev providers.
        var model_ids: std.ArrayList(m.Str) = .empty;
        var model_labels: std.ArrayList(m.Str) = .empty;
        try model_ids.append(c.temp(), "");
        try model_labels.append(c.temp(), s.local("Auto (first enabled Jev model)", "自动（首个已启用的 Jev 模型）"));
        for (s.data.settings.model_providers orelse &.{}) |prov| {
            if (!prov.enabled or !pcol.isJevApi(prov.api) or std.mem.trim(u8, prov.base_url, " \t\r\n").len == 0) continue;
            for (prov.models orelse &.{}) |mod| {
                if (!mod.enabled or mod.id.len == 0) continue;
                const val = try f.fmt("{s}/{s}", .{ prov.id, mod.id });
                const lbl = try f.fmt("{s} · {s}", .{ m.fallback(prov.name, prov.id), m.fallback(mod.name, mod.id) });
                try model_ids.append(c.temp(), val);
                try model_labels.append(c.temp(), lbl);
            }
        }
        if (model_ids.items.len > 1) {
            const cur_val = if (cfg.provider_id.len > 0 and cfg.model.len > 0)
                try f.fmt("{s}/{s}", .{ cfg.provider_id, cfg.model })
            else
                cfg.model;
            var cur_idx: usize = 0;
            for (model_ids.items, 0..) |cand, idx| {
                if (m.equal(cand, cur_val) or (cfg.model.len > 0 and std.mem.endsWith(u8, cand, cfg.model))) {
                    cur_idx = idx;
                    break;
                }
            }
            const pick_r = try p.flatRow(
                s.local("Default Jev model", "默认 Jev 决策模型"),
                s.local("Used for DAG Judge, handoff context pruning, and Bot auto-approval.", "用于 DAG 评审、切换上下文裁剪与 Bot 自动审批。"),
                240,
                30,
                true,
            );
            if (!pick_r.intersect(p.view).isEmpty()) {
                if (try l.choice(f, w.childId(base_key, 1), pick_r, model_labels.items, cur_idx)) |picked| {
                    const chosen = model_ids.items[picked];
                    if (std.mem.indexOfScalar(u8, chosen, '/')) |slash| {
                        cfg.provider_id = chosen[0..slash];
                        cfg.model = chosen[slash + 1 ..];
                    } else {
                        cfg.provider_id = "";
                        cfg.model = "";
                    }
                    try f.emit(.{ .set_jev_config = cfg.* });
                }
            }
        }
    }

    const dag_r = try p.flatRow(
        s.local("DAG Judge (Jev option)", "DAG 评审节点可选用 Jev"),
        s.local("Expose Jev as an optional System One judge runner in DAG Studio workflows.", "在 DAG 工作流画布中将 Jev 作为评审节点的执行器可选项，毫秒级完成分支路由。"),
        w.ControlMetrics.switch_w,
        24,
        true,
    );
    if (try p.toggleAtEnabled(w.childId(base_key, 2), dag_r, configured and cfg.dag_judge_enabled, configured)) |v| {
        cfg.dag_judge_enabled = v;
        try f.emit(.{ .set_jev_config = cfg.* });
    }

    const handoff_r = try p.flatRow(
        s.local("Agent switch context pruning", "切换 Agent 上下文裁剪判断"),
        s.local("Use Jev System One to judge historical turn relevance and prune unrelated context when switching agents.", "在跨 Agent 切换会话时，用 Jev 并行评估历史轮次相关性并智能裁剪无关上下文。"),
        w.ControlMetrics.switch_w,
        24,
        true,
    );
    if (try p.toggleAtEnabled(w.childId(base_key, 3), handoff_r, configured and cfg.handoff_prune_enabled, configured)) |v| {
        cfg.handoff_prune_enabled = v;
        try f.emit(.{ .set_jev_config = cfg.* });
    }

    const bot_r = try p.flatRow(
        s.local("Bot autonomous approval", "Bot 自动审批能力"),
        s.local("Use Jev System One to evaluate Bot file edits and dispatched agent approval requests.", "使用 Jev 对 Bot 文件编辑与派发智能体的审批请求进行毫秒级安全裁判（高风险拦截、低置信回退）。"),
        w.ControlMetrics.switch_w,
        24,
        false,
    );
    if (try p.toggleAtEnabled(w.childId(base_key, 4), bot_r, configured and cfg.bot_approval_enabled, configured)) |v| {
        cfg.bot_approval_enabled = v;
        try f.emit(.{ .set_jev_config = cfg.* });
    }
    try p.endSection();
}

fn stage(p: *l.Pane, prov: Provider, fill_height: bool) !void {
    const f = p.f;
    const c = f.c;
    const s = f.s;

    const hero_act = try paintProviderHero(p, prov);

    // 2. Custom Provider Config / 3-Step Add Wizard Card (when open or creating; also supports OpenCode Go merged into OpenCode 2)
    const custom_prov = prov.customProvider();
    var cfg = if (custom_prov) |cp| cp.config else prov.config;
    if (custom_prov) |cp| {
        if (s.provider_config_open or cp.creating) {
            cfg = try editor(p, cp);
        } else {
            cfg = try readDraftConfig(s, c, cp);
        }
    }
    if (hero_act.test_clicked) try f.emit(if (custom_prov != null) .{ .provider_test_connection = cfg } else .refresh_models);
    if (hero_act.fetch_clicked) try f.emit(if (custom_prov != null) .{ .provider_fetch_models = cfg } else .refresh_models);

    // 2.5 Opt-in Jev System One Integration switches right on saved Jev provider detail view
    if (!prov.builtin and !prov.creating and pcol.isJevApi(cfg.api)) {
        try paintJevIntegrationSection(p, "studio.jev", false);
    }

    // 3. Model List Header, Capability Filter Chips & 2-Column Model Cards Grid
    if (!prov.creating) {
        const sync = if (custom_prov) |cp| s.data.providerSync(cp.config.id) else m.ProviderSync{};
        const reveal = try l.ViewTransition.beginVertical(c, w.childId(prov.key, id("provider.catalog.reveal")), @intFromBool(sync.busy()), p.view, 12, 0.16, 0.23);
        {
            const interactive = c.layer.interactive;
            if (sync.busy()) c.layer.interactive = false;
            defer c.layer.interactive = interactive;
            try catalog(p, prov, &cfg, fill_height);
        }
        reveal.finish(c);
        if (custom_prov) |cp| {
            if (!s.provider_config_open and s.provider_header_synced == m.keyed(cp.key, try f.fmt("hdr:{d}", .{if (cp.config.headers) |h| h.map.count() else 0}))) cfg.headers = try draftHeaders(s, c, cp.key, cp.config.headers);
            try providerFooter(p, cp, cfg);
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
    const names = try Query.init(c.temp(), query.text());
    var cards: std.ArrayList(Provider) = .empty;
    for (g.runtime_ids, g.runtime_names) |rid, name| {
        const rt = g.runtime(&s.data, rid) orelse continue;
        const attached = if (m.equal(rid, "opencode")) mergedOpenCodeGoConfig(&s.data) else null;
        if (std.ascii.eqlIgnoreCase(rid, "pi") or std.ascii.eqlIgnoreCase(rid, "opencode")) {
            if (!rt.Available) continue;
        } else if (!runtimeLoggedIn(rt) and !runtimeAccountExpired(rid, rt)) continue;
        if (selected_agent.len > 0) {
            const shared_codex = m.equal(rid, "codex") and hasAgent(&codex_oauth_shared_agents, selected_agent);
            const shared_go = if (attached) |ac| (!isAgyId(selected_agent) and hasAgent(ac.agents orelse protocolRuntimes(ac.api), selected_agent)) else false;
            if (!m.equal(rid, selected_agent) and !shared_codex and !shared_go) continue;
        }
        const attached_hit = if (attached) |ac| (names.matches(ac.name) or matches(ac.id, query.text()) or matches(ac.base_url, query.text())) else false;
        if (!names.matches(name) and !matches(rid, query.text()) and !attached_hit) continue;
        try cards.append(c.temp(), .{ .key = providerId(rid, true), .config = .{ .id = rid, .name = builtinDisplayName(rid, name) }, .runtime = rt, .builtin = true, .attached_custom = attached });
    }
    for (providers) |cfg| {
        if (isMergedIntoOpenCode(&s.data, cfg)) continue;
        if (selected_agent.len > 0 and (isAgyId(selected_agent) or !hasAgent(cfg.agents orelse protocolRuntimes(cfg.api), selected_agent))) continue;
        if (names.matches(cfg.name) or matches(cfg.id, query.text()) or matches(cfg.base_url, query.text())) try cards.append(c.temp(), custom(cfg));
    }
    if (cards.items.len == 0) {
        try p.note(s.local("No matching providers", "没有匹配的供应商"));
        return;
    }
    const rows = try c.temp().alloc(ProviderRow, cards.items.len);
    const cols = @min(2, cards.items.len);
    var band: w.Rect = undefined;
    var current = cards.items[0];
    for (cards.items, rows, 0..) |prov, *row, i| {
        if (i % cols == 0) band = p.spacedRow(58, 8);
        row.* = try ProviderRow.init(p, prov, l.column(band, i % cols, cols, 8));
        if (row.input.clicked) selectProvider(f, prov);
        if (prov.key == s.provider) current = prov;
    }
    for (rows) |row| {
        if (row.tile.intersect(p.view).isEmpty()) continue;
        try l.glassCard(c, row.tile);
        try paintProviderCard(p, row, current.key, true);
    }
    p.y += 6;
    try stage(p, current, false);
}

/// Apply routed navigation once, before the shared Settings header is painted.
pub fn navigate(f: *m.Frame, target: u64) !bool {
    const s = f.s;
    const n = s.new_provider orelse {
        if (target != id("provider.header.add") and target != id("provider.add") and target != id("provider.rail_quick_add")) return false;
        try startNewProvider(f);
        return true;
    };
    if (target == id("provider.wizard.close")) {
        s.new_provider = null;
        s.provider = null;
        s.provider_config_open = false;
        return true;
    }
    const key = providerId(try f.fmt("custom-{d}", .{n}), false);
    for (0..3) |i| {
        if (target == w.childId(w.childId(key, 30), i)) {
            s.provider_wizard_step = @intCast(i);
            return true;
        }
    }
    if (target == w.childId(key, 32) and s.provider_wizard_step > 0) {
        s.provider_wizard_step -= 1;
        return true;
    }
    if (target == w.childId(key, 33) and s.provider_wizard_step < 2) {
        s.provider_wizard_step += 1;
        return true;
    }
    if (s.provider_wizard_step == 0) {
        for (provider_presets, 0..) |base, i| {
            if (target != w.childId(id("provider.preset"), i)) continue;
            const filter = try f.c.memory(w.childId(key, id("preset.category")));
            const category: PresetCategory = @fromBackingInt(@intCast(filter.index));
            try choosePreset(f, key, filteredPreset(base, category) orelse return false);
            return true;
        }
    }
    return false;
}

pub fn finishSavedProvider(f: *m.Frame) !bool {
    const s = f.s;
    if (s.new_provider) |n| {
        const draft = try wizardProvider(f, n);
        for (s.data.settings.model_providers orelse &.{}) |saved| if (m.equal(saved.id, draft.config.id)) {
            s.new_provider = null;
            s.provider_config_open = false;
            s.provider_agent_filter = 0;
            s.reveal_added_provider = true;
            s.capability_filter = 0;
            s.provider_add_model_open = false;
            s.provider_fetch_drawer_open = false;
            s.model_scroll = .{};
            s.pages[@backingInt(m.SettingsTab.model_providers)].offset = 0;
            try (try s.editor(id("provider.search"), "", false)).setText("");
            try (try s.editor(id("model.search"), "", false)).setText("");
            s.provider = if (isMergedIntoOpenCode(&s.data, saved)) providerId("opencode", true) else providerId(saved.id, false);
            return true;
        };
    }
    return false;
}

pub fn paint(p: *l.Pane) !void {
    const f = p.f;
    const s = f.s;
    const c = f.c;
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
    try c.divider(rect(left.x + 1, rail_inner.y + 34, left.w - 2, 1 / c.scale));
    try c.divider(rect(left.x + 1, rail_inner.bottom() - 36, left.w - 2, 1 / c.scale));

    // Pinned bottom full-width bordered "+ Add provider" button (bottom == rail_inner.bottom() - 1 == stage.bottom() - 1)
    try addProvider(f, rect(rail_inner.x, rail_inner.bottom() - 31, rail_inner.w, 30));

    const picked = blk: {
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
        try stage(&body, picked, true);
        try body.finish();
        p.y = left.bottom();
    }
}

test "a default model with thinking levels adds no extra row below the provider grid" {
    const t = std.testing;
    const tester = try ui.tester.Tester.init(t.allocator, 1180, 660, true);
    defer tester.deinit();
    tester.ctx.scheduler.reduce_motion = true;
    var state = m.SettingsState.init(t.allocator);
    defer state.deinit();
    state.open = true;
    state.tab = .model_providers;
    state.provider = providerId("codex", true);
    var models: [9]pcol.ModelInfo = undefined;
    inline for (&models, 0..) |*model, i| model.* = .{ .id = std.fmt.comptimePrint("model-{d}", .{i}), .is_default = i == 0 };
    state.data.runtimes = &.{.{ .ID = "codex", .Available = true, .Models = &models }};
    tester.setView(struct {
        fn paint(c: *w.UiContext, r: w.Rect) !void {
            _ = try m.paintSettingsModal(c, r, @ptrCast(@alignCast(c.user_data.?)));
        }
    }.paint, &state);
    try tester.frame();
    const grid_height = state.model_scroll.height;
    models[0].efforts = &.{ "low", "medium", "high" };
    models[0].default_effort = "medium";
    tester.ctx.requestFrame();
    try tester.frame();
    const pill = w.childId(modelId(providerId("codex", true), models[0].id), 1);
    for (tester.ctx.layout.regions.items) |region| {
        if (region.id == pill) break;
    } else return error.MissingCardEffortPicker;
    try t.expectEqual(grid_height, state.model_scroll.height);
}

test "custom provider model management works directly on model cards without duplicate list or inline status banner" {
    const t = std.testing;
    const tester = try ui.tester.Tester.init(t.allocator, 1180, 760, true);
    defer tester.deinit();
    tester.ctx.palette = ui.theme.palette(.spring_missive, false);
    tester.ctx.scheduler.reduce_motion = true;

    var state = m.SettingsState.init(t.allocator);
    defer state.deinit();
    state.open = true;
    state.tab = .model_providers;
    state.prefs.Language = "zh-Hans";

    var models = [_]pcol.CustomModelEntry{
        .{ .id = "beam-contributor", .name = "Beam Contributor", .enabled = true, .reasoning = true, .input_images = false, .tool_calling = true, .context_window = 1_000_000, .max_tokens = 131_072 },
        .{ .id = "claude-haiku-5-5", .name = "Claude Haiku 5.5", .enabled = true, .reasoning = true, .input_images = true, .tool_calling = true, .context_window = 1_000_000, .max_tokens = 128_000 },
        .{ .id = "deepseek-v4-pro", .name = "DeepSeek V4 Pro", .enabled = true, .reasoning = true, .input_images = false, .tool_calling = true, .context_window = 1_000_000, .max_tokens = 384_000 },
        .{ .id = "glm-5.4", .name = "GLM-5.4", .enabled = false, .reasoning = true, .input_images = true, .tool_calling = true, .context_window = 1_000_000, .max_tokens = 131_072 },
    };
    const providers = [_]pcol.ProviderConfig{
        .{
            .id = "opencode-go",
            .name = "OpenCode Go",
            .api = "multi",
            .base_url = "https://opencode.ai/inference/go",
            .enabled = true,
            .models = &models,
        },
    };
    state.data.settings.model_providers = &providers;
    state.data.provider_status = "31 models available";
    state.provider = providerId("opencode-go", false);
    state.provider_config_open = false;

    const Host = struct {
        s: *m.SettingsState,
        last_action: ?m.SettingsAction = null,
        fn paint(c: *w.UiContext, r: w.Rect) !void {
            const h: *@This() = @ptrCast(@alignCast(c.user_data.?));
            const acts = try m.paintSettingsModal(c, r, h.s);
            if (acts.len > 0) h.last_action = acts[acts.len - 1];
        }
        fn region(c: *w.UiContext, key: u64) ?w.Rect {
            for (c.layout.regions.items) |rg| if (rg.id == key) return rg.rect.intersect(rg.clip);
            return null;
        }
    };
    var host = Host{ .s = &state };
    tester.setView(Host.paint, &host);
    try tester.frame();
    try tester.frame();

    const pkey = providerId("opencode-go", false);
    const mid0 = modelId(pkey, "beam-contributor");

    // 1. Header "Refresh models" emits `.refresh_models`.
    const ref_r = Host.region(tester.ctx, id("provider.header.refresh")) orelse return error.MissingRefreshButton;
    try tester.click(ref_r.x + ref_r.w / 2, ref_r.y + ref_r.h / 2);
    try tester.frame();
    try t.expect(host.last_action != null and host.last_action.? == .refresh_models);

    // 2. No duplicate bottom list rows (`childId(childId(pkey, 80), 0)` must not exist).
    try t.expect(Host.region(tester.ctx, w.childId(w.childId(pkey, 80), 0)) == null);

    // 3. Direct on-card vision toggle (`childId(mid0, 11)`) turns input_images on & emits `.provider_save`.
    host.last_action = null;
    const vis_r = Host.region(tester.ctx, w.childId(mid0, 11)) orelse return error.MissingVisionToggle;
    try tester.click(vis_r.x + vis_r.w / 2, vis_r.y + vis_r.h / 2);
    try tester.frame();
    try t.expect(state.provider_models_draft.items[0].input_images);
    try t.expect(host.last_action != null and host.last_action.? == .provider_save);

    // 4. Direct on-card enable toggle (`childId(mid0, 4)`) disables the model & emits `.provider_save`.
    host.last_action = null;
    const en_r = Host.region(tester.ctx, w.childId(mid0, 4)) orelse return error.MissingEnableToggle;
    try tester.click(en_r.x + en_r.w / 2, en_r.y + en_r.h / 2);
    try tester.frame();
    try t.expect(!state.provider_models_draft.items[0].enabled);
    try t.expect(host.last_action != null and host.last_action.? == .provider_save);

    // 5. Direct on-card delete (`childId(mid0, 5)`) removes the model & emits `.provider_save`.
    host.last_action = null;
    const del_r = Host.region(tester.ctx, w.childId(mid0, 5)) orelse return error.MissingDeleteButton;
    try tester.click(del_r.x + del_r.w / 2, del_r.y + del_r.h / 2);
    try tester.frame();
    try t.expectEqual(@as(usize, 3), state.provider_models_draft.items.len);
    try t.expect(host.last_action != null and host.last_action.? == .provider_save);
}

test "provider agent policy: only Codex OAuth shares across agents and custom providers serve all agents except AGY" {
    const t = std.testing;
    const c = try w.UiContext.init(t.allocator, null);
    defer c.deinit();
    var s = m.SettingsState.init(t.allocator);
    defer s.deinit();

    // 1. Every third-party protocol defaults to all 5 non-AGY agents, never AGY.
    for ([_]m.Str{ "openai-responses", "openai-completions", "anthropic-messages", "google-generative-ai", "multi" }) |api| {
        const agents = protocolRuntimes(api);
        try t.expectEqual(@as(usize, 5), agents.len);
        try t.expect(hasAgent(agents, "codex"));
        try t.expect(hasAgent(agents, "claude"));
        try t.expect(hasAgent(agents, "dim"));
        try t.expect(hasAgent(agents, "pi"));
        try t.expect(hasAgent(agents, "opencode"));
        try t.expect(!hasAgent(agents, "agy"));
    }

    // 2. Legacy custom provider listing "agy" strips it from mask & card agents.
    const dirty_agents = [_]m.Str{ "codex", "agy", "claude" };
    const mask = maskFromAgents(&dirty_agents, "openai-completions");
    const cleaned = try agentsFromMask(c, mask);
    try t.expectEqual(@as(usize, 2), cleaned.len);
    try t.expect(!hasAgent(cleaned, "agy"));

    var buf: [g.runtime_ids.len]m.Str = undefined;
    const dummy_model = Model{ .key = "m", .name = "M", .efforts = &.{}, .tokens = 0, .reasoning = false, .vision = false, .tools = true };

    // 3. Built-in OAuth sharing: ONLY Codex shares by default to dim/pi/opencode (no toggle required).
    const codex_prov = Provider{ .key = providerId("codex", true), .config = .{ .id = "codex" }, .builtin = true };
    const shared = resolveCardAgents(&s, codex_prov, dummy_model, &buf);
    try t.expectEqual(@as(usize, 4), shared.len);
    try t.expect(hasAgent(shared, "codex"));
    try t.expect(hasAgent(shared, "dim"));
    try t.expect(hasAgent(shared, "pi"));
    try t.expect(hasAgent(shared, "opencode"));
    try t.expect(!hasAgent(shared, "agy"));

    // All non-Codex OAuth runtimes NEVER share.
    for ([_]m.Str{ "agy", "claude", "dim", "pi", "opencode" }) |rid| {
        const prov = Provider{ .key = providerId(rid, true), .config = .{ .id = rid }, .builtin = true };
        const res = resolveCardAgents(&s, prov, dummy_model, &buf);
        try t.expectEqual(@as(usize, 1), res.len);
        try t.expectEqualStrings(rid, res[0]);
    }
}

test "syncModelsDraft deep-copies efforts and slices so clicking a model card never reads freed settings memory" {
    const t = std.testing;
    var s = m.SettingsState.init(t.allocator);
    defer s.deinit();

    const pkey = providerId("opencode-go", false);
    {
        var temp_arena = std.heap.ArenaAllocator.init(t.allocator);
        defer temp_arena.deinit();
        const ta = temp_arena.allocator();
        const efforts = try ta.alloc(m.Str, 3);
        efforts[0] = try ta.dupe(u8, "low");
        efforts[1] = try ta.dupe(u8, "high");
        efforts[2] = try ta.dupe(u8, "max");
        const agents = try ta.alloc(m.Str, 2);
        agents[0] = try ta.dupe(u8, "codex");
        agents[1] = try ta.dupe(u8, "claude");
        const tiers = try ta.alloc(pcol.ServiceTierOption, 1);
        tiers[0] = .{ .tier = try ta.dupe(u8, "fast"), .name = try ta.dupe(u8, "Fast"), .description = try ta.dupe(u8, "2x") };
        const entries = [_]pcol.CustomModelEntry{.{
            .id = try ta.dupe(u8, "deepseek-v4.1-flash"),
            .name = try ta.dupe(u8, "DeepSeek V4.1 Flash"),
            .enabled = true,
            .reasoning = true,
            .efforts = efforts,
            .service_tiers = tiers,
            .default_service_tier = try ta.dupe(u8, "fast"),
            .owned_by = try ta.dupe(u8, "opencode"),
            .agents = agents,
        }};
        try syncModelsDraft(&s, pkey, &entries);
    }
    // Source temp_arena is now completely freed! All copied slices must remain intact and valid.
    try t.expectEqual(@as(usize, 1), s.provider_models_draft.items.len);
    const m0 = s.provider_models_draft.items[0];
    try t.expectEqualStrings("deepseek-v4.1-flash", m0.id);
    try t.expectEqualStrings("DeepSeek V4.1 Flash", m0.name);
    try t.expectEqual(@as(usize, 3), m0.efforts.?.len);
    try t.expectEqualStrings("low", m0.efforts.?[0]);
    try t.expectEqualStrings("high", m0.efforts.?[1]);
    try t.expectEqualStrings("max", m0.efforts.?[2]);
    try t.expectEqualStrings("fast", m0.service_tiers.?[0].tier);
    try t.expectEqualStrings("codex", m0.agents.?[0]);
}

test "fromRuntime and fromProvider resolve raw OpenCode and custom model IDs into display names" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const ar = arena.allocator();

    const oc = try fromRuntime(ar, .{ .id = "opencode/deepseek-v4.1-flash-free", .name = "opencode/deepseek-v4.1-flash-free" });
    try t.expectEqualStrings("opencode/deepseek-v4.1-flash-free", oc.key);
    try t.expectEqualStrings("DeepSeek V4.1 Flash Free", oc.name);

    const oc_rich = try fromRuntime(ar, .{ .id = "opencode/deepseek-v4.1-flash-free", .name = "DeepSeek V4.1 Flash 1214 Free" });
    try t.expectEqualStrings("DeepSeek V4.1 Flash 1214 Free", oc_rich.name);

    const custom_model = try fromProvider(ar, .{ .id = "nemotron-3.5-super-vl-free", .name = "nemotron-3.5-super-vl-free" });
    try t.expectEqualStrings("Nemotron 3.5 Super VL Free", custom_model.name);
}

test "OpenCode Go merges into OpenCode 2 in Model Studio when installed while keeping Go OAuth editable and free models isolated" {
    const t = std.testing;
    const tester = try ui.tester.Tester.init(t.allocator, 1180, 760, true);
    defer tester.deinit();
    tester.ctx.palette = ui.theme.palette(.spring_missive, false);
    tester.ctx.scheduler.reduce_motion = true;

    var state = m.SettingsState.init(t.allocator);
    defer state.deinit();
    state.open = true;
    state.tab = .model_providers;
    state.prefs.Language = "zh-Hans";

    const oc_free = [_]pcol.ModelInfo{
        .{ .id = "opencode/big-pickle", .name = "Big Pickle" },
    };
    const rts = [_]pcol.RuntimeInfo{
        .{ .ID = "opencode", .Name = "OpenCode", .Available = true, .Account = .{ .logged_in = false }, .Models = &oc_free },
    };
    const go_models = [_]pcol.CustomModelEntry{
        .{ .id = "qwen4-max", .name = "Qwen4 Max", .enabled = true, .reasoning = true, .input_images = true, .tool_calling = true, .context_window = 1_000_000 },
    };
    const providers = [_]pcol.ProviderConfig{
        .{
            .id = "opencode-go",
            .name = "OpenCode Go",
            .api = "multi",
            .base_url = "https://opencode.ai/inference/go",
            .enabled = true,
            .models = &go_models,
        },
    };
    state.data.runtimes = &rts;
    state.data.settings.model_providers = &providers;
    // Even if state.provider starts on the old custom opencode-go key, it redirects to built-in OpenCode 2.
    state.provider = providerId("opencode-go", false);
    state.provider_config_open = false;

    const Host = struct {
        s: *m.SettingsState,
        last_action: ?m.SettingsAction = null,
        fn paint(c: *w.UiContext, r: w.Rect) !void {
            const h: *@This() = @ptrCast(@alignCast(c.user_data.?));
            const acts = try m.paintSettingsModal(c, r, h.s);
            if (acts.len > 0) h.last_action = acts[acts.len - 1];
        }
        fn region(c: *w.UiContext, key: u64) ?w.Rect {
            for (c.layout.regions.items) |rg| if (rg.id == key) return rg.rect.intersect(rg.clip);
            return null;
        }
    };
    var host = Host{ .s = &state };
    tester.setView(Host.paint, &host);
    try tester.frame();
    try tester.frame();

    // 1. Merged into built-in opencode; no separate opencode-go item in the left rail.
    try t.expectEqual(providerId("opencode", true), state.provider.?);
    try t.expect(Host.region(tester.ctx, providerId("opencode", true)) != null);
    try t.expect(Host.region(tester.ctx, providerId("opencode-go", false)) == null);

    // 2. Both built-in free model card and merged OpenCode Go editable card are rendered on the stage.
    const free_mid = modelId(providerId("opencode", true), "opencode/big-pickle");
    const go_pkey = providerId("opencode-go", false);
    const go_mid = modelId(go_pkey, "qwen4-max");
    try t.expect(Host.region(tester.ctx, free_mid) != null);
    try t.expect(Host.region(tester.ctx, go_mid) != null);
    // Built-in free card is NOT editable (no delete button); OpenCode Go card IS editable (has enable/delete buttons).
    try t.expect(Host.region(tester.ctx, w.childId(free_mid, 5)) == null);
    try t.expect(Host.region(tester.ctx, w.childId(go_mid, 5)) != null);

    // 3. Configure button on hero opens OpenCode Go config & OAuth editor.
    try t.expect(Host.region(tester.ctx, w.childId(go_pkey, 12)) != null);
    // 4. Local Magpie gateway / auto-sync global section is no longer rendered below the model grid.
    try t.expect(Host.region(tester.ctx, id("provider.detect_magpie")) == null);
    try t.expect(Host.region(tester.ctx, id("provider.auto_sync_magpie")) == null);
}

test "Add provider wizard and preset catalog maintain spacious card padding, toolbar alignment, and 94px preset grid" {
    const t = std.testing;
    try t.expectEqualStrings("api.openai.com", presetHost("https://api.openai.com/v1"));
    try t.expectEqualStrings("opencode.ai", presetHost("https://opencode.ai/inference/go"));
    try t.expectEqualStrings("localhost:11434", presetHost("http://localhost:11434/v1"));

    const tester = try ui.tester.Tester.init(t.allocator, 1280, 900, true);
    defer tester.deinit();
    tester.ctx.palette = ui.theme.palette(.spring_missive, false);
    tester.ctx.scheduler.reduce_motion = true;

    var state = m.SettingsState.init(t.allocator);
    defer state.deinit();
    state.open = true;
    state.tab = .model_providers;
    state.prefs.Language = "zh-Hans";
    state.new_provider = 1;
    state.provider_wizard_step = 0;

    const Host = struct {
        s: *m.SettingsState,
        fn paint(c: *w.UiContext, r: w.Rect) !void {
            const h: *@This() = @ptrCast(@alignCast(c.user_data.?));
            _ = try m.paintSettingsModal(c, r, h.s);
        }
        fn region(c: *w.UiContext, key: u64) ?w.Rect {
            for (c.layout.regions.items) |rg| if (rg.id == key) return rg.rect.intersect(rg.clip);
            return null;
        }
    };
    var host = Host{ .s = &state };
    tester.setView(Host.paint, &host);
    try tester.frame();
    try tester.frame();

    const key = providerId("custom-1", false);
    // Search input and category filter share the single spacious toolbar row on desktop width.
    const search_r = Host.region(tester.ctx, w.childId(key, id("preset.search"))) orelse return error.MissingPresetSearch;
    const all_pill = Host.region(tester.ctx, w.childId(w.childId(key, id("preset.category")), 0)) orelse return error.MissingCategoryPill;
    try t.expectApproxEqAbs(search_r.y + 2, all_pill.y, 1.0);
    try t.expect(all_pill.right() < search_r.x);

    // Preset cards are 94px tall with 14px horizontal and vertical breathing gaps.
    const card0 = Host.region(tester.ctx, w.childId(id("provider.preset"), 0)) orelse return error.MissingPresetCard0;
    const card1 = Host.region(tester.ctx, w.childId(id("provider.preset"), 1)) orelse return error.MissingPresetCard1;
    const card3 = Host.region(tester.ctx, w.childId(id("provider.preset"), 3)) orelse return error.MissingPresetCard3;
    try t.expectApproxEqAbs(@as(f32, 94), card0.h, 0.5);
    try t.expectApproxEqAbs(@as(f32, 14), card1.x - card0.right(), 1.0);
    try t.expectApproxEqAbs(@as(f32, 14), card3.y - card0.bottom(), 1.0);
    try t.expect(card0.y - search_r.bottom() >= 16);

    // Clicking OpenCode Go preset (index 1) fills fields and advances cleanly to Step 1.
    try tester.click(card1.x + card1.w / 2, card1.y + card1.h / 2);
    try tester.frame();
    try t.expectEqual(@as(u8, 1), state.provider_wizard_step);

    // Magpie is a preset provider using the standard "multi" protocol, never a protocol option.
    const magpie_pre = for (provider_presets) |preset| {
        if (m.equal(preset.id, "magpie")) break preset;
    } else return error.MissingMagpiePreset;
    try t.expectEqualStrings("multi", magpie_pre.api);
    try t.expectEqualStrings("multi", normalizeDisplayApi("magpie"));

    // Protocol dropdown displays localized human-readable labels while preserving canonical wire IDs.
    try t.expectEqualStrings("OpenAI 响应协议 (Responses)", protocolDisplayLabel(&state, "openai-responses"));
    try t.expectEqualStrings("OpenAI 兼容协议 (Completions)", protocolDisplayLabel(&state, "openai-completions"));
    try t.expectEqualStrings("Anthropic 消息协议 (Messages)", protocolDisplayLabel(&state, "anthropic-messages"));
    try t.expectEqualStrings("Google Gemini 协议", protocolDisplayLabel(&state, "google-generative-ai"));
    try t.expectEqualStrings("多协议 (自动路由)", protocolDisplayLabel(&state, "multi"));
    state.prefs.Language = "en";
    try t.expectEqualStrings("OpenAI Responses", protocolDisplayLabel(&state, "openai-responses"));
    try t.expectEqualStrings("OpenAI Chat Completions", protocolDisplayLabel(&state, "openai-completions"));
    try t.expectEqualStrings("Anthropic Messages", protocolDisplayLabel(&state, "anthropic-messages"));
    try t.expectEqualStrings("Google Gemini", protocolDisplayLabel(&state, "google-generative-ai"));
    try t.expectEqualStrings("Multi-protocol (Auto)", protocolDisplayLabel(&state, "multi"));
}

test "model studio and agents settings treat expired accounts as not logged in, hide models, and emit relogin" {
    const t = std.testing;
    const tester = try ui.tester.Tester.init(t.allocator, 1180, 780, true);
    defer tester.deinit();
    tester.ctx.palette = ui.theme.palette(.spring_missive, false);
    tester.ctx.scheduler.reduce_motion = true;

    const codex_models = [_]pcol.ModelInfo{.{ .id = "gpt-5.4", .name = "GPT-5.4", .is_default = true }};
    const expired_rt = pcol.RuntimeInfo{
        .ID = "codex",
        .Name = "Codex",
        .Path = "C:\\bin\\codex.exe",
        .Version = "0.177.4",
        .Available = true,
        .Account = .{
            .logged_in = false,
            .needs_relogin = true,
            .status = "expired",
            .status_message = "Codex OAuth token expired.",
            .auth_method = "chatgpt",
            .email = "expired@codex.test",
            .plan = "Pro",
        },
        .Models = &codex_models,
    };
    try t.expect(!runtimeLoggedIn(expired_rt));
    try t.expect(runtimeAccountExpired("codex", expired_rt));
    try t.expect(!runtimeModelVisible("codex", expired_rt, codex_models[0]));

    var state = m.SettingsState.init(t.allocator);
    defer state.deinit();
    state.open = true;
    state.prefs.Language = "zh-Hans";
    const rts = [_]pcol.RuntimeInfo{expired_rt};
    state.data.runtimes = &rts;

    const Host = struct {
        s: *m.SettingsState,
        last_login: ?m.Str = null,
        last_check: ?m.Str = null,
        fn paint(c: *w.UiContext, r: w.Rect) !void {
            const h: *@This() = @ptrCast(@alignCast(c.user_data.?));
            const actions = try m.paintSettingsModal(c, r, h.s);
            for (actions) |act| switch (act) {
                .runtime_login => |rt| h.last_login = rt,
                .runtime_check_status => |rt| h.last_check = rt,
                else => {},
            };
        }
        fn region(c: *w.UiContext, key: u64) ?w.Rect {
            for (c.layout.regions.items) |rg| if (rg.id == key) return rg.rect.intersect(rg.clip);
            return null;
        }
    };
    var host = Host{ .s = &state };
    tester.setView(Host.paint, &host);

    // 1. Model Studio hides expired models and displays Re-login CTA.
    state.tab = .model_providers;
    state.provider = providerId("codex", true);
    try tester.frame();
    try t.expect(Host.region(tester.ctx, modelId(providerId("codex", true), "gpt-5.4")) == null);
    const relogin_btn = Host.region(tester.ctx, m.keyed(id("studio.relogin"), "codex")) orelse return error.MissingStudioRelogin;
    try tester.click(relogin_btn.x + relogin_btn.w / 2, relogin_btn.y + relogin_btn.h / 2);
    try tester.frame();
    try t.expectEqualStrings("codex", host.last_login.?);

    // 2. Agents tab displays Re-login and Check account status controls.
    host.last_login = null;
    state.tab = .agents;
    state.runtime_index = 0;
    try tester.frame();
    const agent_relogin = Host.region(tester.ctx, m.keyed(id("runtime.acct.relogin"), "codex")) orelse return error.MissingAgentRelogin;
    try tester.click(agent_relogin.x + agent_relogin.w / 2, agent_relogin.y + agent_relogin.h / 2);
    try tester.frame();
    try t.expectEqualStrings("codex", host.last_login.?);

    const check_btn = Host.region(tester.ctx, m.keyed(id("runtime.acct.check"), "codex")) orelse return error.MissingAgentCheck;
    try tester.click(check_btn.x + check_btn.w / 2, check_btn.y + check_btn.h / 2);
    try tester.frame();
    try t.expectEqualStrings("codex", host.last_check.?);
}

test "Jev protocol integrates into Model Studio with strict opt-in gating and presets" {
    const t = std.testing;
    const tester = try ui.tester.Tester.init(t.allocator, 1200, 820, true);
    defer tester.deinit();
    tester.ctx.palette = ui.theme.palette(.spring_missive, false);
    tester.ctx.scheduler.reduce_motion = true;

    // 1. Presets include TypeSafe AI (Jev) and OpenJev / MuDe (Local), isolated from chat agents.
    try t.expectEqual(@as(usize, 0), protocolRuntimes("jev").len);
    try t.expectEqual(@as(usize, 0), pcol.providerAgents(.{ .id = "typesafe-jev", .api = "jev" }).len);
    var found_typesafe = false;
    var found_openjev = false;
    for (provider_presets) |pre| {
        if (m.equal(pre.id, "typesafe-jev") and m.equal(pre.api, "jev")) found_typesafe = true;
        if (m.equal(pre.id, "openjev") and m.equal(pre.api, "jev")) found_openjev = true;
    }
    try t.expect(found_typesafe and found_openjev);

    var state = m.SettingsState.init(t.allocator);
    defer state.deinit();
    state.open = true;
    state.tab = .model_providers;
    state.prefs.Language = "zh-Hans";
    try t.expectEqualStrings("Jev 决策协议 (System One)", protocolDisplayLabel(&state, "jev"));
    state.prefs.Language = "en";
    try t.expectEqualStrings("Jev (System One)", protocolDisplayLabel(&state, "jev"));

    const Host = struct {
        s: *m.SettingsState,
        last_jev: ?pcol.JevConfig = null,
        fn paint(c: *w.UiContext, r: w.Rect) !void {
            const h: *@This() = @ptrCast(@alignCast(c.user_data.?));
            const acts = try m.paintSettingsModal(c, r, h.s);
            for (acts) |act| switch (act) {
                .set_jev_config => |cfg| h.last_jev = cfg,
                else => {},
            };
        }
        fn region(c: *w.UiContext, key: u64) ?w.Rect {
            for (c.layout.regions.items) |rg| if (rg.id == key) return rg.rect.intersect(rg.clip);
            return null;
        }
    };
    var host = Host{ .s = &state };
    tester.setView(Host.paint, &host);

    // 2. Disabled Jev provider: hasConfiguredJevProvider is false -> opt-in switches cannot be toggled.
    const disabled_jev = [_]pcol.ProviderConfig{.{
        .id = "typesafe-jev",
        .name = "TypeSafe AI (Jev)",
        .api = "jev",
        .base_url = "https://api.typesafe.ai",
        .enabled = false,
        .models = &.{.{ .id = "jev-1.16.0", .name = "Jev 1.16", .enabled = true }},
    }};
    state.data.settings.model_providers = &disabled_jev;
    state.provider = providerId("typesafe-jev", false);
    state.provider_config_open = false;
    try tester.frame();
    try t.expect(!pcol.hasConfiguredJevProvider(state.data.settings.model_providers));
    const base_key = m.keyed(id("jev.integrations"), "studio.jev");
    const dag_sw_disabled = Host.region(tester.ctx, w.childId(base_key, 2)) orelse return error.MissingDagJevToggle;
    try tester.click(dag_sw_disabled.x + dag_sw_disabled.w / 2, dag_sw_disabled.y + dag_sw_disabled.h / 2);
    try tester.frame();
    try t.expect(host.last_jev == null);
    try t.expect(!state.data.settings.jev.dag_judge_enabled);

    // 3. Enabled Jev provider: all 3 switches unlock and emit `.set_jev_config` when clicked manually.
    const enabled_jev = [_]pcol.ProviderConfig{.{
        .id = "typesafe-jev",
        .name = "TypeSafe AI (Jev)",
        .api = "jev",
        .base_url = "https://api.typesafe.ai",
        .enabled = true,
        .models = &.{.{ .id = "jev-1.16.0", .name = "Jev 1.16", .enabled = true }},
    }};
    state.data.settings.model_providers = &enabled_jev;
    try tester.frame();
    try t.expect(pcol.hasConfiguredJevProvider(state.data.settings.model_providers));

    for ([_]usize{ 2, 3, 4 }) |idx| {
        const sw = Host.region(tester.ctx, w.childId(base_key, idx)) orelse return error.MissingJevToggle;
        try tester.click(sw.x + sw.w / 2, sw.y + sw.h / 2);
        try tester.frame();
    }
    try t.expect(host.last_jev != null);
    try t.expect(host.last_jev.?.dag_judge_enabled);
    try t.expect(host.last_jev.?.handoff_prune_enabled);
    try t.expect(host.last_jev.?.bot_approval_enabled);
}

test "Add Provider and wizard steps show the selected form without a page transition" {
    const t = std.testing;
    const tester = try ui.tester.Tester.init(t.allocator, 1280, 860, true);
    defer tester.deinit();
    tester.ctx.palette = ui.theme.palette(.spring_missive, false);
    tester.ctx.scheduler.reduce_motion = false;

    var state = m.SettingsState.init(t.allocator);
    defer state.deinit();
    state.open = true;
    state.tab = .model_providers;
    state.prefs.Language = "zh-Hans";

    const Host = struct {
        s: *m.SettingsState,
        fn paint(c: *w.UiContext, r: w.Rect) !void {
            const h: *@This() = @ptrCast(@alignCast(c.user_data.?));
            _ = try m.paintSettingsModal(c, r, h.s);
        }
        fn region(c: *w.UiContext, key: u64) ?w.Rect {
            for (c.layout.regions.items) |rg| if (rg.id == key) return rg.rect.intersect(rg.clip);
            return null;
        }
    };
    var host = Host{ .s = &state };
    tester.setView(Host.paint, &host);

    try tester.frame();
    const add_btn = Host.region(tester.ctx, id("provider.header.add")) orelse return error.MissingHeaderAddButton;
    try tester.click(add_btn.x + add_btn.w / 2, add_btn.y + add_btn.h / 2);
    try tester.advance(16);
    try t.expect(state.new_provider != null);
    try t.expectEqual(0, state.provider_wizard_step);
    try t.expect(Host.region(tester.ctx, id("provider.wizard.close")) != null);
    try t.expectEqual(0, tester.ctx.animationRate());
    const key = providerId("custom-1", false);
    const card0 = Host.region(tester.ctx, w.childId(id("provider.preset"), 0)) orelse return error.MissingPresetCard;
    try tester.click(card0.x + card0.w / 2, card0.y + card0.h / 2);
    try tester.frame();
    try t.expectEqual(@as(u8, 1), state.provider_wizard_step);
    try t.expect(Host.region(tester.ctx, w.childId(key, 2)) != null);
    try t.expect(Host.region(tester.ctx, w.childId(id("provider.preset"), 0)) == null);
    try t.expectEqual(0, tester.ctx.animationRate());
}

test "provider wizard stages model edits and animates save, discovery, retry, and completion" {
    const t = std.testing;
    const tester = try ui.tester.Tester.init(t.allocator, 1280, 900, false);
    defer tester.deinit();
    var state = m.SettingsState.init(t.allocator);
    defer state.deinit();
    state.open = true;
    state.tab = .model_providers;
    state.prefs.Language = "zh-Hans";
    state.new_provider = 1;
    var jobs: m.ProviderSync.Map = .empty;
    defer jobs.deinit(t.allocator);
    state.data.provider_syncs = &jobs;

    const Host = struct {
        s: *m.SettingsState,
        saves: usize = 0,
        retries: usize = 0,
        fn paint(c: *w.UiContext, r: w.Rect) !void {
            const h: *@This() = @ptrCast(@alignCast(c.user_data.?));
            for (try m.paintSettingsModal(c, r, h.s)) |act| switch (act) {
                .provider_save => |cfg| {
                    h.saves += 1;
                    try std.testing.expectEqualStrings("openai", cfg.id);
                    try std.testing.expectEqualStrings("test", cfg.headers.?.map.get("X-Client").?);
                    try std.testing.expect(!cfg.models.?[0].enabled);
                },
                .provider_fetch_models => h.retries += 1,
                else => {},
            };
        }
        fn click(test_view: *ui.tester.Tester, key: u64) !void {
            for (test_view.ctx.layout.regions.items) |rg| {
                if (rg.id != key) continue;
                const hit = rg.rect.intersect(rg.clip);
                if (hit.isEmpty()) continue;
                try test_view.click(hit.x + hit.w / 2, hit.y + hit.h / 2);
                try test_view.advance(16);
                return;
            }
            return error.MissingProviderControl;
        }
    };
    var host = Host{ .s = &state };
    tester.setView(Host.paint, &host);
    const key = providerId("custom-1", false);
    const saved = providerId("openai", false);
    var frame = m.Frame{ .s = &state, .c = tester.ctx };
    try choosePreset(&frame, key, provider_presets[0]);
    try tester.frame();
    try tester.advance(320);
    state.provider_header_rows = 1;
    try (try state.editor(w.childId(w.childId(key, 42), 0), "", false)).setText("X-Client");
    try (try state.editor(w.childId(w.childId(key, 43), 0), "", false)).setText("test");
    state.provider_wizard_step = 2;
    try tester.frame();
    try tester.advance(320);
    try Host.click(tester, w.childId(w.childId(w.childId(key, 80), 0), 0));
    try t.expectEqual(0, host.saves);
    try Host.click(tester, w.childId(key, 5));
    try t.expectEqual(1, host.saves);
    try jobs.put(t.allocator, "openai", .{ .phase = .saving, .added = true });
    const job = jobs.getPtr("openai").?;
    try tester.advance(16);
    try t.expect(tester.ctx.state.getPtr(w.childId(key, id("provider.save.state"))).?.tween.?.active);
    try tester.advance(320);
    try t.expectError(error.MissingProviderControl, Host.click(tester, w.childId(key, 5)));

    job.phase = .fetching;
    state.data.settings.model_providers = &.{.{ .id = "openai", .api = "openai-responses", .enabled = true, .base_url = "http://localhost" }};
    try tester.advance(16);
    try tester.advance(320);
    try t.expect(state.new_provider == null and state.provider == saved and !state.provider_config_open);
    try t.expectError(error.MissingProviderControl, Host.click(tester, w.childId(saved, 4)));
    job.phase = .fetch_failed;
    try tester.advance(16);
    try t.expect(tester.ctx.state.getPtr(w.childId(saved, id("provider.sync.status"))).?.tween.?.active);
    try tester.advance(320);
    try Host.click(tester, w.childId(saved, 4));
    try t.expectEqual(1, host.retries);
    job.phase = .updating;
    try tester.advance(16);
    try tester.advance(300);
    job.* = .{ .phase = .ready, .count = 1, .completed_at = tester.ctx.now };
    state.data.settings.model_providers = &.{.{ .id = "openai", .api = "openai-responses", .enabled = true, .models = &.{.{ .id = "latest", .enabled = true }} }};
    try tester.advance(16);
    const reveal = w.childId(saved, id("provider.catalog.reveal"));
    try t.expect(tester.ctx.state.getPtr(reveal).?.tween.?.active);
    try tester.advance(320);
    try t.expect(!tester.ctx.state.getPtr(reveal).?.tween.?.active);
    try t.expectEqualStrings("latest", state.provider_models_draft.items[0].id);
    tester.ctx.scheduler.reduce_motion = true;
    job.phase = .fetching;
    try tester.advance(16);
    try t.expect(!tester.ctx.state.getPtr(reveal).?.tween.?.active);
    try t.expectEqual(1, host.saves);
}

test "provider sidebar and details commit rapid switches in the same frame" {
    const t = std.testing;
    const tester = try ui.tester.Tester.init(t.allocator, 1180, 760, false);
    defer tester.deinit();
    tester.ctx.palette = ui.theme.palette(.spring_missive, false);

    var state = m.SettingsState.init(t.allocator);
    defer state.deinit();
    state.open = true;
    state.tab = .model_providers;
    state.prefs.Language = "zh-Hans";

    const runtimes = [_]pcol.RuntimeInfo{
        .{ .ID = "codex", .Name = "Codex", .Available = true },
        .{ .ID = "agy", .Name = "AGY", .Available = true },
        .{ .ID = "claude", .Name = "Claude Code", .Available = true },
    };
    state.data.runtimes = &runtimes;
    state.provider = providerId("codex", true);

    const Host = struct {
        s: *m.SettingsState,
        fn paint(c: *w.UiContext, r: w.Rect) !void {
            const h: *@This() = @ptrCast(@alignCast(c.user_data.?));
            _ = try m.paintSettingsModal(c, r, h.s);
        }
        fn region(c: *w.UiContext, key: u64) ?w.Rect {
            for (c.layout.regions.items) |rg| if (rg.id == key) return rg.rect.intersect(rg.clip);
            return null;
        }
    };
    var host = Host{ .s = &state };
    tester.setView(Host.paint, &host);
    try tester.frame();
    try tester.frame();

    for ([_]m.Str{ "agy", "claude", "agy" }) |rid| {
        const key = providerId(rid, true);
        const row = Host.region(tester.ctx, key) orelse return error.MissingProviderRow;
        try tester.click(row.x + row.w / 2, row.y + row.h / 2);
        try tester.advance(8);
        try t.expectEqual(key, state.provider.?);
        try t.expect(!ui.liquid.inFlight(tester.ctx, id("provider.rail.pill")));
        try t.expectEqual(0, tester.ctx.animationRate());
    }
}

test "the fingerprint button restores a hidden Codex round, including a result that arrived while hidden" {
    const t = std.testing;
    const Host = struct {
        s: *m.SettingsState,
        jobs: m.FingerprintJob.Map = .empty,
        starts: usize = 0,
        reads: usize = 0,
        fn paint(c: *w.UiContext, view: w.Rect) !void {
            const h: *@This() = @ptrCast(@alignCast(c.user_data.?));
            for (try m.paintSettingsModal(c, view, h.s)) |act| switch (act) {
                .provider_fingerprint_start => |req| {
                    try t.expectEqual(h.starts != 0, req.rerun);
                    h.starts += 1;
                    try t.expect(req.codex_oauth);
                    try h.jobs.put(t.allocator, req.target(), .{ .status = .{
                        .job_id = "fp_1",
                        .phase = "sampling",
                        .samples = &.{.{ .index = 0, .count = 72, .expected_count = 331, .state = "streaming" }},
                    } });
                },
                .provider_fingerprint_status => |job| {
                    try t.expectEqualStrings("fp_1", job);
                    h.reads += 1;
                },
                .provider_fingerprint_cancel => return error.UnexpectedCancel,
                else => {},
            };
        }
        fn click(tester: *ui.tester.Tester, key: u64) !void {
            const r = for (tester.ctx.layout.regions.items) |item| {
                if (item.id == key) break item.rect.intersect(item.clip);
            } else return error.MissingButton;
            try tester.click(r.x + r.w / 2, r.y + r.h / 2);
            try tester.advance(16);
            try tester.advance(250);
        }
    };
    const tester = try ui.tester.Tester.init(t.allocator, 1180, 820, false);
    defer tester.deinit();
    tester.ctx.scheduler.reduce_motion = true;
    var state = m.SettingsState.init(t.allocator);
    defer state.deinit();
    state.show(.model_providers);
    state.provider = providerId("codex", true);
    state.data.runtimes = &.{.{
        .ID = "codex",
        .Name = "Codex",
        .Available = true,
        .Account = .{ .logged_in = true, .auth_method = "chatgpt" },
        .Models = &.{.{ .id = "gpt-6.3-astra", .name = "GPT-6.3-Astra", .is_default = true }},
    }};
    var host = Host{ .s = &state };
    defer host.jobs.deinit(t.allocator);
    state.data.fingerprint_jobs = &host.jobs;
    tester.setView(Host.paint, &host);
    try tester.frame();
    const button = w.childId(modelId(providerId("codex", true), "gpt-6.3-astra"), 6);
    try Host.click(tester, button);
    try t.expect(state.fingerprint_open);
    for (0..3) |_| {
        try Host.click(tester, m.id("fingerprint.close"));
        try t.expect(!state.fingerprint_open);
        try Host.click(tester, button);
        try t.expect(state.fingerprint_open);
        try t.expectEqual(72, state.fingerprintStatus().?.samples.?[0].count);
    }
    try t.expectEqual(1, host.starts);
    try t.expectEqual(3, host.reads);
    try Host.click(tester, m.id("fingerprint.close"));
    host.jobs.getPtr(state.fingerprint_target).?.status.phase = "done";
    try Host.click(tester, button);
    try t.expectEqualStrings("done", state.fingerprintStatus().?.phase);
    try t.expectEqual(1, host.starts);
    try t.expectEqual(3, host.reads);
    try Host.click(tester, m.id("fingerprint.rerun"));
    try t.expectEqual(2, host.starts);
}

test "model studio grid selection glides with 2D Liquid Glass lens, supports drag-to-select, isolates child controls, and settles to 0 FPS" {
    const t = std.testing;
    const tester = try ui.tester.Tester.init(t.allocator, 1180, 820, false);
    defer tester.deinit();
    tester.ctx.palette = ui.theme.palette(.spring_missive, false);
    tester.ctx.palette.glass_level = 0.65;

    var state = m.SettingsState.init(t.allocator);
    defer state.deinit();
    state.open = true;
    state.tab = .model_providers;
    state.prefs.Language = "zh-Hans";

    const models = [_]pcol.ModelInfo{
        .{ .id = "gpt-6.3-astra", .name = "GPT-6.3-Astra", .efforts = &.{ "low", "medium", "high" }, .default_effort = "medium", .is_default = true },
        .{ .id = "gpt-6.2-astra", .name = "GPT-6.2-Astra", .efforts = &.{ "low", "medium", "high" } },
        .{ .id = "gpt-6.2-sol", .name = "GPT-6.2-Sol", .efforts = &.{ "low", "medium", "high" } },
        .{ .id = "gpt-6.1-terra", .name = "GPT-6.1 Terra", .efforts = &.{ "low", "medium", "high" } },
    };
    const runtimes = [_]pcol.RuntimeInfo{
        .{ .ID = "codex", .Name = "Codex", .Available = true, .Models = &models },
    };
    state.data.runtimes = &runtimes;
    state.prefs.LastRuntime = "codex";
    state.prefs.LastModel = "gpt-6.3-astra";
    state.prefs.LastEffort = "medium";
    const prov_key = providerId("codex", true);
    state.provider = prov_key;

    const Host = struct {
        s: *m.SettingsState,
        last_model: m.Str = "",
        fav_toggles: usize = 0,
        fn paint(c: *w.UiContext, r: w.Rect) !void {
            const h: *@This() = @ptrCast(@alignCast(c.user_data.?));
            const acts = try m.paintSettingsModal(c, r, h.s);
            for (acts) |act| {
                switch (act) {
                    .select_model_default => |pick| {
                        h.last_model = pick.model;
                        h.s.prefs.LastModel = pick.model;
                    },
                    .runtime_set_default => |rd| {
                        h.last_model = rd.model;
                        h.s.prefs.LastModel = rd.model;
                    },
                    .toggle_favorite_model => h.fav_toggles += 1,
                    else => {},
                }
            }
        }
        fn region(c: *w.UiContext, key: u64) ?w.Rect {
            for (c.layout.regions.items) |rg| if (rg.id == key) return rg.rect.intersect(rg.clip);
            return null;
        }
    };
    var host = Host{ .s = &state };
    tester.setView(Host.paint, &host);
    try tester.frame();
    for (0..45) |_| try tester.advance(16);
    try t.expectEqual(@as(u32, 0), tester.ctx.animationRate());

    const mid0 = modelId(prov_key, "gpt-6.3-astra");
    const mid1 = modelId(prov_key, "gpt-6.2-astra");
    const mid3 = modelId(prov_key, "gpt-6.1-terra");
    const lens_key = w.childId(id("models.grid.lens"), prov_key);

    // 1. Clicking card 1 (right column) commits it, launches 2D traveling Liquid Glass lens, and settles to 0 FPS.
    const r1 = Host.region(tester.ctx, mid1) orelse return error.MissingCard1;
    try tester.click(r1.x + r1.w * 0.5, r1.y + r1.h * 0.5);
    try tester.advance(16);
    try t.expectEqualStrings("gpt-6.2-astra", host.last_model);
    try t.expect(ui.liquid.inFlight(tester.ctx, lens_key));
    for (0..80) |_| try tester.advance(16);
    try t.expect(!ui.liquid.inFlight(tester.ctx, lens_key));
    try t.expectEqual(@as(u32, 0), tester.ctx.animationRate());

    // 2. Pressing card 1 and dragging diagonally to card 3 commits card 3 on release and settles to 0 FPS.
    const r1_now = Host.region(tester.ctx, mid1) orelse return error.MissingCard1Now;
    const r3 = Host.region(tester.ctx, mid3) orelse return error.MissingCard3;
    try tester.mouseDown(r1_now.x + r1_now.w * 0.5, r1_now.y + r1_now.h * 0.5);
    try tester.advance(16);
    try tester.moveMouse(r3.x + r3.w * 0.5, r3.y + r3.h * 0.5);
    try tester.advance(16);
    try t.expect(ui.liquid.inFlight(tester.ctx, lens_key));
    try tester.mouseUp(r3.x + r3.w * 0.5, r3.y + r3.h * 0.5);
    try tester.advance(16);
    try t.expectEqualStrings("gpt-6.1-terra", host.last_model);
    for (0..80) |_| try tester.advance(16);
    try t.expectEqual(@as(u32, 0), tester.ctx.animationRate());

    // 3. Clicking card 0's favorite star toggles favorite without changing the selected model.
    const star0 = Host.region(tester.ctx, w.childId(mid0, 0)) orelse return error.MissingStar0;
    try tester.click(star0.x + star0.w * 0.5, star0.y + star0.h * 0.5);
    try tester.advance(16);
    try t.expectEqual(@as(usize, 1), host.fav_toggles);
    try t.expectEqualStrings("gpt-6.1-terra", host.last_model);
}
