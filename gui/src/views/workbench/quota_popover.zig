//! Header quota snapshot. Built-in subscriptions arrive with runtime discovery,
//! while custom providers arrive through providers.quotas.
const std = @import("std");
const b = @import("mod.zig");
const models = @import("model_catalog.zig");
const Provider = b.p.ProviderQuotaInfo;
const Bucket = b.p.QuotaBucket;
const Color = b.w.Color;
const rect = b.rect;
const alpha = b.ui.theme.withAlpha;
const eql = std.ascii.eqlIgnoreCase;
const sweep_id = b.id("quota.bucket.sweep");
const shimmer_id = b.id("quota.shimmer.fold");

const quota_view = b.app.quota_display;
const isBalance = quota_view.balance;
// OpenCode quotas come from configured providers, not runtime accounts.
const runtime_ids = quota_view.order[0 .. quota_view.order.len - 1].*;

fn isBuiltin(id: []const u8) bool {
    for (runtime_ids) |key| if (eql(id, key)) return true;
    return false;
}

fn planName(a: std.mem.Allocator, plan: []const u8) ![]const u8 {
    if (plan.len == 0) return plan;
    for (plan) |ch| if (!std.ascii.isLower(ch)) return plan;
    const display = try a.dupe(u8, plan);
    display[0] = std.ascii.toUpper(display[0]);
    return display;
}

fn authMethodDisplay(s: *const b.WorkbenchState, id: []const u8, raw: []const u8) []const u8 {
    const method = std.mem.trim(u8, raw, " \t\r\n");
    const oauth = eql(method, "oauth");
    if (b.same(id, "agy") and (oauth or method.len == 0 or eql(method, "google_oauth"))) return s.tr("Google account", "Google 账号");
    if (eql(method, "google") or eql(method, "oauth-personal") or eql(method, "oauth-business")) return s.tr("Google account", "Google 账号");
    if (b.same(id, "codex") and (oauth or method.len == 0)) return s.tr("ChatGPT account", "ChatGPT 账号");
    if (b.same(id, "claude") and (oauth or eql(method, "claude"))) return s.tr("Claude account", "Claude 账号");
    if (eql(method, "chatgpt") and !b.same(id, "pi")) return s.tr("ChatGPT account", "ChatGPT 账号");
    if (eql(method, "openai") or eql(method, "openai-codex") or eql(method, "chatgpt")) return s.tr("OpenAI account", "OpenAI 账号");
    if (oauth or eql(method, "oauth_token") or eql(method, "claudeai")) {
        if (b.same(id, "claude")) return s.tr("Anthropic OAuth", "Anthropic OAuth 账号");
        if (b.same(id, "pi")) return s.tr("OpenAI account", "OpenAI 账号");
        return s.tr("OAuth account", "OAuth 账号");
    }
    if (method.len == 0) {
        if (b.same(id, "pi")) return s.tr("Provider credentials", "模型供应商凭据");
        if (b.same(id, "dim")) return "DimAgent account / API";
        return s.tr("Signed in", "已登录");
    }
    if (eql(method, "none") or eql(method, "unknown")) return "";
    if (eql(method, "api_key") or eql(method, "apikey") or eql(method, "gemini-api-key")) return s.tr("API Key", "API Key 认证");
    if (eql(method, "openai_api_key")) return "OpenAI API Key";
    if (eql(method, "codex_bridge")) return s.tr("OpenAI account · Bridged via Codex", "OpenAI 账号 · 已复用 Codex 认证与模型");
    if (eql(method, "oauth+api_key")) return s.tr("OAuth & API Key", "OAuth 与 API Key");
    if (eql(method, "custom_providers")) return s.tr("Custom model providers", "自定义模型供应商");
    if (eql(method, "auth_token")) return s.tr("Auth Token", "Auth Token 认证");
    if (b.same(id, "codex")) {
        for ([_][]const u8{ "Pro", "Plus", "Team", "Max", "Free" }) |tier| if (eql(method, tier)) return tier;
    }
    return method;
}

fn mergeQuota(runtime: ?b.p.QuotaInfo, provider: ?b.p.QuotaInfo) ?b.p.QuotaInfo {
    var quota = provider orelse return runtime;
    const probe = runtime orelse return quota;
    if (quota.buckets == null or quota.buckets.?.len == 0) quota.buckets = probe.buckets;
    quota.credits = b.fallback(quota.credits, probe.credits);
    quota.unlimited = quota.unlimited or probe.unlimited;
    quota.note = b.fallback(quota.note, probe.note);
    if (!quota.reset_credits_known and quota.reset_credits == 0) {
        quota.reset_credits = probe.reset_credits;
        quota.reset_credits_known = probe.reset_credits_known;
    }
    return quota;
}

fn isNonOAuthAccount(id: []const u8, account: b.p.AccountInfo) bool {
    if (!account.isUsable()) return true;
    const m = std.mem.trim(u8, account.auth_method, " \t\r\n");
    const endpoint = std.mem.trim(u8, account.endpoint, " \t\r\n");
    if (endpoint.len > 0 and !(eql(id, "dim") and eql(m, "oauth"))) return true;
    return eql(m, "auth_token") or eql(m, "api_key") or eql(m, "apikey") or
        eql(m, "openai_api_key") or eql(m, "anthropic_api_key") or
        eql(m, "gemini-api-key") or eql(m, "gemini_api_key") or
        eql(m, "custom_providers") or eql(m, "custom_provider") or
        eql(m, "codex_bridge") or eql(m, "bearer") or eql(m, "token") or
        eql(m, "none") or eql(m, "unknown");
}

fn hasQuotaData(q: Provider) bool {
    if (std.mem.trim(u8, q.balance, " \t\r\n").len > 0) return true;
    if (std.mem.trim(u8, q.balance_sub, " \t\r\n").len > 0) return true;
    if (std.mem.trim(u8, q.@"error", " \t\r\n").len > 0) return true;
    const info = q.quota orelse return false;
    if (buckets(q).len > 0) return true;
    if (info.unlimited) return true;
    if (std.mem.trim(u8, info.credits, " \t\r\n").len > 0) return true;
    if (std.mem.trim(u8, info.note, " \t\r\n").len > 0) return true;
    return info.reset_credits > 0;
}

fn runtimeProvider(f: *b.Frame, id: []const u8) !?Provider {
    const rt = for (f.s.runtimes) |rt| {
        if (b.same(models.runtimeID(rt), id)) break rt;
    } else b.p.RuntimeInfo{};
    const account = rt.Account orelse b.p.AccountInfo{};
    if (account.isExpired()) {
        var expired_row: Provider = .{
            .provider_id = id,
            .provider_name = b.fallback(rt.Name, id),
            .plan = try planName(f.c.temp(), std.mem.trim(u8, account.plan, " \t\r\n")),
            .@"error" = if (account.isVerificationRequired())
                f.s.tr("Account verification required — sign in again", "账号需要验证，请重新登录")
            else
                f.s.tr("Session expired — sign in again", "登录已失效，请重新登录"),
        };
        if (expired_row.plan.len == 0) expired_row.plan = authMethodDisplay(f.s, id, account.auth_method);
        return expired_row;
    }
    var row = for (f.s.quotas) |q| {
        if (!isBalance(q) and eql(q.provider_id, id)) break q;
    } else row: {
        if (rt.Quota == null) {
            if (!rt.Available or isNonOAuthAccount(id, account)) return null;
        }
        break :row Provider{};
    };
    row.provider_id = id;
    row.provider_name = b.fallback(row.provider_name, rt.Name);
    row.quota = mergeQuota(rt.Quota, row.quota);
    if (!hasQuotaData(row)) return null;
    const plan = b.fallback(std.mem.trim(u8, row.plan, " \t\r\n"), std.mem.trim(u8, account.plan, " \t\r\n"));
    row.plan = try planName(f.c.temp(), plan);
    if (row.plan.len == 0 and (account.auth_method.len > 0 or account.logged_in or row.quota != null))
        row.plan = authMethodDisplay(f.s, id, account.auth_method);
    return row;
}

const OrderedProvider = quota_view.Row;

pub fn providers(f: *b.Frame) ![]const Provider {
    const a = f.c.temp();
    var rows: std.ArrayList(Provider) = .empty;
    for (runtime_ids) |id| if (try runtimeProvider(f, id)) |row| try rows.append(a, row);

    const configs = if (f.store.settings) |settings| settings.value.settings.model_providers orelse &.{} else &.{};
    var custom: std.ArrayList(OrderedProvider) = .empty;
    for (f.s.quotas) |q| {
        if (isBalance(q)) {
            if (std.mem.trim(u8, q.balance, " \t\r\n").len == 0 or q.@"error".len > 0) continue;
        } else {
            if (isBuiltin(q.provider_id)) continue;
            if (!hasQuotaData(q)) continue;
        }
        var row = q;
        const index = quota_view.configIndex(configs, q);
        if (index < configs.len) {
            if (!configs[index].enabled) continue;
            if (std.mem.trim(u8, row.provider_name, " \t\r\n").len == 0) row.provider_name = configs[index].name;
        }
        row.plan = try planName(a, std.mem.trim(u8, row.plan, " \t\r\n"));
        try custom.append(a, .{ .provider = row, .config_index = index });
    }
    std.mem.sort(OrderedProvider, custom.items, {}, OrderedProvider.lessThan);
    for (custom.items) |entry| try rows.append(a, entry.provider);
    return rows.items;
}

fn buckets(q: Provider) []const Bucket {
    return if (q.quota) |v| v.buckets orelse &.{} else &.{};
}

fn remaining(bucket: Bucket) f32 {
    return @floatCast(std.math.clamp(100 - bucket.used_percent, 0, 100));
}

const Family = enum {
    gemini,
    claude,
    gpt,
    claude_gpt,
    unknown,

    fn covers(pool: Family, model: Family) bool {
        return pool == model or (pool == .claude_gpt and (model == .claude or model == .gpt));
    }
};

fn bucketFamily(bucket: Bucket) Family {
    for ([_][]const u8{ bucket.group, bucket.id, bucket.label }) |v| {
        if (b.contains(v, "gemini")) return .gemini;
        const claude = b.contains(v, "claude");
        const gpt = b.contains(v, "gpt");
        if ((claude and gpt) or b.contains(v, "3p")) return .claude_gpt;
        if (claude) return .claude;
        if (gpt) return .gpt;
    }
    return .unknown;
}

fn modelFamily(raw: []const u8) Family {
    const model = std.mem.trim(u8, raw, " \t\r\n");
    inline for (.{ "claude", "sonnet", "opus", "haiku" }) |id| if (b.contains(model, id)) return .claude;
    if (b.contains(model, "gpt") or b.contains(model, "codex")) return .gpt;
    inline for (.{ "o1", "o3", "o4" }) |id| if (std.ascii.startsWithIgnoreCase(model, id)) return .gpt;
    return if (model.len == 0 or b.contains(model, "gemini")) .gemini else .unknown;
}

fn agyFamily(f: *b.Frame, q: Provider) Family {
    if (!b.same(q.provider_id, "agy")) return .unknown;
    const selected = b.composer.selection(f);
    const model = model: {
        if (b.same(models.canonical(selected.runtime), "agy")) break :model selected.model;
        for (f.snap.Runs orelse &.{}) |run| {
            if (!b.same(run.State, "running") and !b.same(run.State, "dispatching")) continue;
            for (f.snap.Threads orelse &.{}) |thread| {
                if (b.same(thread.ID, run.ThreadID) and b.same(models.canonical(thread.Runtime), "agy")) break :model thread.Model;
            }
        }
        return .gemini;
    };
    if (model.len == 0) {
        if (f.store.settings) |settings| if (settings.value.settings.runtimes) |rts| if (rts.map.get("agy")) |rt| return modelFamily(rt.model);
    }
    return modelFamily(model);
}

fn tightest(q: Provider, family: Family) ?f32 {
    var all: ?f32 = null;
    var primary: ?f32 = null;
    for (buckets(q)) |bucket| {
        const pct = remaining(bucket);
        all = @min(all orelse 100, pct);
        if (family != .unknown and bucketFamily(bucket).covers(family)) primary = @min(primary orelse 100, pct);
    }
    return primary orelse all;
}

fn selectedProvider(model: b.Model) []const u8 {
    return b.fallback(model.provider, models.canonical(model.runtime));
}

// Codex reports <limitId>:primary and <limitId>:secondary. An ID may
// name a separate model pool even when the two windows have the same label.
fn modelLimit(model: []const u8, limit: []const u8) bool {
    if (limit.len == 0 or model.len < limit.len) return false;
    const start = model.len - limit.len;
    if (start != 0 and model[start - 1] != '-') return false;
    for (model[start..], limit) |ch, key| {
        if (ch == '-' and (key == ' ' or key == '_')) continue;
        if (std.ascii.toLower(ch) != std.ascii.toLower(key)) return false;
    }
    return true;
}

pub fn summary(f: *b.Frame) ?f32 {
    const selected = b.composer.selection(f);
    const provider = selectedProvider(selected);
    const model = if (std.mem.lastIndexOfScalar(u8, selected.model, '/')) |slash| selected.model[slash + 1 ..] else selected.model;
    const agy = eql(provider, "agy");
    const target = if (agy) modelFamily(model) else Family.unknown;
    var specific: ?f32 = null;
    var family: ?f32 = null;
    var shared: ?f32 = null;
    for (f.quota_providers) |q| {
        if (isBalance(q) or !eql(q.provider_id, provider)) continue;
        for (buckets(q)) |bucket| {
            const group = std.mem.trim(u8, bucket.group, " \t\r\n");
            const id = std.mem.sliceTo(bucket.id, ':');
            const pct = remaining(bucket);
            if ((!eql(group, provider) and modelLimit(model, group)) or
                (!eql(id, provider) and modelLimit(model, id)))
            {
                specific = @min(specific orelse 100, pct);
                continue;
            }
            if (agy) {
                const pool = bucketFamily(bucket);
                if (pool != .unknown) {
                    if (pool.covers(target)) family = @min(family orelse 100, pct);
                    continue;
                }
            }
            if (eql(provider, "codex")) {
                // Only the default pool is shared by ordinary Codex models.
                if (id.len != bucket.id.len and !eql(id, "codex")) continue;
                if (group.len != 0 and !eql(group, "codex") and !eql(id, "codex")) continue;
            }
            shared = @min(shared orelse 100, pct);
        }
    }
    return specific orelse family orelse shared;
}

fn health(c: *b.C, pct: f32) Color {
    return if (pct <= 5) c.palette.danger else if (pct <= 30) c.palette.warning else if (pct <= 60) c.palette.accent else c.palette.success;
}

fn fuel(c: *b.C, r: b.R, pct: f32, ink: Color, track: Color) !void {
    try c.box(r, r.h / 2, track);
    if (pct > 0) try c.box(rect(r.x, r.y, @min(r.w, @max(r.h, r.w * pct / 100)), r.h), r.h / 2, ink);
}

fn headerFuel(c: *b.C, target: f32) !f32 {
    const id = b.id("hud.quota.fuel");
    if (!c.paused() and !c.instant_transition) {
        const mem = try c.memory(id);
        if (mem.tween) |*tw| {
            if (tw.to != target) {
                // A quota update can be the first frame after minutes of idle.
                // Its entrance starts now, so only subsequent frames advance it.
                tw.retarget(target, 0.24, .softEase);
                c.animate();
                return @floatCast(tw.value);
            }
        }
    }
    return c.tween(id, target, 0.24, .softEase);
}

fn percent(c: *b.C, r: b.R, pct: f32, ink: Color) !void {
    const label = try std.fmt.allocPrint(c.temp(), "{d:.0}%", .{@round(pct)});
    try numericLabel(c, r, label, 11.5, .semibold, ink, true);
}

fn numericLabel(c: *b.C, r: b.R, label: []const u8, px: f32, weight: b.w.FontWeight, ink: Color, right: bool) !void {
    if (r.isEmpty() or label.len == 0) return;
    var line = try c.text.layoutLines(c.temp(), label, .{ .px = px * c.scale, .weight = weight, .tnum = true }, r.w * c.scale, .none, true);
    defer line.deinit();
    try line.emitGlyphs(c.scene, if (right) r.right() * c.scale - line.metrics.width else r.x * c.scale, (r.y + r.h / 2) * c.scale - line.line_height / 2, ink);
}

fn pillColors(p: b.ui.theme.Palette) struct { bg: Color, hov: Color, track: Color, bar: Color } {
    if (p.dark) {
        return .{
            .bg = alpha(b.ui.theme.hex(0xffffff), 0.085),
            .hov = alpha(b.ui.theme.hex(0xffffff), 0.135),
            .track = alpha(b.ui.theme.hex(0xffffff), 0.15),
            .bar = switch (p.preset) {
                .spring_missive => b.ui.theme.hex(0x4ac2b2),
                .nebula => b.ui.theme.hex(0xa78bfa),
                .graphite => b.ui.theme.rgba(232, 234, 242, 0.80),
                .velvet_eclipse => b.ui.theme.hex(0xcfa06a),
                .glacier_violet => b.ui.theme.hex(0xa396de),
                .wonder_horizon => b.ui.theme.hex(0xe078be),
                .aurora_slate => b.ui.theme.hex(0x4fc2b8),
            },
        };
    }
    return switch (p.preset) {
        .spring_missive => .{
            .bg = alpha(b.ui.theme.hex(0xffffff), 0.44),
            .hov = alpha(b.ui.theme.hex(0xffffff), 0.68),
            .track = b.ui.theme.rgba(36, 48, 52, 0.13),
            .bar = b.ui.theme.hex(0x1e8c80),
        },
        .nebula => .{
            .bg = alpha(b.ui.theme.hex(0xffffff), 0.44),
            .hov = alpha(b.ui.theme.hex(0xffffff), 0.68),
            .track = b.ui.theme.rgba(48, 36, 108, 0.13),
            .bar = b.ui.theme.hex(0x6d28d9),
        },
        .graphite => .{
            .bg = alpha(b.ui.theme.hex(0xffffff), 0.36),
            .hov = alpha(b.ui.theme.hex(0xffffff), 0.58),
            .track = b.ui.theme.rgba(24, 28, 36, 0.12),
            .bar = b.ui.theme.rgba(32, 36, 44, 0.76),
        },
        .velvet_eclipse => .{
            .bg = alpha(b.ui.theme.hex(0xffffff), 0.44),
            .hov = alpha(b.ui.theme.hex(0xffffff), 0.68),
            .track = b.ui.theme.rgba(62, 37, 77, 0.13),
            .bar = b.ui.theme.hex(0x9a2e4b),
        },
        .glacier_violet => .{
            .bg = alpha(b.ui.theme.hex(0xffffff), 0.44),
            .hov = alpha(b.ui.theme.hex(0xffffff), 0.68),
            .track = b.ui.theme.rgba(42, 67, 110, 0.13),
            .bar = b.ui.theme.hex(0x6e60ae),
        },
        .wonder_horizon => .{
            .bg = alpha(b.ui.theme.hex(0xffffff), 0.44),
            .hov = alpha(b.ui.theme.hex(0xffffff), 0.68),
            .track = b.ui.theme.rgba(79, 54, 92, 0.13),
            .bar = b.ui.theme.hex(0xb83e91),
        },
        .aurora_slate => .{
            .bg = alpha(b.ui.theme.hex(0xffffff), 0.44),
            .hov = alpha(b.ui.theme.hex(0xffffff), 0.68),
            .track = b.ui.theme.rgba(36, 61, 120, 0.13),
            .bar = b.ui.theme.hex(0x2b8b84),
        },
    };
}

fn summaryTooltip(f: *b.Frame, pct: ?f32) ![]const u8 {
    const selected = b.composer.selection(f);
    const provider = selectedProvider(selected);
    const a = f.c.temp();
    var out: std.ArrayList(u8) = .empty;
    for (f.quota_providers) |q| {
        if (!eql(q.provider_id, provider)) continue;
        try out.appendSlice(a, name(q));
        break;
    } else try out.appendSlice(a, models.runtimeName(provider));
    if (selected.model.len != 0) try out.print(a, " · {s}", .{selected.model});
    if (pct) |value| {
        try out.print(a, " · {d:.0}%", .{@round(value)});
    } else try out.print(a, " · {s}", .{f.s.tr("No quota data", "暂无配额数据")});
    return out.items;
}

pub fn headerPill(f: *b.Frame, right: f32, y: f32) !b.R {
    const c = f.c;
    const s = f.s;
    const pct = summary(f);
    const label = s.tr("Quota", "配额速览");
    const tw = try b.textWidth(c, label, 11.5, .medium);
    const pct_label = if (pct) |value| try std.fmt.allocPrint(c.temp(), "{d:.0}%", .{@round(value)}) else "";
    const pct_w = if (pct != null) @max(try b.tnumWidth(c, "99%", 11.5, .semibold), try b.tnumWidth(c, pct_label, 11.5, .semibold)) else 0;
    const width = if (pct != null)
        10 + 12 + 6 + tw + 8 + 36 + 8 + pct_w + 10
    else
        10 + 12 + 6 + tw + 10;
    const r = rect(right - width, y, width, 28);
    const hit = try c.control(b.id("hud.open"), r, true);
    if (hit.clicked) {
        s.quota_open = !s.quota_open;
        if (s.quota_open) {
            s.quota_list.scrollTo(0);
        }
    }
    const cols = pillColors(c.palette);
    {
        const press = try b.w.ButtonPress.begin(c, b.id("hud.open"), hit);
        defer press.apply(c, r);
        press.trackPointer(c, r);
        try b.ui.glass.paintSoftCapsule(
            c,
            r,
            hit.hovered,
            hit.pressed,
            hit.focused,
            false,
            s.quota_open,
            press.hover,
            press.lean(c, r),
            std.math.clamp(press.amount, 0, 1),
            press.light,
        );
        try c.icon(.puzzle, rect(r.x + 10, y + 8, 12, 12), if (s.quota_open) b.ui.glass.buttonInk(c.palette, .subtle, false) else c.palette.text_muted);
        try c.labelWeight(rect(r.x + 28, y, tw + 1, 28), label, 11.5, .medium, c.palette.text, false);
        if (pct) |value| {
            const ink = if (value <= 20) health(c, value) else cols.bar;
            const fuel_x = r.x + 28 + tw + 8;
            try fuel(c, rect(fuel_x, y + 11.75, 36, 4.5), try headerFuel(c, value), ink, cols.track);
            try numericLabel(c, rect(fuel_x + 36 + 8, y, pct_w + 1, 28), pct_label, 11.5, .semibold, if (value <= 20) ink else c.palette.text, true);
        }
    }
    if (hit.hovered and !s.quota_open and !hit.focused) {
        const tip = try summaryTooltip(f, pct);
        if (tip.len > 0) {
            const elapsed = c.now - c.hover_since;
            if (elapsed >= 0.45) try b.w.tooltip(c, r, tip) else c.scheduleWake(0.45 - elapsed);
        }
    }
    return r;
}

fn name(q: Provider) []const u8 {
    if (!isBalance(q) and isBuiltin(q.provider_id)) {
        if (b.same(q.provider_id, "codex")) return "Codex";
        return models.runtimeName(q.provider_id);
    }
    return b.fallback(q.provider_name, q.provider_id);
}

fn window(s: *b.WorkbenchState, bucket: Bucket) []const u8 {
    const label = b.fallback(std.mem.trim(u8, bucket.label, " \t\r\n"), bucket.id);
    if (bucket.window_minutes == 300 or eql(label, "5h") or eql(label, "5h window") or eql(label, "rolling")) return s.tr("5h", "5h 窗口");
    if (bucket.window_minutes >= 28 * 24 * 60 or eql(label, "30d") or b.contains(label, "month")) return s.tr("30d", "月额度");
    if (bucket.window_minutes == 10080 or eql(label, "7d") or b.contains(label, "week")) return s.tr("7d", "周额度");
    if (bucket.window_minutes == 1440 or eql(label, "24h") or eql(label, "1d") or b.contains(label, "daily")) return s.tr("24h", "日额度");
    if (eql(label, "key limit")) return s.tr("Key limit", "密钥限额");
    return label;
}

fn bucketLabel(f: *b.Frame, q: Provider, bucket: Bucket) ![]const u8 {
    var group = std.mem.trim(u8, bucket.group, " \t\r\n");
    if (group.len == 0 and eql(q.provider_id, "codex")) group = "Codex";
    var ungrouped = bucket;
    const raw = std.mem.trim(u8, b.fallback(bucket.label, bucket.id), " \t\r\n");
    if (eql(group, "Codex") and std.ascii.startsWithIgnoreCase(raw, "Codex")) {
        const suffix = std.mem.trimStart(u8, raw["Codex".len..], " ");
        if (!std.mem.startsWith(u8, suffix, "·")) return raw;
        ungrouped.label = std.mem.trimStart(u8, suffix["·".len..], " ");
    }
    const label = window(f.s, ungrouped);
    if (group.len == 0) return label;
    if (eql(group, "Gemini Models")) group = f.s.tr("Gemini Models", "Gemini 模型");
    if (eql(group, "Claude Models")) group = f.s.tr("Claude Models", "Claude 模型");
    if (eql(group, "Claude + GPT Models") or eql(group, "Claude and GPT models") or eql(group, "Claude & GPT Models"))
        group = f.s.tr("Claude and GPT models", "Claude 与 GPT 模型");
    if (label.len == 0) return group;
    return std.fmt.allocPrint(f.c.temp(), "{s} · {s}", .{ group, label });
}

// The C runtime converts each instant separately, including daylight-saving changes.
const LocalTime = extern struct {
    second: c_int,
    minute: c_int,
    hour: c_int,
    day: c_int,
    month: c_int,
    year: c_int,
    weekday: c_int,
    yearday: c_int,
    is_dst: c_int,
    // Darwin and Linux extend struct tm after the nine standard fields.
    utc_offset: c_long,
    zone: ?[*:0]const u8,

    extern "c" fn _localtime64_s(out: *LocalTime, stamp: *const i64) c_int;
    extern "c" fn localtime_r(stamp: *const std.c.time_t, out: *LocalTime) ?*LocalTime;

    fn from(stamp: i64) ?LocalTime {
        var result: LocalTime = std.mem.zeroes(LocalTime);
        if (@import("builtin").os.tag == .windows) {
            if (_localtime64_s(&result, &stamp) != 0) return null;
        } else {
            const raw = std.math.cast(std.c.time_t, stamp) orelse return null;
            _ = localtime_r(&raw, &result) orelse return null;
        }
        return result;
    }

    fn daysUntil(start: LocalTime, end: LocalTime) c_int {
        if (start.year == end.year) return end.yearday - start.yearday;
        if (end.year != start.year + 1) return 7;
        return @as(c_int, std.time.epoch.getDaysInYear(@intCast(start.year + 1900))) - start.yearday + end.yearday;
    }
};

fn shortEta(a: std.mem.Allocator, seconds: i64) ![]const u8 {
    const total: u64 = @intCast(@max(0, seconds));
    const hours = total / 3600;
    const minutes = (total / 60) % 60;
    if (hours >= 24) {
        const days = hours / 24;
        const rem_h = hours % 24;
        return std.fmt.allocPrint(a, "{d}d {d:0>2}h", .{ days, rem_h });
    }
    if (hours == 0) return std.fmt.allocPrint(a, "{d}m", .{@max(@as(u64, 1), minutes)});
    return std.fmt.allocPrint(a, "{d}h {d:0>2}m", .{ hours, minutes });
}

pub fn countdown(f: *b.Frame, stamp: i64) ![]const u8 {
    const reset = if (stamp >= 1_000_000_000_000) @divTrunc(stamp, 1000) else stamp;
    if (reset <= 0 or f.s.now_unix <= 0) return "";
    if (reset <= f.s.now_unix) return f.s.tr("Soon", "即将刷新");
    const a = f.c.temp();
    const seconds = reset - f.s.now_unix;
    const eta = try shortEta(a, seconds);
    const start = LocalTime.from(f.s.now_unix) orelse return eta;
    const end = LocalTime.from(reset) orelse return eta;
    const days = start.daysUntil(end);
    const clock = try std.fmt.allocPrint(a, "{d:0>2}:{d:0>2}", .{ @as(u8, @intCast(end.hour)), @as(u8, @intCast(end.minute)) });
    if (days == 0 and seconds < 86400) return std.fmt.allocPrint(a, "{s} · {s}", .{ clock, eta });
    const day = switch (days) {
        0 => f.s.tr("Today", "今天"),
        1 => f.s.tr("Tom", "明天"),
        2...6 => day: {
            const en = [_][]const u8{ "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" };
            const zh = [_][]const u8{ "周日", "周一", "周二", "周三", "周四", "周五", "周六" };
            const i: usize = @intCast(end.weekday);
            break :day f.s.tr(en[i], zh[i]);
        },
        else => try std.fmt.allocPrint(a, "{d:0>2}/{d:0>2}", .{ @as(u8, @intCast(end.month + 1)), @as(u8, @intCast(end.day)) }),
    };
    return std.fmt.allocPrint(a, "{s} {s} · {s}", .{ day, clock, eta });
}

fn detail(s: *b.WorkbenchState, q: Provider) []const u8 {
    if (q.@"error".len > 0) return q.@"error";
    if (q.balance.len > 0) return q.balance;
    if (buckets(q).len == 0) return if (q.quota != null and q.quota.?.unlimited) s.tr("Unlimited", "无限制") else s.tr("No quota windows", "暂无配额窗口");
    return "";
}

fn hasCredits(q: Provider) bool {
    const info = q.quota orelse return false;
    return info.credits.len > 0 or info.reset_credits > 0;
}

// Group only the integer digits, preserving precision, trailing zeroes and any currency symbol.
fn groupedAmount(a: std.mem.Allocator, raw: []const u8, currency_len: usize) ![]const u8 {
    var start = currency_len;
    if (start < raw.len and (raw[start] == '-' or raw[start] == '+')) start += 1;
    var end = start;
    while (end < raw.len and std.ascii.isDigit(raw[end])) end += 1;
    if (end - start <= 3) return raw;
    if (end < raw.len) {
        if (raw[end] != '.' or end + 1 == raw.len) return raw;
        for (raw[end + 1 ..]) |ch| if (!std.ascii.isDigit(ch)) return raw;
    }
    const out = try a.alloc(u8, raw.len + (end - start - 1) / 3);
    @memcpy(out[0..start], raw[0..start]);
    var pos = start;
    for (start..end) |i| {
        if (i > start and (end - i) % 3 == 0) {
            out[pos] = ',';
            pos += 1;
        }
        out[pos] = raw[i];
        pos += 1;
    }
    @memcpy(out[pos..], raw[end..]);
    return out;
}

fn creditLabel(f: *b.Frame, info: b.p.QuotaInfo) ![]const u8 {
    const a = f.c.temp();
    const raw = std.mem.trim(u8, info.credits, " \t\r\n");
    const amount = amount: {
        if (raw.len == 0) break :amount "";
        for ([_][]const u8{ "$", "¥", "€", "£" }) |currency| {
            if (std.mem.startsWith(u8, raw, currency)) break :amount try groupedAmount(a, raw, currency.len);
        }
        break :amount try std.fmt.allocPrint(a, "{s} {s}", .{ try groupedAmount(a, raw, 0), f.s.tr("Credits", "积分余额") });
    };
    if (info.reset_credits <= 0) return amount;
    const resets = if (f.s.language == .en)
        try std.fmt.allocPrint(a, "{d} resets", .{info.reset_credits})
    else
        try std.fmt.allocPrint(a, "可用 {d} 次", .{info.reset_credits});
    return if (amount.len == 0) resets else std.fmt.allocPrint(a, "{s} · {s}", .{ amount, resets });
}

fn sectionHeight(s: *b.WorkbenchState, q: Provider, index: usize) f32 {
    const separator: f32 = if (index == 0) 0 else 13;
    const credits: f32 = if (hasCredits(q)) 18 else 0;
    const extra: f32 = if (detail(s, q).len > 0) 20 else 0;
    return separator + 2 + 20 + 7 + 32 * b.num(buckets(q).len) + credits + extra + 2;
}

fn bucketRow(f: *b.Frame, r: b.R, q: Provider, bucket: Bucket, index: usize, entered: f64) !void {
    const c = f.c;
    if (r.intersect(c.layer.clip).isEmpty()) return;
    const value = remaining(bucket);
    const color = health(c, value);
    const eta = try countdown(f, bucket.resets_at);
    const pct = rect(r.right() - 42, r.y, 42, 18);
    const eta_width = @min(r.w * 0.45, try b.tnumWidth(c, eta, 10.5, .regular) + 2);
    const eta_rect = rect(pct.x - 8 - eta_width, r.y, eta_width, 18);
    const label_right = if (eta.len == 0) pct.x else eta_rect.x;
    try c.labelWeight(rect(r.x, r.y, label_right - 8 - r.x, 18), try bucketLabel(f, q, bucket), 11.5, .medium, c.palette.text_muted, false);
    try numericLabel(c, eta_rect, eta, 10.5, .regular, c.palette.text_subtle, true);
    try percent(c, pct, value, color);

    const elapsed = c.now - entered - @as(f64, @floatFromInt(index)) * 0.045;
    var shown = value;
    if (!c.paused() and !c.instant_transition and elapsed < 0.42) {
        const u = std.math.clamp(elapsed / 0.42, 0, 1);
        shown *= @floatCast(b.core.motion.Easing.sample(.easeOutCubic, u));
        if (elapsed < 0) c.scheduleWake(-elapsed) else c.animate();
    }
    try fuel(c, rect(r.x, r.y + 22, r.w, 6), shown, color, pillColors(c.palette).track);
}

fn detailLink(f: *b.Frame, q: Provider, r: b.R) !void {
    if (!hasQuotaData(q) or q.provider_id.len == 0) return;
    const c = f.c;
    const id = b.w.childId(b.id("quota.details"), quota_view.target(q));
    const hit = try c.control(id, r, true);
    if (hit.hovered or (hit.focused and c.focus_visible)) {
        try c.border(r, 7, c.palette.surface_hover, if (hit.focused and c.focus_visible) c.palette.focus else c.palette.border_subtle, 1 / c.scale);
    }
    if (hit.clicked and f.s.quota_open) {
        f.s.quota_open = false;
        try f.emit(.{ .open_provider_usage = quota_view.target(q) });
    }
}

fn balances(f: *b.Frame, rows: []const Provider, r: b.R, draw: bool) !f32 {
    const c = f.c;
    const p = c.palette;
    if (draw) {
        try c.divider(rect(r.x, r.y, r.w, 1));
        try c.labelWeight(rect(r.x, r.y + 8, r.w, 16), f.s.tr("API balances", "API 余额"), 10.5, .medium, p.text_subtle, false);
    }
    var x = r.x;
    var y = r.y + 30;
    for (rows) |q| {
        const provider = name(q);
        const value_w = try b.tnumWidth(c, q.balance, 11, .semibold);
        const width = @min(r.w, 39 + value_w + try b.textWidth(c, provider, 11, .medium));
        if (x > r.x and x + width > r.right()) {
            x = r.x;
            y += 30;
        }
        if (draw) {
            const chip = rect(x, y, width, 24);
            const ink = if (eql(q.balance_status, "empty")) p.danger else if (eql(q.balance_status, "low")) p.warning else p.text;
            try c.border(chip, 8, p.surface, p.border_subtle, 1 / c.scale);
            try detailLink(f, q, chip);
            try c.runtimeBrand(q.provider_id, rect(x + 8, y + 5.75, 12.5, 12.5), null);
            const value_rect = rect(chip.right() - 8 - value_w, y, value_w, 24);
            try c.labelWeight(rect(x + 25.5, y, value_rect.x - x - 30.5, 24), provider, 11, .medium, p.text_muted, false);
            try numericLabel(c, value_rect, q.balance, 11, .semibold, ink, true);
        }
        x += width + 6;
    }
    return y - r.y + 26;
}

const Status = struct { label: []const u8, ink: Color };

fn quotaStatus(f: *b.Frame, q: Provider, minimum: ?f32) Status {
    const s = f.s;
    const p = f.c.palette;
    for (f.s.runtimes) |rt| {
        if (b.same(models.runtimeID(rt), q.provider_id)) {
            if (rt.Account) |acc| if (acc.isExpired()) {
                return .{
                    .label = if (acc.isVerificationRequired()) s.tr("Verify", "需验证") else s.tr("Expired", "已失效"),
                    .ink = p.danger,
                };
            };
            break;
        }
    }
    if (q.@"error".len > 0) return .{ .label = s.tr("Error", "错误"), .ink = p.danger };
    if (q.quota != null and q.quota.?.note.len > 0) return .{ .label = s.tr("Last fetched quota", "上次拉取配额"), .ink = p.warning };
    const pct = minimum orelse return .{ .label = s.tr("No data", "暂无数据"), .ink = p.text_subtle };
    if (pct <= 1) return .{ .label = s.tr("Depleted", "已耗尽"), .ink = p.danger };
    if (pct <= 30) return .{ .label = s.tr("Running low", "偏紧"), .ink = p.warning };
    if (pct <= 60) return .{ .label = s.tr("Steady", "平稳"), .ink = p.accent };
    return .{ .label = s.tr("Healthy", "充裕"), .ink = p.success };
}

fn section(c: *b.C, index: usize, area: b.R) !void {
    const f = b.Frame.get(c);
    const q = f.quota_providers[index];
    const s = f.s;
    const r = area.inset(.{ .right = if (s.quota_list.maxScroll() > 0) 8 else 0 });
    if (isBalance(q)) {
        _ = try balances(f, f.quota_providers[index..], r, true);
        return;
    }
    var y = r.y + 2;
    if (index > 0) {
        try c.divider(rect(r.x, r.y + 5, r.w, 1));
        y += 13;
    }
    const family = agyFamily(f, q);
    const status = quotaStatus(f, q, tightest(q, family));
    const width = 12 + try b.textWidth(c, status.label, 10.5, .medium);
    const badge = rect(r.right() - width, y + 0.5, width, 19);
    const link = q.provider_id.len > 0 and hasQuotaData(q);
    if (link) try detailLink(f, q, rect(r.x - 2, y - 2, r.w + 4, 24));
    const tile = rect(r.x, y, 20, 20);
    if (isBuiltin(q.provider_id)) {
        try c.agentTile(q.provider_id, tile, false);
    } else {
        try c.border(tile, 6, alpha(b.ui.theme.hex(0xffffff), if (c.palette.dark) 0.07 else 0.78), c.palette.border_subtle, 1);
        try c.runtimeBrand(q.provider_id, tile.inset(.all(3.5)), null);
    }
    const x = tile.right() + 8;
    const end = badge.x - @as(f32, if (link) 20 else 8);
    if (link) try c.icon(.chevron_right, rect(badge.x - 16, y + 4, 12, 12), c.palette.icon_muted);
    const name_width = @min(@max(0, end - x), try b.textWidth(c, name(q), 12.5, .semibold));
    try c.labelWeight(rect(x, y, name_width, 20), name(q), 12.5, .semibold, c.palette.text, false);
    const plan_x = x + name_width + 8;
    try c.label(rect(plan_x, y, @max(0, end - plan_x), 20), q.plan, 11, c.palette.text_subtle, false);
    try c.border(badge, 9.5, alpha(status.ink, if (c.palette.dark) 0.14 else 0.10), alpha(status.ink, 0.28), 1 / c.scale);
    try c.labelWeight(badge, status.label, 10.5, .medium, status.ink, true);

    y += 27;
    const entered = c.state.get(sweep_id).?.stamp;
    var bi: usize = 0;
    // Stable partition without copying the daemon's buckets or changing their order within a family.
    for ([_]bool{ true, false }) |primary| {
        for (buckets(q)) |bucket| {
            if (family != .unknown and bucketFamily(bucket).covers(family) != primary) continue;
            try bucketRow(f, rect(r.x, y, r.w, 32), q, bucket, bi, entered);
            bi += 1;
            y += 32;
        }
        if (family == .unknown) break;
    }
    if (hasCredits(q)) {
        try c.icon(.coins, rect(r.x, y + 3.75, 10.5, 10.5), c.palette.warning);
        try numericLabel(c, rect(r.x + 15.5, y, r.w - 15.5, 18), try creditLabel(f, q.quota.?), 10.5, .regular, c.palette.text_subtle, false);
        y += 18;
    }
    if (bi == 0 and q.@"error".len == 0) {
        if (s.quotas_loading) {
            try paintQueryShimmerBar(c, rect(r.x, y + 8, r.w, 3), true, 1);
        } else {
            const check_lbl = s.tr("Check quota", "查询配额");
            const cw = @min(r.w * 0.48, 28 + try b.textWidth(c, check_lbl, 11, .medium));
            try c.label(rect(r.x, y, @max(0, r.w - cw - 8), 22), detail(s, q), 11, status.ink, false);
            const btn_r = rect(r.right() - cw, y, cw, 22);
            const btn = try c.control(b.keyId(b.id("quota.check"), q.provider_id), btn_r, true);
            try c.border(btn_r, btn_r.h * 0.5, b.ui.glass.glassControlBg(c.palette, btn.hovered), if (btn.hovered) c.palette.border_strong else b.ui.glass.glassCardBorder(c.palette), 1);
            try c.icon(.refresh_cw, rect(btn_r.x + 7, btn_r.y + 5.5, 11, 11), if (btn.hovered) c.palette.accent else c.palette.icon_muted);
            try c.labelWeight(rect(btn_r.x + 21, btn_r.y, @max(0, btn_r.w - 26), btn_r.h), check_lbl, 11, .medium, c.palette.text, false);
            if (btn.clicked) try f.emit(.{ .refresh_quotas = true });
        }
    } else {
        try c.label(rect(r.x, y, r.w, 20), detail(s, q), 11, status.ink, false);
    }
}

fn paintQueryShimmerBar(c: *b.C, r: b.R, active: bool, fold: f32) !void {
    const mem = try c.memory(b.id("quota.shimmer"));
    if (active and !mem.flag) {
        mem.flag = true;
        mem.stamp = c.now;
    } else if (!active) {
        mem.flag = false;
    }
    if (fold <= 0.01 or r.w <= 1) return;
    const track_r = rect(r.x, r.y, r.w, 3);
    const rad: f32 = 1.5;
    const track_col = alpha(c.palette.accent, (if (c.palette.dark) @as(f32, 0.18) else 0.14) * fold);
    try c.box(track_r, rad, track_col);
    if (c.paused()) {
        const bw = track_r.w * 0.44;
        try c.box(rect(track_r.x + (track_r.w - bw) * 0.5, track_r.y, bw, track_r.h), rad, alpha(c.palette.accent, 0.55 * fold));
    } else if (active) {
        const elapsed = @max(0.0, c.now - mem.stamp);
        const u: f32 = @floatCast(@mod(elapsed, 1.15) / 1.15);
        const eased = u * u * (3.0 - 2.0 * u);
        const bar_w = @max(track_r.w * 0.36, 28.0);
        const raw_x = track_r.x - bar_w + (track_r.w + bar_w) * eased;
        const x0 = @max(raw_x, track_r.x);
        const x1 = @min(raw_x + bar_w, track_r.right());
        if (x1 > x0 + 0.5) {
            try c.box(rect(x0, track_r.y, x1 - x0, track_r.h), rad, alpha(c.palette.accent, 0.88 * fold));
        }
        c.animate();
    }
}

fn cockpitLabel(s: *const b.WorkbenchState) []const u8 {
    return s.tr("Open quota & usage cockpit", "进入配额与用量看板");
}

fn content(c: *b.C, r: b.R) !void {
    const f = b.Frame.get(c);
    const s = f.s;
    const old_clip = c.layer.clip;
    c.layer.clip = old_clip.intersect(r);
    defer c.layer.clip = old_clip;
    try c.scene.pushClip(c.pixels(r), 16 * c.scale);
    defer c.scene.popClip() catch unreachable;
    const sweep = try c.memory(sweep_id);
    if (s.quota_open and !sweep.flag) sweep.stamp = c.now;
    if (c.serial <= 1 or c.instant_transition or c.scheduler.reduce_motion) sweep.stamp = -std.math.inf(f64);
    sweep.flag = s.quota_open;
    const inner = r.inset(.{ .left = 14, .right = 14, .top = 14, .bottom = 10 });
    const button_label = if (s.quotas_loading) s.tr("Querying…", "查询中…") else s.tr("Refresh quota", "刷新配额");
    const refresh_w = 29 + try b.textWidth(c, button_label, 11, .regular);
    const refresh = rect(inner.right() - refresh_w, inner.y, refresh_w, 22);
    try c.icon(.gauge, rect(inner.x, inner.y + 4.25, 13.5, 13.5), c.palette.accent);
    try c.labelWeight(rect(inner.x + 19.5, inner.y, refresh.x - inner.x - 23.5, 22), s.tr("Quota snapshot", "配额速览"), 13, b.weight(640), c.palette.text, false);
    const v = try c.control(b.id("quota.refresh"), refresh, !s.quotas_loading);
    if (v.hovered or (v.focused and c.focus_visible)) try c.box(refresh, 6, b.ui.glass.glassHoverBg(c.palette));
    const mark = rect(refresh.x + 7, refresh.y + 5.5, 11, 11);
    if (s.quotas_loading) {
        const motion = b.ui.kubai_motion;
        var colors = motion.resolveThemeColors(c.palette, .tool_wait);
        colors.primary = c.palette.icon_muted;
        try b.live_shimmer.paintTimedIcon(c, .loader, mark, c.workbench_time, colors, 1, f.store.connected);
    } else try c.icon(.refresh, mark, c.palette.icon_muted);
    try c.label(rect(mark.right() + 4, refresh.y, refresh.w - 22, 22), button_label, 11, c.palette.text_muted, false);
    if (v.clicked) try f.emit(.{ .refresh_quotas = true });

    const fold: f32 = @floatCast(c.state.getPtr(shimmer_id).?.tween.?.value);
    try paintQueryShimmerBar(c, rect(inner.x, refresh.bottom() + 7, inner.w, 3), s.quotas_loading and f.store.connected, fold);
    const footer = rect(inner.x, inner.bottom() - 30, inner.w, 30);
    const divider = rect(inner.x, footer.y - 9, inner.w, 1);
    const body_y = refresh.bottom() + 10 + 10 * fold;
    const body = rect(inner.x, body_y, inner.w, divider.y - 8 - body_y);
    if (f.quota_providers.len == 0) {
        try c.label(body, s.tr("No synced quota data. Click Refresh quota.", "暂无已同步的配额数据，点击右上角刷新"), 12, c.palette.text_muted, true);
    } else if (!body.isEmpty()) {
        try b.w.virtualListView(c, b.id("quota.list"), body, &s.quota_list, s.quota_list.itemCount(), section);
    }
    try c.divider(divider);
    const footer_hit = try c.control(b.id("quota.cockpit"), footer, true);
    const hot = footer_hit.hovered or (footer_hit.focused and c.focus_visible);
    const accent = c.palette.accent;
    try c.border(footer, 8, alpha(accent, if (hot) 0.14 else 0.08), alpha(accent, if (hot) 0.36 else 0.20), 1);
    try c.icon(.gauge, rect(footer.x + 10, footer.y + 8.5, 13, 13), accent);
    try c.labelWeight(rect(footer.x + 29, footer.y, footer.w - 58, footer.h), cockpitLabel(s), 12, b.weight(580), accent, false);
    try c.icon(.arrow_right, rect(footer.right() - 23, footer.y + 8.5, 13, 13), accent);
    if (footer_hit.clicked) {
        s.quota_open = false;
        try f.emit(.open_usage_settings);
    }
}

pub fn paint(f: *b.Frame) !void {
    const s = f.s;
    if (!s.quota_open and !b.w.popoverMounted(f.c, b.id("quota.pop"))) return;
    const anchor = s.quota_rect;
    const list = &s.quota_list;
    const rows = f.quota_providers;
    const n = for (rows, 0..) |q, i| {
        if (isBalance(q)) break i;
    } else rows.len;
    const width = @min(392, @max(0, f.c.viewport.w - 12));
    const fold = try f.c.tween(shimmer_id, if (s.quotas_loading) 1 else 0, 0.16, .softEase);
    const chrome_height = 103 + 10 * fold;
    const room = @max(anchor.y - f.c.viewport.y, f.c.viewport.bottom() - anchor.bottom());
    const max_height = @max(0, room - 12);
    const max_body = @min(390, @max(0, max_height - chrome_height));
    try list.setItemCount(n + @intFromBool(n < rows.len));
    for (rows[0..n], 0..) |q, i| list.updateItemHeight(i, sectionHeight(s, q, i));
    if (n < rows.len) {
        const area = rect(0, 0, width - 28, 0);
        var height = try balances(f, rows[n..], area, false);
        if (list.rowOffset(n) + height > max_body) height = try balances(f, rows[n..], area.inset(.{ .right = 8 }), false);
        list.updateItemHeight(n, height);
    }
    const body_height: f32 = if (rows.len == 0) 48 else @floatCast(list.totalHeight());
    const height = @min(max_height, chrome_height + @min(max_body, body_height));
    _ = try b.w.popover(f.c, b.id("quota.pop"), anchor, .{ .w = width, .h = height, .align_end = true, .radius = 16 }, &s.quota_open, content);
    if (!s.quota_open) if (f.c.state.getPtr(sweep_id)) |sweep| {
        sweep.flag = false;
    };
}

test "header quota follows selections per thread and never borrows a different pool" {
    const t = std.testing;
    const tester = try b.ui.tester.Tester.init(t.allocator, 540, 400, false);
    defer tester.deinit();
    var s = try b.WorkbenchState.init(t.allocator);
    defer s.deinit();
    var store = try b.Store.init(t.allocator, "");
    defer store.deinit();
    s.language = .zh_CN;
    var f = b.Frame{
        .c = tester.ctx,
        .s = &s,
        .store = &store,
        .snap = .{},
        .quota_providers = &.{
            .{ .provider_id = "codex", .quota = .{ .buckets = &.{
                .{ .id = "codex:primary", .group = "Codex", .used_percent = 15 },
                .{ .id = "codex:secondary", .group = "Codex", .used_percent = 34 },
                .{ .id = "codex_spark:primary", .group = "Codex Spark", .used_percent = 96 },
                .{ .id = "codex_spark:secondary", .group = "Codex Spark", .used_percent = 10 },
            } } },
            .{ .provider_id = "agy", .quota = .{ .buckets = &.{
                .{ .group = "Gemini Models", .used_percent = 85 },
                .{ .group = "Claude + GPT Models", .used_percent = 35 },
                .{ .group = "Claude + GPT Models", .used_percent = 43 },
            } } },
            .{ .provider_id = "api", .kind = "balance", .balance = "$10" },
        },
    };
    try store.select("p", "a");
    f.thread = .{ .ID = "a", .Runtime = "codex", .Model = "gpt-6.3-astra" };
    try s.compose.bind(&f);
    try t.expectEqual(@as(?f32, 66), summary(&f));
    try t.expectEqualStrings("Codex · gpt-6.3-astra · 66%", try summaryTooltip(&f, summary(&f)));
    try s.compose.draft().setModel(.{ .runtime = "codex", .model = "gpt-5.3-codex-spark" });
    try t.expectEqual(@as(?f32, 4), summary(&f));

    try store.select("p", "b");
    f.thread = .{ .ID = "b", .Runtime = "antigravity", .Model = "claude-sonnet" };
    try s.compose.bind(&f);
    try t.expectEqual(@as(?f32, 57), summary(&f));
    try s.compose.draft().setModel(.{ .runtime = "agy", .model = "gemini-pro" });
    try t.expectEqual(@as(?f32, 15), summary(&f));
    try s.compose.draft().setModel(.{ .runtime = "codex", .provider = "api", .model = "gpt-6.3-astra" });
    try t.expect(summary(&f) == null);
    try t.expectEqualStrings("api · gpt-6.3-astra · 暂无配额数据", try summaryTooltip(&f, null));

    try store.select("p", "a");
    f.thread = .{ .ID = "a", .Runtime = "codex", .Model = "gpt-6.3-astra" };
    try s.compose.bind(&f);
    try t.expectEqual(@as(?f32, 4), summary(&f));
    f.quota_providers = &.{.{ .provider_id = "agy", .quota = .{ .buckets = &.{.{ .group = "Gemini Models", .used_percent = 95 }} } }};
    try t.expect(summary(&f) == null);
    try s.compose.draft().setModel(.{ .runtime = "agy", .model = "claude-opus" });
    try t.expect(summary(&f) == null);
    f.quota_providers = &.{.{ .provider_id = "agy", .quota = .{ .buckets = &.{
        .{ .group = "GPT Models", .used_percent = 100 },
        .{ .group = "Claude Models", .used_percent = 25 },
    } } }};
    try t.expectEqual(@as(?f32, 75), summary(&f));
    try s.compose.draft().setModel(.{ .runtime = "agy", .model = "gpt-6.3-astra" });
    try t.expectEqual(@as(?f32, 0), summary(&f));
}

test "quota snapshot renders the active AGY family first, clips its body and replays its fill sweep" {
    const a = std.testing.allocator;
    const t = try b.ui.tester.Tester.init(a, 540, 400, false);
    defer t.deinit();
    var s = try b.WorkbenchState.init(a);
    defer s.deinit();
    var store = try b.Store.init(a, "");
    defer store.deinit();
    var f = b.Frame{ .c = t.ctx, .s = &s, .store = &store, .snap = .{}, .thread = .{ .Runtime = "agy", .Model = "claude-sonnet" } };
    try s.compose.bind(&f);
    s.language = .zh_CN;
    const monthly = Bucket{ .window_minutes = 43200, .label = "Daily", .group = "Gemini Models", .used_percent = 96 };
    const rolling = Bucket{ .label = " 5H window ", .group = "Claude and GPT models", .used_percent = 52 };
    s.quotas = &.{
        .{ .provider_id = "api", .kind = "balance", .balance = "$10" },
        .{ .provider_id = "agy", .quota = .{ .buckets = &.{ monthly, rolling }, .credits = "$5", .reset_credits = 2 } },
    };
    const Fixture = struct {
        fn view(c: *b.C, _: b.R) !void {
            const frame = b.Frame.get(c);
            frame.quota_providers = try providers(frame);
            frame.s.quota_rect = try headerPill(frame, 480, 10);
            try paint(frame);
        }
        fn firstFill(c: *b.C) !b.ui.scene.Rect {
            for (c.scene.items.items) |item| {
                if (item.i.rect[3] == 6 and std.meta.eql(item.i.color, health(c, 48))) return item.i.rect;
            }
            return error.MissingActiveBucketFill;
        }
    };
    t.setView(Fixture.view, &f);
    try t.frame();
    const agy = f.quota_providers[0];
    try std.testing.expectEqualStrings("Gemini 模型 · 月额度", try bucketLabel(&f, agy, monthly));
    try std.testing.expectEqualStrings("Claude 与 GPT 模型 · 5h 窗口", try bucketLabel(&f, agy, rolling));
    try std.testing.expectEqual(@as(?f32, 48), summary(&f));
    try std.testing.expectEqualStrings("$5 · 可用 2 次", try creditLabel(&f, f.quota_providers[0].quota.?));
    s.quota_open = true;
    try t.frame();
    try t.advance(100);
    const mid = try Fixture.firstFill(t.ctx);
    try std.testing.expect(t.frameRequested());
    try t.advance(500);
    const full = try Fixture.firstFill(t.ctx);
    try std.testing.expect(mid[2] > 0 and mid[2] < full[2] and !t.frameRequested());
    try std.testing.expectEqual(@as(f64, 0), t.ctx.next_wake_at);
    s.quotas_loading = true;
    store.connected = true;
    try t.advance(400);
    try std.testing.expect(t.frameRequested() and t.ctx.next_wake_at == 0);
    store.connected = false;
    try t.advance(4);
    try std.testing.expect(!t.frameRequested() and t.ctx.next_wake_at == 0);
    s.quotas_loading = false;
    try t.advance(400);
    try std.testing.expect(!t.frameRequested() and t.ctx.next_wake_at == 0);
    for (t.ctx.scene.items.items) |item| {
        if (item.i.rect[3] == 6 and std.meta.eql(item.i.color, health(t.ctx, 4))) {
            try std.testing.expect(item.i.rect[1] > full[1]);
            break;
        }
    } else return error.MissingSecondaryBucketFill;
    t.height = 190;
    try t.frame();
    try std.testing.expect(s.quota_list.maxScroll() > 0);
    var body: b.R = .{};
    var footer: b.R = .{};
    for (t.ctx.layout.regions.items) |hit| {
        if (hit.id == b.id("quota.list")) body = hit.rect;
        if (hit.id == b.id("quota.cockpit")) footer = hit.rect;
    }
    try std.testing.expect(!body.isEmpty() and footer.y - body.bottom() == 17 and footer.h == 30);
    s.quota_open = false;
    try t.frame();
    try t.advance(60);
    try std.testing.expect(t.ctx.root.children.items.len == 1 and t.ctx.layout.focus_trap == null);
    try t.advance(150);
    try std.testing.expect(t.ctx.root.children.items.len == 0 and !t.frameRequested());
    t.height = 400;
    s.quota_open = true;
    try t.frame();
    try t.advance(100);
    try std.testing.expectApproxEqAbs(mid[2], (try Fixture.firstFill(t.ctx))[2], 0.1);
    s.quota_open = false;
    const critical = Bucket{ .label = "Key limit", .used_percent = 80 };
    s.quotas = &.{.{ .provider_id = "custom", .quota = .{ .buckets = &.{critical} } }};
    try s.compose.draft().setModel(.{ .runtime = "agy", .provider = "custom", .model = "custom/chat" });
    try t.advance(2000);
    try std.testing.expectEqual(@as(?f32, 20), summary(&f));
    const fuel_id = b.id("hud.quota.fuel");
    try std.testing.expectEqual(@as(f64, 48), t.ctx.state.get(fuel_id).?.tween.?.value);
    try t.advance(120);
    const half = t.ctx.state.get(fuel_id).?.tween.?.value;
    try std.testing.expect(half > 20 and half < 48);
    try t.advance(125);
    try std.testing.expectEqual(@as(f64, 20), t.ctx.state.get(fuel_id).?.tween.?.value);
    try std.testing.expect(!t.frameRequested());
}

test "quota snapshot merges runtime and provider data in display order and localizes the resulting rows" {
    const t = std.testing;
    const tester = try b.ui.tester.Tester.init(t.allocator, 540, 400, false);
    defer tester.deinit();
    var s = try b.WorkbenchState.init(t.allocator);
    defer s.deinit();
    s.language = .zh_CN;
    var store = try b.Store.init(t.allocator, "");
    defer store.deinit();
    store.settings = try b.p.parse(b.p.SettingsState, t.allocator,
        \\{"settings":{"model_providers":[
        \\{"id":"balance","enabled":true},{"id":"opencode","name":"OpenCode Go","enabled":true},
        \\{"id":"another","enabled":true},{"id":"disabled","enabled":false}]}}
    );
    const weekly = Bucket{ .label = "weekly", .used_percent = 40 };
    s.runtimes = &.{
        .{ .Name = "Antigravity", .Account = .{ .logged_in = true, .auth_method = "oauth" } },
        .{ .ID = "pi", .Quota = .{ .unlimited = true } },
        .{ .ID = "codex", .Account = .{ .plan = "plus" }, .Quota = .{ .buckets = &.{weekly}, .reset_credits = 1 } },
    };
    s.quotas = &.{
        .{ .provider_id = "balance", .kind = "balance", .balance = "$10" },
        .{ .provider_id = "z-extra", .quota = .{ .credits = "$1" } },
        .{ .provider_id = "another", .quota = .{ .credits = "$2" } },
        .{ .provider_id = "dim", .quota = .{ .buckets = &.{weekly} } },
        .{ .provider_id = "agy", .quota = .{ .credits = "$5" } },
        .{ .provider_id = "disabled", .quota = .{ .credits = "$3" } },
        .{ .provider_id = "opencode", .quota = .{ .buckets = &.{weekly} } },
        .{ .provider_id = "a-extra", .quota = .{ .credits = "$4" } },
        .{ .provider_id = "empty-custom" },
        .{ .provider_id = "bad", .kind = "balance", .balance = "$1", .@"error" = "offline" },
        .{ .provider_id = "empty", .kind = "balance", .balance = "  " },
        .{ .provider_id = "claude", .quota = .{ .buckets = &.{weekly} } },
        .{ .provider_id = "codex", .plan = "pro", .quota = .{ .credits = "46446" } },
    };
    var f = b.Frame{ .c = tester.ctx, .s = &s, .store = &store, .snap = .{} };
    const rows = try providers(&f);
    const ids = [_][]const u8{ "codex", "claude", "agy", "pi", "dim", "opencode", "another", "a-extra", "z-extra", "balance" };
    try t.expectEqual(ids.len, rows.len);
    for (ids, rows) |id, q| try t.expectEqualStrings(id, q.provider_id);
    try t.expectEqualStrings("Pi", name(rows[3]));
    try t.expectEqualStrings("OpenCode Go", name(rows[5]));
    try t.expectEqualStrings("Google 账号", rows[2].plan);
    const codex = rows[0];
    try t.expectEqualStrings("Codex", name(codex));
    try t.expectEqualStrings("Pro", codex.plan);
    try t.expectEqualStrings("Codex · 周额度", try bucketLabel(&f, codex, buckets(codex)[0]));
    try t.expectEqualStrings("Codex · 5h 窗口", try bucketLabel(&f, codex, .{ .label = "Codex · 5h" }));
    try t.expectEqualStrings("46,446 积分余额 · 可用 1 次", try creditLabel(&f, codex.quota.?));
    try t.expectEqualStrings("46,446.50 积分余额", try creditLabel(&f, .{ .credits = "46446.50" }));
    try t.expectEqualStrings("¥1,000,000.5", try creditLabel(&f, .{ .credits = "¥1000000.5" }));
    try t.expectEqualStrings("$5", try creditLabel(&f, rows[2].quota.?));
    try t.expectEqualStrings("进入配额与用量看板", cockpitLabel(&s));
    const p = f.c.palette;
    for ([_]f32{ 0, 1, 1.1, 30, 30.1, 60, 60.1, 100 }, [_][]const u8{ "已耗尽", "已耗尽", "偏紧", "偏紧", "平稳", "平稳", "充裕", "充裕" }, [_]Color{ p.danger, p.danger, p.warning, p.warning, p.accent, p.accent, p.success, p.success }) |pct, label, ink| {
        const status = quotaStatus(&f, codex, pct);
        try t.expectEqualStrings(label, status.label);
        try t.expectEqual(ink, status.ink);
    }
    const cached = b.p.QuotaInfo{ .note = "cached" };
    try t.expectEqualStrings("错误", quotaStatus(&f, .{ .@"error" = "offline", .quota = cached }, 100).label);
    try t.expectEqualStrings("上次拉取配额", quotaStatus(&f, .{ .quota = cached }, null).label);
    try t.expectEqualStrings("暂无数据", quotaStatus(&f, .{}, null).label);
    s.language = .en;
    try t.expectEqualStrings("46,446 Credits · 1 resets", try creditLabel(&f, codex.quota.?));
    for ([_][]const u8{ "", "google", "oauth", "oauth-personal", "oauth-business", "google_oauth" }) |method|
        try t.expectEqualStrings("Google account", authMethodDisplay(&s, "agy", method));
    try t.expectEqualStrings("ChatGPT account", authMethodDisplay(&s, "codex", "oauth"));
    try t.expectEqualStrings("Team", authMethodDisplay(&s, "codex", "team"));
    try t.expectEqualStrings("Claude account", authMethodDisplay(&s, "claude", "oauth"));
    for ([_][]const u8{ "Claude and GPT models", "Claude + GPT Models", "Claude & GPT Models" }) |group|
        try t.expectEqualStrings("Claude and GPT models · 5h", try bucketLabel(&f, rows[2], .{ .group = group, .label = "5h" }));

    // Runtimes with no quota data (empty buckets/credits/balance) are hidden from quota snapshot,
    // while OAuth runtimes with actual quota windows stay visible.
    s.quotas = &.{};
    s.runtimes = &.{
        .{ .ID = "agy", .Available = true, .Account = .{ .logged_in = true, .auth_method = "google" }, .Quota = .{ .buckets = &.{weekly} } },
        .{ .ID = "claude", .Available = true, .Account = .{ .logged_in = true, .auth_method = "auth_token", .endpoint = "http://127.0.0.1:3425" } },
        .{ .ID = "codex", .Available = true, .Account = .{ .logged_in = true, .auth_method = "api_key" } },
        .{ .ID = "dim", .Available = true, .Account = .{ .logged_in = true, .auth_method = "oauth", .endpoint = "https://relay.example.com" } },
        .{ .ID = "pi", .Available = true, .Account = .{ .logged_in = true, .auth_method = "openai" } },
    };
    const with_data = try providers(&f);
    try t.expectEqual(@as(usize, 1), with_data.len);
    try t.expectEqualStrings("agy", with_data[0].provider_id);
}

test "opening quota popover reads background-polled state without auto-refreshing, while clicking Refresh forces refresh" {
    const t = try b.ui.tester.Tester.init(std.testing.allocator, 520, 420, false);
    defer t.deinit();
    var s = try b.WorkbenchState.init(std.testing.allocator);
    defer s.deinit();
    var store = try b.Store.init(std.testing.allocator, "quota-no-auto");
    defer store.deinit();
    store.connected = true;
    const weekly = Bucket{ .label = "Weekly", .used_percent = 30 };
    s.quotas = &.{.{ .provider_id = "codex", .quota = .{ .buckets = &.{weekly} } }};

    const Fixture = struct {
        frame: b.Frame,
        refresh_emitted: usize = 0,
        last_force: ?bool = null,

        fn view(c: *b.C, _: b.R) !void {
            const self: *@This() = @ptrCast(@alignCast(c.user_data.?));
            self.frame.actions = .empty;
            c.user_data = &self.frame;
            defer c.user_data = self;
            self.frame.quota_providers = try providers(&self.frame);
            self.frame.s.quota_rect = try headerPill(&self.frame, 480, 10);
            try paint(&self.frame);
            for (self.frame.actions.items) |act| {
                switch (act) {
                    .refresh_quotas => |force| {
                        self.refresh_emitted += 1;
                        self.last_force = force;
                    },
                    else => {},
                }
            }
        }
    };
    var fx = Fixture{
        .frame = .{ .c = t.ctx, .s = &s, .store = &store, .snap = .{}, .thread = .{ .Runtime = "codex" } },
    };
    try s.compose.bind(&fx.frame);
    t.setView(Fixture.view, &fx);
    try t.frame();

    // Clicking the header pill opens the popover WITHOUT emitting `.refresh_quotas`.
    const pill = s.quota_rect;
    try t.click(pill.x + pill.w * 0.5, pill.y + pill.h * 0.5);
    try t.frame();
    try std.testing.expect(s.quota_open);
    try std.testing.expectEqual(@as(usize, 0), fx.refresh_emitted);

    // Explicitly clicking the manual "Refresh quota" button emits `.{ .refresh_quotas = true }`.
    try t.advance(200);
    var refresh_rect: ?b.R = null;
    for (t.ctx.layout.regions.items) |reg| {
        if (reg.id == b.id("quota.refresh")) {
            refresh_rect = reg.rect;
            break;
        }
    }
    const rr = refresh_rect orelse return error.MissingRefreshButton;
    try t.click(rr.x + rr.w * 0.5, rr.y + rr.h * 0.5);
    try t.frame();
    try std.testing.expectEqual(@as(usize, 1), fx.refresh_emitted);
    try std.testing.expectEqual(@as(?bool, true), fx.last_force);
}
