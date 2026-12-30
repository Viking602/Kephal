const std = @import("std");
const ui = @import("ui");
const w = ui.widgets;
const m = @import("mod.zig");
const l = @import("controls.zig");
const g = @import("tabs_general.zig");
const Pane = l.Pane;
const rect = w.rect;
const id = m.id;
const alpha = ui.theme.withAlpha;

fn tokenCount(f: *m.Frame, count: i64) !m.Str {
    return @import("app").i18n.compactTokens(f.c.temp(), @intCast(@max(0, count)), f.s.language(), "K");
}

fn cacheHitRate(in_tok: i64, cache_read: i64, cache_write: i64) ?f64 {
    if (cache_read <= 0) return null;
    const denom: f64 = @floatFromInt(@max(0, in_tok) + cache_read + @max(0, cache_write));
    if (denom <= 0) return null;
    return @as(f64, @floatFromInt(cache_read)) * 100.0 / denom;
}

fn runtimeDisplayName(raw: m.Str) m.Str {
    const key = quotaProviderKey(raw);
    if (m.equal(key, "codex")) return "Codex";
    if (m.equal(key, "claude")) return "Claude Code";
    if (m.equal(key, "agy")) return "AGY";
    if (m.equal(key, "opencode")) return "OpenCode";
    if (m.equal(key, "pi")) return "Pi";
    if (m.equal(key, "dim")) return "DimAgent";
    return m.fallback(raw, "—");
}

fn agentBrandHue(pal: ui.theme.Palette, rt: m.Str) w.Color {
    const key = quotaProviderKey(rt);
    if (m.equal(key, "codex")) return ui.theme.hex(0x10B981);
    if (m.equal(key, "claude")) return ui.theme.hex(0xEA580C);
    if (m.equal(key, "agy")) return pal.accent;
    if (m.equal(key, "pi")) return ui.theme.hex(0xA855F7);
    if (m.equal(key, "dim")) return ui.theme.hex(0x22C55E);
    return pal.text_muted;
}

fn shortDate(date: m.Str) m.Str {
    if (date.len >= 10 and date[4] == '-' and date[7] == '-') return date[5..10];
    return date;
}

fn projectInitials(name: m.Str, buf: *[2]u8) m.Str {
    const trimmed = std.mem.trim(u8, name, " \t\r\n");
    if (trimmed.len == 0) {
        buf.* = .{ '?', 0 };
        return buf[0..1];
    }
    var count: usize = 0;
    var prev_sep = true;
    for (trimmed) |ch| {
        const is_sep = ch == '-' or ch == '_' or ch == ' ' or ch == '/' or ch == '.';
        if (!is_sep and prev_sep and std.ascii.isAlphanumeric(ch)) {
            buf[count] = std.ascii.toUpper(ch);
            count += 1;
            if (count == 2) return buf[0..2];
        }
        prev_sep = is_sep;
    }
    if (count < 2) {
        count = 0;
        for (trimmed) |ch| {
            if (!std.ascii.isAlphanumeric(ch)) continue;
            buf[count] = std.ascii.toUpper(ch);
            count += 1;
            if (count == 2) break;
        }
    }
    if (count == 0) {
        const take = @min(trimmed.len, 2);
        return trimmed[0..take];
    }
    return buf[0..count];
}

fn projectHue(pal: ui.theme.Palette, name: m.Str) w.Color {
    const hues = [_]w.Color{
        ui.theme.hex(0xD97706),
        ui.theme.hex(0xDC2626),
        ui.theme.hex(0x2563EB),
        ui.theme.hex(0x0D9488),
        ui.theme.hex(0x16A34A),
        ui.theme.hex(0x7C3AED),
        ui.theme.hex(0xDB2777),
        pal.accent,
    };
    const h = std.hash.Wyhash.hash(0, name);
    return hues[@intCast(h % hues.len)];
}

const display = @import("app").quota_display;

const CockpitCard = struct {
    config_index: usize = 0,

    provider: m.protocol.ProviderQuotaInfo,
    builtin: bool,
    email: m.Str = "",

    fn lessThan(_: void, a: CockpitCard, b: CockpitCard) bool {
        if (a.builtin != b.builtin) return a.builtin;
        if (a.builtin) return false; // Stable sort preserves the runtime order.
        return display.Row.lessThan({}, .{ .provider = a.provider, .config_index = a.config_index }, .{ .provider = b.provider, .config_index = b.config_index });
    }

    fn hasData(card: CockpitCard) bool {
        const p = card.provider;
        if (p.balance.len > 0 or p.balance_sub.len > 0 or p.@"error".len > 0) return true;
        const q = p.quota orelse return false;
        const buckets = q.buckets orelse &.{};
        return buckets.len > 0 or q.unlimited or q.credits.len > 0 or q.note.len > 0 or
            (isCodex(card) and q.reset_credits > 0);
    }

    fn merge(card: *CockpitCard, incoming: m.protocol.ProviderQuotaInfo) void {
        const p = &card.provider;
        p.plan = m.fallback(incoming.plan, p.plan);
        if (incoming.balance.len > 0) p.updated_at = incoming.updated_at;
        p.balance = m.fallback(incoming.balance, p.balance);
        p.balance_sub = m.fallback(incoming.balance_sub, p.balance_sub);
        p.balance_status = m.fallback(incoming.balance_status, p.balance_status);
        p.@"error" = m.fallback(incoming.@"error", p.@"error");
        var q = incoming.quota orelse return;
        if (p.quota) |previous| {
            const buckets = q.buckets orelse &.{};
            if (buckets.len == 0) q.buckets = previous.buckets;
            q.unlimited = q.unlimited or previous.unlimited;
            q.credits = m.fallback(q.credits, previous.credits);
            q.note = m.fallback(q.note, previous.note);
            if (!q.reset_credits_known and q.reset_credits == 0) {
                q.reset_credits = previous.reset_credits;
                q.reset_credits_known = previous.reset_credits_known;
                q.reset_cards = previous.reset_cards;
            } else {
                const cur_cards: []const m.protocol.QuotaResetCredit = q.reset_cards orelse &.{};
                const prev_cards: []const m.protocol.QuotaResetCredit = previous.reset_cards orelse &.{};
                if (cur_cards.len == 0 and prev_cards.len > 0) q.reset_cards = previous.reset_cards;
            }
        }
        p.quota = q;
    }
};

fn quotaProviderKey(raw: m.Str) m.Str {
    return m.fallback(m.protocol.canonicalRuntimeId(raw), raw);
}

fn isNonOAuthAccount(runtime_id: m.Str, account: m.protocol.AccountInfo) bool {
    if (!account.isUsable()) return true;
    const method = std.mem.trim(u8, account.auth_method, " \t\r\n");
    const endpoint = std.mem.trim(u8, account.endpoint, " \t\r\n");
    if (endpoint.len > 0 and !(std.ascii.eqlIgnoreCase(runtime_id, "dim") and std.ascii.eqlIgnoreCase(method, "oauth"))) return true;
    for ([_]m.Str{
        "auth_token",     "api_key",           "apikey",
        "openai_api_key", "anthropic_api_key", "gemini-api-key",
        "gemini_api_key", "custom_providers",  "custom_provider",
        "codex_bridge",   "bearer",            "token",
        "none",           "unknown",
    }) |blocked| {
        if (std.ascii.eqlIgnoreCase(method, blocked)) return true;
    }
    return false;
}

fn cockpitCards(allocator: std.mem.Allocator, data: *const m.SettingsData) ![]const CockpitCard {
    var cards: std.ArrayList(CockpitCard) = .empty;
    const configs = data.settings.model_providers orelse &.{};
    for (comptime display.indices(g.runtime_ids)) |i| {
        const key = g.runtime_ids[i];
        const name = g.runtime_names[i];
        const rt = g.runtime(data, key) orelse continue;
        const account = rt.Account orelse m.protocol.AccountInfo{};
        if (account.isExpired()) continue;
        if (rt.Quota == null and isNonOAuthAccount(key, account)) continue;
        try cards.append(allocator, .{
            .builtin = true,
            .email = account.email,
            .provider = .{ .provider_id = key, .provider_name = name, .quota = rt.Quota, .plan = account.plan },
        });
    }
    for (data.quotas) |provider| {
        for (cards.items) |*card| {
            if (!display.same(card.provider, provider)) continue;
            card.merge(provider);
            break;
        } else try cards.append(allocator, .{ .builtin = false, .provider = provider, .config_index = display.configIndex(configs, provider) });
    }
    std.mem.sort(CockpitCard, cards.items, {}, CockpitCard.lessThan);

    var visible: usize = 0;
    for (cards.items) |card| {
        if (!card.hasData()) continue;
        cards.items[visible] = card;
        visible += 1;
    }
    return cards.items[0..visible];
}

fn findCodexQuota(cards: []const CockpitCard) m.protocol.QuotaInfo {
    for (cards) |card| {
        if (isCodex(card)) {
            return card.provider.quota orelse .{};
        }
    }
    return .{};
}

fn nowSeconds() i64 {
    return std.Io.Clock.real.now(std.Io.Threaded.global_single_threaded.io()).toSeconds();
}

fn normalizeUnixSec(stamp: i64) i64 {
    return if (stamp >= 1_000_000_000_000) @divTrunc(stamp, 1000) else stamp;
}

fn cardAvailable(card: m.protocol.QuotaResetCredit, now: i64) bool {
    if (m.equal(card.status, "redeemed") or m.equal(card.status, "redeeming") or m.equal(card.status, "expired")) return false;
    const exp = normalizeUnixSec(card.expires_at);
    if (exp > 0 and exp <= now) return false;
    return true;
}

const ResetModalCtx = struct {
    frame: *m.Frame,
    quota: m.protocol.QuotaInfo,
};

fn resetModalBody(c: *w.UiContext, r: w.Rect) !void {
    const ctx: *ResetModalCtx = @ptrCast(@alignCast(c.user_data.?));
    const f = ctx.frame;
    const s = f.s;
    const pal = c.palette;
    const now = nowSeconds();
    const inner = r.inset(.all(20));
    const cards = ctx.quota.reset_cards orelse &.{};

    // Header
    const badge_r = rect(inner.x, inner.y, 28, 28);
    try c.border(badge_r, 8, alpha(pal.accent, if (pal.dark) 0.18 else 0.12), alpha(pal.accent, 0.32), 1 / c.scale);
    try c.icon(.rotate_ccw, l.centered(badge_r, 15, 15), pal.accent);
    const credits_label = try f.fmt("{s} ×{d}", .{ s.local("Credits", "可用重置"), @max(0, ctx.quota.reset_credits) });
    const credits_m = try c.text.measure(credits_label, .{ .px = 11 * c.scale, .tnum = true }, 0);
    const credits_w = @min(140, @max(64, @ceil(credits_m.width / c.scale) + 16));
    try c.labelWeight(rect(badge_r.right() + 10, inner.y, @max(0, inner.right() - badge_r.right() - 10 - credits_w - 8), 28), s.local("Reset Codex quota", "重置 Codex 配额"), 15, w.numericWeight(640), pal.text, false);
    try w.badge(c, rect(inner.right() - credits_w, inner.y + 4, credits_w, 20), credits_label, .accent);

    var y = inner.y + 38;
    const desc = s.local("Choose an available reset card to restore eligible Codex usage limits. Retries reuse the same idempotency key.", "选择一张可用的重置卡以恢复符合条件的 Codex 用量限额。重试将复用同一幂等键，避免重复消耗。");
    var desc_lines = try c.text.layoutLines(c.temp(), desc, .{ .px = 12 * c.scale }, @max(1, inner.w * c.scale), .word, false);
    defer desc_lines.deinit();
    try desc_lines.emitGlyphs(c.scene, inner.x * c.scale, y * c.scale, pal.text_muted);
    y += desc_lines.metrics.height / c.scale + 10;

    // Auto-select first available card when none selected yet
    var selected_id = s.selectedResetCard();
    var selected_valid = false;
    var available_count: usize = 0;
    for (cards) |card| {
        const avail = cardAvailable(card, now);
        if (avail) available_count += 1;
        if (selected_id.len > 0 and m.equal(card.id, selected_id) and avail) selected_valid = true;
    }
    if (!selected_valid) {
        s.reset_selected_card_len = 0;
        for (cards) |card| {
            if (cardAvailable(card, now) and card.id.len > 0) {
                s.setSelectedResetCard(card.id);
                break;
            }
        }
        selected_id = s.selectedResetCard();
    }

    if (cards.len > 0) {
        const list = rect(inner.x, y, inner.w, @min(l.num(cards.len) * 63 - 5, @max(0, @min(286, r.h - 186))));
        var pane = try l.Pane.begin(f, list, list.w, id("usage.reset.cards"), &s.reset_scroll);
        defer pane.restore();
        for (cards, 0..) |card, i| {
            const avail = cardAvailable(card, now);
            const active = avail and selected_id.len > 0 and m.equal(card.id, selected_id);
            const row_r = pane.spacedRow(58, 5);
            if (row_r.intersect(list).isEmpty()) continue;
            const row_id = w.childId(id("usage.reset.card"), i);
            const row_in = try c.control(row_id, row_r, avail);
            if (active) {
                try ui.glass.paintGlassRowHighlight(c, row_r, 12, 1, 1);
            } else {
                try c.border(row_r, 12, ui.glass.glassControlBg(pal, false), pal.border_subtle, 1 / c.scale);
                if (avail) _ = try l.hoverGlassTween(c, w.childId(row_id, 777), row_r, 12, row_in.hovered and c.pressed == null);
            }
            const title = m.fallback(card.title, s.local("Codex Reset Card", "Codex 重置卡"));
            const text_top = row_r.y + (row_r.h - 36) * 0.5;
            try c.labelWeight(rect(row_r.x + 12, text_top, row_r.w - 110, 18), title, 13, .semibold, if (avail) pal.text else pal.text_subtle, false);
            const exp_str = if (card.expires_at > 0) try resetLabel(f, card.expires_at) else s.local("No expiration", "永久有效");
            try c.labelStyled(rect(row_r.x + 12, text_top + 20, row_r.w - 110, 16), m.fallback(exp_str, card.id), .{ .px = 11.5, .tnum = true, .color = pal.text_muted });
            const status_txt = if (m.equal(card.status, "redeemed"))
                s.local("Used", "已使用")
            else if (m.equal(card.status, "redeeming"))
                s.local("Redeeming", "使用中")
            else if (!avail)
                s.local("Expired", "已过期")
            else if (active)
                s.local("Selected", "已选择")
            else
                s.local("Available", "可用");
            try w.badge(c, rect(row_r.right() - 88, row_r.y + (row_r.h - 20) * 0.5, 76, 20), status_txt, if (active) .accent else if (avail) .success else .neutral);
            if (row_in.clicked and avail) {
                s.setSelectedResetCard(card.id);
                c.requestFrame();
            }
        }
        try pane.finish();
        y = list.bottom() + 5;
    } else {
        const empty_r = rect(inner.x, y, inner.w, 44);
        try c.border(empty_r, 12, pal.surface, pal.border_subtle, 1 / c.scale);
        try c.label(empty_r.inset(.symmetric(12, 0)), s.local("Card details unavailable — Codex will pick an available reset card.", "未获取到重置卡明细，将由 Codex 自动选择可用重置卡。"), 12, pal.text_muted, false);
        y += 52;
    }

    const nonce = s.ensureResetNonce();
    y += 4;

    if (s.data.codex_reset_error.len > 0) {
        try c.label(rect(inner.x, y, inner.w, 18), s.data.codex_reset_error, 12, pal.danger, false);
    }

    // Footer buttons (32 DIP regular dialog actions, 8 DIP gap)
    const foot_h = w.ControlMetrics.regular;
    const foot = rect(inner.x, inner.bottom() - foot_h, inner.w, foot_h);
    const ref_lbl = s.local("Refresh", "刷新");
    const refresh_w = @min(120, try l.buttonWidth(c, ref_lbl, .refresh));
    if (try l.glassButton(c, id("usage.reset.refresh"), rect(foot.x, foot.y, refresh_w, foot_h), ref_lbl, .refresh, !s.data.codex_reset_busy)) {
        try f.emit(.refresh_usage);
    }
    const cancel_lbl = s.tr(.cancel);
    const confirm_lbl = s.local("Confirm reset", "确认重置");
    const cancel_w = @max(72, try l.buttonWidth(c, cancel_lbl, null));
    const confirm_w = @max(112, try l.buttonWidth(c, confirm_lbl, .rotate_ccw));
    if (try l.glassButton(c, id("usage.reset.cancel"), rect(foot.right() - confirm_w - cancel_w - w.ControlMetrics.glass_gap, foot.y, cancel_w, foot_h), cancel_lbl, null, true)) {
        s.clearResetAttempt();
        c.requestFrame();
    }
    const can_confirm = !s.data.codex_reset_busy and ctx.quota.reset_credits > 0 and (cards.len == 0 or available_count > 0);
    if (try l.accentButton(c, id("usage.reset.confirm"), rect(foot.right() - confirm_w, foot.y, confirm_w, foot_h), confirm_lbl, .rotate_ccw, can_confirm)) {
        const chosen_card = try c.temp().dupe(u8, s.selectedResetCard());
        const key_copy = try c.temp().dupe(u8, nonce);
        s.confirm_reset_open = false;
        try f.emit(.{ .reset_codex_quota_card = .{ .credit_id = chosen_card, .idempotency_key = key_copy } });
    }
}

pub fn paint(p: *Pane) !void {
    const f = p.f;
    const s = f.s;
    const c = f.c;
    const cockpit = try cockpitCards(c.temp(), &s.data);
    if (s.usage_target != null) s.usage_filter = 0;
    if (s.usage_highlight) |key| {
        for (cockpit) |card| {
            if (display.target(card.provider) == key) break;
        } else {
            // A refresh removed the provider, not necessarily the row count.
            s.usage_highlight = null;
            p.scroll.offset = 0;
            c.requestFrame();
        }
    }
    const now = nowSeconds();
    const today = LocalTime.from(now) orelse return error.InvalidLocalTime;

    // Quota refreshes run silently (the header button reflects loading state without
    // inserting a notification banner or shifting the cockpit layout).

    // Keep the totals in view before the variable-length provider and reset lists.
    try telemetry(p);
    try cockpitDeck(p, cockpit, now, today);
    // A stale selection never falls through to another provider at the same index.
    if (s.usage_target != null and !s.data.quotas_loading) {
        s.usage_target = null;
        if (p.scroll.offset != 0) {
            p.scroll.offset = 0;
            c.requestFrame();
        }
    }

    try resetSchedule(p, cockpit, now, today);

    const stats = s.data.usage_stats;
    const days: []const m.protocol.UsageDayBucket = if (stats) |v| v.daily orelse &.{} else &.{};
    if (days.len == 0) {
        var windows: std.ArrayList(m.Str) = .empty;
        for (s.data.usage, [_]m.Str{ s.local("Today", "今日"), s.local("7 days", "近 7 天"), s.local("30 days", "近 30 天") }) |summary, period| {
            if (summary) |v| {
                const count = try @import("app").i18n.compactTokens(c.temp(), v.tokens, s.language(), "K");
                try windows.append(c.temp(), try f.fmt("{s}  {s} {s}{s}", .{ period, count, s.local("tokens", "令牌"), if (v.cost_usd) |cost| try f.fmt(" · ${d:.2}", .{cost}) else "" }));
            }
        }
        if (windows.items.len > 0) try p.note(try std.mem.join(c.temp(), "     ·     ", windows.items));
    }

    if (stats) |v| try analyticsBento(p, v, today);

    // Codex Quota Reset Confirmation Modal
    if (s.confirm_reset_open) {
        const codex_quota = findCodexQuota(cockpit);
        const reset_cards: []const m.protocol.QuotaResetCredit = codex_quota.reset_cards orelse &.{};
        const card_count = @min(reset_cards.len, 4);
        const modal_h: f32 = 210 + l.num(if (card_count > 0) card_count else 1) * 54;
        const modal_r = l.centered(c.viewport, @min(c.viewport.w - 32, 480), @min(c.viewport.h - 32, modal_h));
        var modal_ctx = ResetModalCtx{ .frame = f, .quota = codex_quota };
        const old_ud = c.user_data;
        c.user_data = &modal_ctx;
        defer c.user_data = old_ud;
        const before_actions = f.actions.items.len;
        const res = try w.glassModal(c, c.viewport, modal_r, .{
            .id = id("usage.reset.modal"),
            .open = &s.confirm_reset_open,
            .radius = 14,
            .dialog_material = true,
            .content = resetModalBody,
        });
        if (res.dismissed and f.actions.items.len == before_actions) s.clearResetAttempt();
    }
}

// ============================================================================
// Usage trends, agent composition and rankings
// ============================================================================

const TrendSummary = struct {
    total_turns: i64 = 0,
    total_tokens: i64 = 0,
    avg_turns: f64 = 0,
    avg_tokens: f64 = 0,
    max_val: f64 = 0,
    peak_idx: ?usize = null,
    peak_date: m.Str = "",
    active_days: usize = 0,
    streak_days: usize = 0,
    delta_pct: f64 = 0,
    has_delta: bool = false,
};

fn parseDateComponents(date: m.Str) ?struct { y: i32, m: u8, d: u8 } {
    if (date.len < 10 or date[4] != '-' or date[7] != '-') return null;
    const y = std.fmt.parseInt(i32, date[0..4], 10) catch return null;
    const mo = std.fmt.parseInt(u8, date[5..7], 10) catch return null;
    const da = std.fmt.parseInt(u8, date[8..10], 10) catch return null;
    if (mo < 1 or mo > 12 or da < 1 or da > 31) return null;
    return .{ .y = y, .m = mo, .d = da };
}

// Civil days since 1970-01-01 (Howard Hinnant's algorithm)
const civilFromDays = @import("app").time.civilFromDays;

const daysFromCivil = @import("app").time.daysFromCivil;

// Mon=0 .. Sun=6
fn weekdayFromDate(date: m.Str) ?usize {
    const parts = parseDateComponents(date) orelse return null;
    const days = daysFromCivil(parts.y, parts.m, parts.d);
    // 1970-01-01 was Thursday (index 3 in Mon=0..Sun=6)
    const idx = @mod(days + 3, 7);
    return @intCast(idx);
}

fn usageWindowBuckets(f: *m.Frame, daily: []const m.protocol.UsageDayBucket, want_days: usize, today: LocalTime) ![]const m.protocol.UsageDayBucket {
    if (daily.len >= want_days) return daily[daily.len - want_days ..];
    const out = try f.c.temp().alloc(m.protocol.UsageDayBucket, want_days);
    const today_days = daysFromCivil(today.year + 1900, @intCast(today.month + 1), @intCast(today.day));
    if (daily.len == 0) {
        const start = today_days - @as(i64, @intCast(want_days - 1));
        for (out, 0..) |*slot, i| {
            const c = civilFromDays(start + @as(i64, @intCast(i)));
            slot.* = .{ .date = try f.fmt("{d:0>4}-{d:0>2}-{d:0>2}", .{ @as(u32, @intCast(@max(0, c.y))), c.m, c.d }) };
        }
        return out;
    }
    const pad = want_days - daily.len;
    const first_day = if (parseDateComponents(daily[0].date)) |parts|
        daysFromCivil(parts.y, parts.m, parts.d)
    else
        today_days - @as(i64, @intCast(daily.len - 1));
    for (0..pad) |i| {
        const c = civilFromDays(first_day - @as(i64, @intCast(pad - i)));
        out[i] = .{ .date = try f.fmt("{d:0>4}-{d:0>2}-{d:0>2}", .{ @as(u32, @intCast(@max(0, c.y))), c.m, c.d }) };
    }
    @memcpy(out[pad..], daily);
    return out;
}

fn computeTrendSummary(window: []const m.protocol.UsageDayBucket, full: []const m.protocol.UsageDayBucket, by_tokens: bool) TrendSummary {
    var out = TrendSummary{};
    if (window.len == 0) return out;
    for (window, 0..) |d, i| {
        out.total_turns += @max(0, d.turns);
        out.total_tokens += @max(0, d.total_tokens);
        if (d.turns > 0 or d.total_tokens > 0) out.active_days += 1;
        const val: f64 = @floatFromInt(@max(0, if (by_tokens) d.total_tokens else d.turns));
        if (val > out.max_val) {
            out.max_val = val;
            out.peak_idx = i;
            out.peak_date = d.date;
        }
    }
    const n: f64 = @floatFromInt(window.len);
    out.avg_turns = @as(f64, @floatFromInt(out.total_turns)) / n;
    out.avg_tokens = @as(f64, @floatFromInt(out.total_tokens)) / n;

    const src = if (full.len >= window.len) full else window;
    var end: isize = @as(isize, @intCast(src.len)) - 1;
    if (end >= 0 and src[@intCast(end)].turns <= 0 and src[@intCast(end)].total_tokens <= 0) end -= 1;
    while (end >= 0) : (end -= 1) {
        const d = src[@intCast(end)];
        if (d.turns > 0 or d.total_tokens > 0) out.streak_days += 1 else break;
    }

    const sumSlice = struct {
        fn run(sl: []const m.protocol.UsageDayBucket, tok: bool) f64 {
            var acc: f64 = 0;
            for (sl) |d| acc += @floatFromInt(@max(0, if (tok) d.total_tokens else d.turns));
            return acc;
        }
    }.run;

    var cur_half: f64 = 0;
    var prev_half: f64 = 0;
    if (window.len == 7 and full.len >= 14) {
        cur_half = sumSlice(full[full.len - 7 ..], by_tokens);
        prev_half = sumSlice(full[full.len - 14 .. full.len - 7], by_tokens);
    } else if (window.len >= 2) {
        const half = window.len / 2;
        cur_half = sumSlice(window[window.len - half ..], by_tokens);
        prev_half = sumSlice(window[0..half], by_tokens);
    }
    if (prev_half > 0) {
        out.delta_pct = ((cur_half - prev_half) / prev_half) * 100.0;
        out.has_delta = true;
    }
    return out;
}

fn formatAvg(f: *m.Frame, avg: f64, by_tokens: bool) !m.Str {
    if (by_tokens) return tokenCount(f, @intFromFloat(@round(avg)));
    if (avg >= 100) return f.fmt("{d:.0}", .{avg});
    if (avg >= 10) return f.fmt("{d:.1}", .{avg});
    if (avg > 0) return f.fmt("{d:.1}", .{avg});
    return "0";
}

fn paintTokenStackedBar(c: *w.UiContext, r: w.Rect, read_tok: i64, write_tok: i64, in_tok: i64, out_tok: i64) !void {
    const pal = c.palette;
    const rad = r.h / 2;
    try c.box(r, rad, alpha(pal.text_subtle, 0.16));
    const vals = [4]i64{ @max(0, read_tok), @max(0, write_tok), @max(0, in_tok), @max(0, out_tok) };
    const cols = [4]w.Color{ pal.success, pal.warning, pal.accent, pal.info };
    var total: f32 = 0;
    var non_zero: usize = 0;
    for (vals) |v| {
        if (v > 0) {
            total += @floatFromInt(v);
            non_zero += 1;
        }
    }
    if (total <= 0 or non_zero == 0) return;
    const gap: f32 = 1.5;
    const avail = @max(0, r.w - gap * l.num(non_zero - 1));
    var x = r.x;
    var seen: usize = 0;
    for (vals, cols) |v, col| {
        if (v <= 0) continue;
        seen += 1;
        const frac = @as(f32, @floatFromInt(v)) / total;
        const seg_w = if (seen == non_zero) @max(0, r.right() - x) else @max(2, avail * frac);
        if (seg_w > 0.5) try c.box(rect(x, r.y, @min(seg_w, @max(0, r.right() - x)), r.h), rad, col);
        x += seg_w + gap;
    }
}

const AnalyticsColumn = struct {
    x: f32,
    y: f32,
    width: f32,

    fn next(col: *AnalyticsColumn, h: f32) w.Rect {
        const card = rect(col.x, col.y, col.width, h);
        col.y += h + 10;
        return card;
    }
};

fn analyticsBento(p: *Pane, stats: m.protocol.UsageStats, today: LocalTime) !void {
    const runtimes = stats.by_runtime orelse &.{};
    const models = stats.by_model orelse &.{};
    const projects = try buildProjectRows(p.f, stats);
    const daily = stats.daily orelse &.{};
    const hourly = stats.hourly_turns orelse &.{};
    const weekdays = stats.weekday_turns orelse &.{};
    const has_trend = daily.len > 0 or hourly.len > 0 or weekdays.len > 0;
    const has_agents = runtimes.len > 0;
    const has_projects = projects.len > 0;
    const has_models = models.len > 0;
    if (!has_trend and !has_agents and !has_projects and !has_models) return;

    // Advance columns independently. Short agent lists should not inherit the
    // full height of the trend plot, and small windows keep the same reading order.
    const split = p.body.w >= 820 and (has_trend or has_projects) and (has_agents or has_models);
    const left_w = if (split) @floor((p.body.w - 10) * (14.0 / 24.0)) else p.body.w;
    var left = AnalyticsColumn{ .x = p.body.x, .y = p.y, .width = left_w };
    var right = AnalyticsColumn{ .x = p.body.x + left_w + 10, .y = p.y, .width = p.body.w - left_w - 10 };
    const secondary = if (split) &right else &left;
    if (has_trend) {
        const card = left.next(if (left.width - 32 < 430) 442 else 374);
        if (!card.intersect(p.view).isEmpty()) try paintTrendCard(p.f, card, stats, today);
    }
    if (has_agents) {
        const card = secondary.next(88 + l.num(@min(runtimes.len, 6)) * 48);
        if (!card.intersect(p.view).isEmpty()) try paintAgentCard(p.f, card, runtimes);
    }
    if (has_projects) {
        const col = if (!has_models and secondary.y < left.y) secondary else &left;
        const shown = @min(projects.len, 10);
        const card = col.next(60 + l.num(shown) * 50);
        if (!card.intersect(p.view).isEmpty()) try paintProjectActivityCard(p.f, card, projects, shown);
    }
    if (has_models) {
        const shown = @min(models.len, 8);
        const card = secondary.next(60 + l.num(shown) * 50);
        if (!card.intersect(p.view).isEmpty()) try paintTopModelsCard(p.f, card, models, shown);
    }
    p.y = @max(left.y, right.y);
}

fn paintTrendCard(f: *m.Frame, card_r: w.Rect, stats: m.protocol.UsageStats, today: LocalTime) !void {
    const c = f.c;
    const s = f.s;
    const pal = c.palette;
    try l.glassCardRadius(c, card_r, 14);
    const body = card_r.inset(.symmetric(16, 15));

    const ranges = [_]usize{ 7, 14, 30 };
    const want_days = ranges[@min(s.trend_range, 2)];
    const full_days = stats.daily orelse &.{};
    const window = try usageWindowBuckets(f, full_days, want_days, today);
    const summary = computeTrendSummary(window, full_days, s.trend_tokens);

    // Header controls (7天|14天|30天 + 回合|Token) — exact Go glassSegmented (31px track, 26px inner items)
    const range_opts = [_]m.Str{ s.local("7d", "7天"), s.local("14d", "14天"), s.local("30d", "30天") };
    const unit_opts = [_]m.Str{ s.local("Turns", "回合"), s.local("Tokens", "Token") };
    const range_w = try segmentWidth(c, &range_opts);
    const unit_w = try segmentWidth(c, &unit_opts);
    const ctrl_w = range_w + unit_w + 6;
    const head_r = rect(body.x, body.y, body.w, 38);
    const title = switch (want_days) {
        7 => s.local("7-day activity", "近 7 天使用趋势"),
        30 => s.local("30-day activity", "近 30 天使用趋势"),
        else => s.local("14-day activity", "近 14 天使用趋势"),
    };
    const title_w = @max(80, head_r.w - ctrl_w - 8);
    try c.labelWeight(rect(head_r.x, head_r.y, title_w, 19), title, 13.5, w.numericWeight(650), pal.text, false);

    s.trend_range = try segment(c, id("usage.days"), rect(head_r.right() - ctrl_w, head_r.y + 3, range_w, glass_seg_height), &range_opts, s.trend_range);
    s.trend_tokens = (try segment(c, id("usage.unit"), rect(head_r.right() - unit_w, head_r.y + 3, unit_w, glass_seg_height), &unit_opts, @intFromBool(s.trend_tokens))) == 1;

    // Bar Chart Area
    const plot_top = head_r.bottom() + 10;
    const plot_h: f32 = 96;
    const plot = rect(body.x, plot_top, body.w, plot_h);
    const bar_area = rect(plot.x, plot.y + 14, plot.w, plot.h - 14);
    const count = window.len;
    const gap: f32 = if (count > 20) 3 else if (count > 10) 6 else 10;
    const raw_bw = if (count > 0) (bar_area.w - gap * l.num(count - 1)) / l.num(count) else 10;
    const bw = @max(3, @min(if (count <= 7) @as(f32, 34) else if (count <= 14) @as(f32, 22) else 12, raw_bw));
    const slot_w = if (count > 0) (bar_area.w - gap * l.num(count - 1)) / l.num(count) else 10;

    var hovered_day: ?usize = null;
    for (window, 0..) |d, idx| {
        const sx = bar_area.x + l.num(idx) * (slot_w + gap);
        const item_id = m.keyed(id("usage.trend.bar"), d.date);
        try c.region(item_id, rect(sx, plot.y, slot_w, plot.h), false, .pointer);
        if (c.hovered == item_id) hovered_day = idx;
    }

    // Subtitle in header (idle prompt at rest, live day metrics when hovering a bar — exact Go parity)
    const sub_text = if (hovered_day) |idx| blk: {
        const db = window[idx];
        const dlbl = if (idx + 1 == window.len) try f.fmt("{s} {s}", .{ s.local("Today", "今天"), shortDate(db.date) }) else shortDate(db.date);
        if (db.total_tokens > 0) {
            if (cacheHitRate(db.input_tokens, db.cache_read_tokens, db.cache_write_tokens)) |hit| {
                break :blk try f.fmt("{s} · {d} {s} · {s} tok · {s} {d:.1}%", .{ dlbl, db.turns, s.local("turns", "回合"), try tokenCount(f, db.total_tokens), s.local("Hit", "命中"), hit });
            }
            break :blk try f.fmt("{s} · {d} {s} · {s} tok", .{ dlbl, db.turns, s.local("turns", "回合"), try tokenCount(f, db.total_tokens) });
        }
        break :blk try f.fmt("{s} · {d} {s}", .{ dlbl, db.turns, s.local("turns", "回合") });
    } else s.local("Hover bar to inspect", "悬停柱条查看当日明细");
    try c.label(rect(head_r.x, head_r.y + 21, title_w, 16), sub_text, 11, if (hovered_day != null) pal.text_muted else pal.text_subtle, false);

    // Top-left peak Y-axis caption
    if (summary.max_val > 0) {
        const peak_lbl = if (s.trend_tokens) try tokenCount(f, @intFromFloat(@round(summary.max_val))) else try f.fmt("{d:.0}", .{summary.max_val});
        try c.labelStyled(rect(plot.x, plot.y, 70, 13), peak_lbl, .{ .px = 10, .mono = true, .color = pal.text_subtle });
    }

    // Dashed average line + right-aligned label
    const avg_val = if (s.trend_tokens) summary.avg_tokens else summary.avg_turns;
    const max_den = @max(1.0, summary.max_val);
    if (avg_val > 0 and summary.max_val > 0) {
        const avg_frac: f32 = @floatCast(std.math.clamp(avg_val / max_den, 0, 1));
        const avg_y = bar_area.bottom() - bar_area.h * avg_frac;
        var dash = plot.x;
        while (dash < plot.right()) : (dash += 7) {
            try c.box(rect(dash, avg_y, @min(3.5, plot.right() - dash), 1), 0, alpha(pal.accent, 0.34));
        }
        const avg_lbl = try f.fmt("{s} {s}", .{ s.local("Avg", "均值"), try formatAvg(f, avg_val, s.trend_tokens) });
        const avg_w = try monoWidth(c, avg_lbl, 9.5, .medium) + 8;
        const avg_r = rect(plot.right() - avg_w, @max(plot.y, avg_y - 14), avg_w, 13);
        try c.labelStyled(avg_r, avg_lbl, .{ .px = 9.5, .mono = true, .weight = .medium, .align_x = .right, .color = alpha(pal.accent, 0.85) });
    }

    // The first sample is already final, including data delivered after navigation.
    for (window, 0..) |d, idx| {
        const raw_v = @max(0, if (s.trend_tokens) d.total_tokens else d.turns);
        const frac: f32 = if (summary.max_val > 0) @floatCast(@as(f64, @floatFromInt(raw_v)) / max_den) else 0;
        const item_id = m.keyed(id("usage.trend.bar"), d.date);
        const bar_key = w.childId(item_id, 1);
        const anim_frac = try c.tweenInteractive(bar_key, frac, 0.26, .disclosureOpen);
        const sx = bar_area.x + l.num(idx) * (slot_w + gap);
        const bx = sx + (slot_w - bw) / 2;
        const is_hov = hovered_day == idx;
        const is_today = idx + 1 == count;
        const hov_t = try c.tweenInteractive(w.childId(item_id, 2), if (is_hov) 1.0 else 0.0, 0.12, .disclosureOpen);
        if (hov_t > 0.005) {
            try c.box(rect(sx, bar_area.y, slot_w, bar_area.h), 4, alpha(pal.accent, 0.09 * hov_t));
        }
        const bh: f32 = if (raw_v > 0) @max(4, bar_area.h * anim_frac) else 2.5;
        const col = if (raw_v <= 0)
            alpha(pal.border_strong, 0.32)
        else if (is_hov or is_today)
            pal.accent
        else if (summary.peak_idx == idx)
            alpha(pal.accent, 0.78)
        else
            alpha(pal.accent, 0.56);
        try c.box(rect(bx, bar_area.bottom() - bh, bw, bh), @min(4, bw / 2), col);
    }

    // Bottom X-axis baseline & labels (start | mid | Today)
    const axis_y = plot.bottom() + 4;
    if (window.len > 0) {
        try c.labelStyled(rect(body.x, axis_y, 60, 14), shortDate(window[0].date), .{ .px = 10, .mono = true, .color = pal.text_subtle });
        try c.labelStyled(rect(body.x + body.w * 0.35, axis_y, body.w * 0.3, 14), shortDate(window[window.len / 2].date), .{ .px = 10, .mono = true, .align_x = .center, .color = pal.text_subtle });
        try c.labelStyled(rect(body.right() - 56, axis_y, 56, 14), s.local("Today", "今天"), .{ .px = 10, .weight = .medium, .align_x = .right, .color = pal.accent });
    }

    // Module 1: 4-Column Period Summary Strip
    var y = axis_y + 20;
    try c.divider(rect(body.x, y, body.w, 1));
    y += 9;
    const sum_r = rect(body.x, y, body.w, 48);
    const total_main = if (s.trend_tokens)
        (if (summary.total_tokens == 0) "0" else try tokenCount(f, summary.total_tokens))
    else
        try f.fmt("{d}", .{summary.total_turns});
    const total_sub = if (s.trend_tokens)
        try f.fmt("{d} {s}", .{ summary.total_turns, s.local("turns", "回合") })
    else
        try f.fmt("{s} tok", .{try tokenCount(f, summary.total_tokens)});

    const avg_main = try formatAvg(f, avg_val, s.trend_tokens);
    var delta_lbl: m.Str = "";
    var delta_col = pal.text_muted;
    if (summary.has_delta) {
        const dp: i32 = @intFromFloat(@round(summary.delta_pct));
        if (dp > 0) {
            delta_lbl = try f.fmt("↑{d}%", .{dp});
            delta_col = pal.success;
        } else if (dp < 0) {
            delta_lbl = try f.fmt("↓{d}%", .{-dp});
            delta_col = pal.warning;
        } else {
            delta_lbl = "0%";
        }
    }

    const peak_main = if (summary.max_val <= 0) "—" else if (s.trend_tokens) try tokenCount(f, @intFromFloat(@round(summary.max_val))) else try f.fmt("{d:.0}", .{summary.max_val});
    const peak_sub = if (summary.max_val <= 0) "" else if (summary.peak_idx == window.len - 1) s.local("Today", "今天") else shortDate(summary.peak_date);
    const active_main = try f.fmt("{d}/{d}", .{ summary.active_days, window.len });
    const streak_lbl = if (summary.streak_days >= 2)
        (if (s.language() == .en) try f.fmt("{d}d streak", .{summary.streak_days}) else try f.fmt("连 {d} 天", .{summary.streak_days}))
    else
        "";

    const SumCol = struct { title: m.Str, val: m.Str, pill: m.Str, pill_col: w.Color, sub: m.Str };
    const cols_data = [4]SumCol{
        .{ .title = s.local("Period total", "周期累计"), .val = total_main, .pill = "", .pill_col = pal.text_muted, .sub = total_sub },
        .{ .title = s.local("Daily avg", "日均用量"), .val = avg_main, .pill = delta_lbl, .pill_col = delta_col, .sub = s.local("/day", "/天") },
        .{ .title = s.local("Peak", "最高峰值"), .val = peak_main, .pill = "", .pill_col = pal.text_muted, .sub = peak_sub },
        .{ .title = s.local("Active days", "活跃天数"), .val = active_main, .pill = streak_lbl, .pill_col = pal.accent, .sub = "" },
    };
    for (cols_data, 0..) |col, i| {
        const cr = l.column(sum_r, i, 4, 8);
        try c.labelWeight(rect(cr.x, cr.y, cr.w, 14), col.title, 10.5, w.numericWeight(520), pal.text_subtle, false);
        const val_w = try monoWidth(c, col.val, 13.5, .semibold) + 4;
        try c.labelStyled(rect(cr.x, cr.y + 15, @min(cr.w, val_w), 18), col.val, .{ .px = 13.5, .mono = true, .weight = .semibold, .color = pal.text });
        if (col.pill.len > 0) {
            const pw = try monoWidth(c, col.pill, 9.5, .semibold) + 12;
            const px = cr.x + val_w + 4;
            if (px + pw <= cr.right() + 2) {
                const pr = rect(px, cr.y + 16, pw, 16);
                try c.box(pr, 8, alpha(col.pill_col, 0.13));
                try c.labelStyled(pr, col.pill, .{ .px = 9.5, .mono = true, .weight = .semibold, .align_x = .center, .color = col.pill_col });
            }
        }
        if (col.sub.len > 0) {
            try c.label(rect(cr.x, cr.y + 34, cr.w, 14), col.sub, 10, pal.text_subtle, false);
        }
    }

    // Module 2: Hover-Linked Token Breakdown & Cache Hit Proportion Bar
    y = sum_r.bottom() + 6;
    try c.divider(rect(body.x, y, body.w, 1));
    y += 9;
    var bk_read: i64 = 0;
    var bk_write: i64 = 0;
    var bk_in: i64 = 0;
    var bk_out: i64 = 0;
    const bk_title = if (hovered_day) |idx| blk: {
        const db = window[idx];
        bk_read = @max(0, db.cache_read_tokens);
        bk_write = @max(0, db.cache_write_tokens);
        bk_in = @max(0, db.input_tokens);
        bk_out = @max(0, db.output_tokens);
        const dlbl = if (idx + 1 == window.len) s.local("Today", "今天") else shortDate(db.date);
        break :blk try f.fmt("{s} · {s}", .{ s.local("Day mix", "当日构成"), dlbl });
    } else blk: {
        for (window) |db| {
            bk_read += @max(0, db.cache_read_tokens);
            bk_write += @max(0, db.cache_write_tokens);
            bk_in += @max(0, db.input_tokens);
            bk_out += @max(0, db.output_tokens);
        }
        break :blk try f.fmt("{s} · {d}{s}", .{ s.local("Token breakdown", "Token 构成"), want_days, s.local("d", "天") });
    };
    const bk_head = rect(body.x, y, body.w, 18);
    const bk_tw = try textWidth(c, bk_title, 10.5, .medium);
    try c.labelWeight(rect(bk_head.x, bk_head.y, bk_tw + 2, 18), bk_title, 10.5, .medium, pal.text_muted, false);
    var left_end = bk_head.x + bk_tw + 8;
    if (cacheHitRate(bk_in, bk_read, bk_write)) |hit| {
        const hit_lbl = try f.fmt("{s} {d:.1}%", .{ s.local("Cache hit", "缓存命中"), hit });
        const hw = try monoWidth(c, hit_lbl, 9.5, .medium) + 12;
        const hr = rect(left_end, bk_head.y + 1, hw, 16);
        try c.box(hr, 8, alpha(pal.success, 0.13));
        try c.labelStyled(hr, hit_lbl, .{ .px = 9.5, .mono = true, .weight = .medium, .align_x = .center, .color = pal.success });
        left_end = hr.right() + 8;
    }
    if (bk_read + bk_write + bk_in + bk_out > 0 and bk_head.right() - left_end >= 120) {
        const LegendItem = struct { col: w.Color, txt: m.Str };
        var legend: [4]LegendItem = undefined;
        var lcount: usize = 0;
        if (bk_read > 0) {
            legend[lcount] = .{ .col = pal.success, .txt = try f.fmt("{s} {s}", .{ s.local("Cache", "缓存读"), try tokenCount(f, bk_read) }) };
            lcount += 1;
        }
        if (bk_write > 0) {
            legend[lcount] = .{ .col = pal.warning, .txt = try f.fmt("{s} {s}", .{ s.local("Write", "缓存写"), try tokenCount(f, bk_write) }) };
            lcount += 1;
        }
        if (bk_in > 0) {
            legend[lcount] = .{ .col = pal.accent, .txt = try f.fmt("{s} {s}", .{ s.local("In", "输入"), try tokenCount(f, bk_in) }) };
            lcount += 1;
        }
        if (bk_out > 0) {
            legend[lcount] = .{ .col = pal.info, .txt = try f.fmt("{s} {s}", .{ s.local("Out", "输出"), try tokenCount(f, bk_out) }) };
            lcount += 1;
        }
        var rx = bk_head.right();
        var li = lcount;
        while (li > 0) {
            li -= 1;
            const item = legend[li];
            const iw = try monoWidth(c, item.txt, 10, .regular) + 3;
            if (rx - iw - 10 < left_end) break;
            rx -= iw;
            try c.labelStyled(rect(rx, bk_head.y, iw, 18), item.txt, .{ .px = 10, .mono = true, .color = pal.text_subtle });
            rx -= 8;
            try c.box(rect(rx + 1, bk_head.y + 6.5, 5, 5), 2.5, item.col);
            rx -= 7;
        }
    }
    try paintTokenStackedBar(c, rect(body.x, bk_head.bottom() + 6, body.w, 5), bk_read, bk_write, bk_in, bk_out);

    // Module 3: Activity Rhythm Strip (24h Hourly | Mon-Sun Weekday)
    y = bk_head.bottom() + 18;
    try c.divider(rect(body.x, y, body.w, 1));
    y += 9;

    const hourly = stats.hourly_turns orelse &.{};
    var weekdays: [7]i64 = @splat(0);
    var has_wd = false;
    if (stats.weekday_turns) |wd_src| {
        for (0..@min(wd_src.len, 7)) |i| {
            weekdays[i] = @max(0, wd_src[i]);
            if (weekdays[i] > 0) has_wd = true;
        }
    }
    if (!has_wd) {
        for (window) |db| {
            if (weekdayFromDate(db.date)) |wd_idx| {
                weekdays[wd_idx] += @max(0, db.turns);
                if (db.turns > 0) has_wd = true;
            }
        }
    }

    const rhythm_h = @max(56, body.bottom() - y);
    if (body.w < 430) {
        const half_h = @max(54, (rhythm_h - 10) / 2);
        try paintHourlyRhythm(f, rect(body.x, y, body.w, half_h), hourly);
        try paintWeekdayRhythm(f, rect(body.x, y + half_h + 10, body.w, half_h), &weekdays);
    } else {
        const rgap: f32 = 16;
        const hw = @floor((body.w - rgap) * (13.0 / 22.0));
        const ww = body.w - rgap - hw;
        try paintHourlyRhythm(f, rect(body.x, y, hw, rhythm_h), hourly);
        try paintWeekdayRhythm(f, rect(body.x + hw + rgap, y, ww, rhythm_h), &weekdays);
    }
}

fn paintHourlyRhythm(f: *m.Frame, r: w.Rect, hourly: []const i64) !void {
    const c = f.c;
    const s = f.s;
    const pal = c.palette;
    var vals: [24]i64 = @splat(0);
    var max_v: i64 = 0;
    var peak_h: ?usize = null;
    for (0..@min(hourly.len, 24)) |i| {
        vals[i] = @max(0, hourly[i]);
        if (vals[i] > max_v) {
            max_v = vals[i];
            peak_h = i;
        }
    }
    const bar_r = rect(r.x, r.y + 19, r.w, 26);
    const gap: f32 = 2;
    const cw = @max(2, (bar_r.w - gap * 23) / 24);
    var hov_h: ?usize = null;
    for (0..24) |h| {
        const slot = rect(bar_r.x + l.num(h) * (cw + gap), bar_r.y, cw, bar_r.h);
        const hid = w.childId(id("usage.rhythm.hour"), h);
        try c.region(hid, slot, false, .pointer);
        if (c.hovered == hid) hov_h = h;
    }
    try c.labelWeight(rect(r.x, r.y, r.w * 0.56, 15), s.local("Hourly rhythm", "24 小时活跃时段"), 10.5, w.numericWeight(560), pal.text_muted, false);
    const right_lbl = if (hov_h) |h|
        try f.fmt("{d:0>2}:00 · {d} {s}", .{ h, vals[h], s.local("turns", "回合") })
    else if (peak_h) |ph|
        try f.fmt("{s} {d:0>2}:00", .{ s.local("Peak", "高峰"), ph })
    else
        "—";
    try c.labelStyled(rect(r.x + r.w * 0.48, r.y, r.w * 0.52, 15), right_lbl, .{ .px = 10, .mono = true, .align_x = .right, .color = pal.text_subtle });

    for (0..24) |h| {
        const sx = bar_r.x + l.num(h) * (cw + gap);
        const is_hov = hov_h == h;
        const is_peak = peak_h == h and max_v > 0;
        if (is_hov) try c.box(rect(sx, bar_r.y, cw, bar_r.h), 2, alpha(pal.accent, 0.12));
        if (max_v <= 0 or vals[h] <= 0) {
            try c.box(rect(sx, bar_r.bottom() - 2.5, cw, 2.5), 1.2, alpha(pal.border_strong, 0.35));
        } else {
            const frac = @as(f32, @floatFromInt(vals[h])) / @as(f32, @floatFromInt(max_v));
            const bh = @max(4, (bar_r.h - 2) * frac);
            const col = if (is_peak or is_hov) pal.accent else alpha(pal.accent, 0.28 + 0.46 * frac);
            try c.box(rect(sx, bar_r.bottom() - bh, cw, bh), @min(2, cw / 2), col);
        }
    }
    const ticks = [_]m.Str{ "00", "06", "12", "18", "23" };
    const tick_y = bar_r.bottom() + 4;
    for (ticks, 0..) |tk, i| {
        const tw: f32 = 20;
        const frac = l.num(i) / 4.0;
        const tx = r.x + (r.w - tw) * frac;
        try c.labelStyled(rect(tx, tick_y, tw, 12), tk, .{ .px = 9, .mono = true, .align_x = if (i == 0) .left else if (i == 4) .right else .center, .color = alpha(pal.text_subtle, 0.85) });
    }
}

fn paintWeekdayRhythm(f: *m.Frame, r: w.Rect, weekdays: *const [7]i64) !void {
    const c = f.c;
    const s = f.s;
    const pal = c.palette;
    var max_v: i64 = 0;
    var peak_wd: ?usize = null;
    for (weekdays, 0..) |v, i| {
        if (v > max_v) {
            max_v = v;
            peak_wd = i;
        }
    }
    const bar_r = rect(r.x, r.y + 19, r.w, 26);
    var hov_wd: ?usize = null;
    for (0..7) |i| {
        const cell = l.column(bar_r, i, 7, 4);
        const wid = w.childId(id("usage.rhythm.weekday"), i);
        try c.region(wid, cell, false, .pointer);
        if (c.hovered == wid) hov_wd = i;
    }
    const wd_full_en = [_]m.Str{ "Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun" };
    const wd_full_zh = [_]m.Str{ "周一", "周二", "周三", "周四", "周五", "周六", "周日" };
    const wd_short_en = [_]m.Str{ "M", "T", "W", "T", "F", "S", "S" };
    const wd_short_zh = [_]m.Str{ "一", "二", "三", "四", "五", "六", "日" };

    try c.labelWeight(rect(r.x, r.y, r.w * 0.56, 15), s.local("Weekday rhythm", "星期活跃分布"), 10.5, w.numericWeight(560), pal.text_muted, false);
    const right_lbl = if (hov_wd) |wd|
        try f.fmt("{s} · {d} {s}", .{ s.local(wd_full_en[wd], wd_full_zh[wd]), weekdays[wd], s.local("turns", "回合") })
    else if (peak_wd) |pw|
        try f.fmt("{s} {s}", .{ s.local("Busiest", "最活跃"), s.local(wd_full_en[pw], wd_full_zh[pw]) })
    else
        "—";
    try c.labelStyled(rect(r.x + r.w * 0.46, r.y, r.w * 0.54, 15), right_lbl, .{ .px = 10, .mono = true, .align_x = .right, .color = pal.text_subtle });

    const tick_y = bar_r.bottom() + 4;
    for (0..7) |i| {
        const cell = l.column(bar_r, i, 7, 4);
        const is_hov = hov_wd == i;
        const is_peak = peak_wd == i and max_v > 0;
        if (is_hov) try c.box(cell, 3, alpha(pal.accent, 0.12));
        const bw = @min(cell.w, 16);
        const bx = cell.x + (cell.w - bw) / 2;
        if (max_v <= 0 or weekdays[i] <= 0) {
            try c.box(rect(bx, cell.bottom() - 2.5, bw, 2.5), 1.2, alpha(pal.border_strong, 0.35));
        } else {
            const frac = @as(f32, @floatFromInt(weekdays[i])) / @as(f32, @floatFromInt(max_v));
            const bh = @max(4, (cell.h - 2) * frac);
            const col = if (is_peak or is_hov) pal.accent else alpha(pal.accent, 0.32 + 0.44 * frac);
            try c.box(rect(bx, cell.bottom() - bh, bw, bh), 2.5, col);
        }
        try c.labelWeight(rect(cell.x, tick_y, cell.w, 13), s.local(wd_short_en[i], wd_short_zh[i]), 9.5, if (is_peak) .medium else .regular, if (is_peak) pal.accent else pal.text_subtle, true);
    }
}

fn paintAgentCard(f: *m.Frame, card_r: w.Rect, runtimes: []const m.protocol.RuntimeUsageStat) !void {
    const c = f.c;
    const s = f.s;
    const pal = c.palette;
    try l.glassCardRadius(c, card_r, 14);
    const body = card_r.inset(.symmetric(16, 15));

    // Header: Agent 用量构成 | [Token | 会话]
    const head_r = rect(body.x, body.y, body.w, glass_seg_height);
    const mode_opts = [_]m.Str{ s.local("Tokens", "Token"), s.local("Sessions", "会话") };
    const mode_w = try segmentWidth(c, &mode_opts);
    try c.labelWeight(rect(head_r.x, head_r.y, head_r.w - mode_w - 8, head_r.h), s.local("Agent composition", "Agent 用量构成"), 13.5, w.numericWeight(650), pal.text, false);
    s.usage_agent_sessions = (try segment(c, id("usage.agent.metric"), rect(head_r.right() - mode_w, head_r.y, mode_w, glass_seg_height), &mode_opts, @intFromBool(s.usage_agent_sessions))) == 1;

    var total_tok: f64 = 0;
    var total_thr: f64 = 0;
    for (runtimes) |rt| {
        total_tok += @floatFromInt(@max(0, rt.total_tokens));
        total_thr += @floatFromInt(@max(0, rt.threads));
    }
    const use_tokens = !s.usage_agent_sessions and total_tok > 0;
    const denom = if (use_tokens) total_tok else total_thr;

    // Stacked multi-agent proportion bar
    const bar_r = rect(body.x, head_r.bottom() + 10, body.w, 6);
    try c.box(bar_r, 3, alpha(pal.text_subtle, 0.16));
    if (denom > 0) {
        var visible_count: usize = 0;
        for (runtimes) |rt| {
            const v: f64 = @floatFromInt(@max(0, if (use_tokens) rt.total_tokens else rt.threads));
            if (v / denom > 0.0005) visible_count += 1;
        }
        if (visible_count > 0) {
            const gap: f32 = 2;
            const avail = @max(0, bar_r.w - gap * l.num(visible_count - 1));
            var x = bar_r.x;
            var drawn: usize = 0;
            for (runtimes) |rt| {
                const v: f64 = @floatFromInt(@max(0, if (use_tokens) rt.total_tokens else rt.threads));
                const frac: f32 = @floatCast(v / denom);
                if (frac <= 0.0005) continue;
                drawn += 1;
                const sw = if (drawn == visible_count) @max(0, bar_r.right() - x) else @max(2, avail * frac);
                if (sw > 0.5) try c.box(rect(x, bar_r.y, @min(sw, @max(0, bar_r.right() - x)), bar_r.h), 3, agentBrandHue(pal, rt.runtime));
                x += sw + gap;
            }
        }
    }

    // Per-agent rows
    var y = bar_r.bottom() + 8;
    const limit = @min(runtimes.len, 6);
    for (runtimes[0..limit], 0..) |rt, i| {
        const row_h: f32 = 46;
        if (y + row_h > body.bottom() + 4) break;
        const rr = rect(body.x, y, body.w, row_h);
        if (i + 1 < limit) try c.divider(rect(rr.x, rr.bottom() - 1, rr.w, 1));

        const hue = agentBrandHue(pal, rt.runtime);
        try c.box(rect(rr.x + 2, rr.y + (rr.h - 7) / 2, 7, 7), 3.5, hue);
        try c.runtimeBrand(quotaProviderKey(rt.runtime), rect(rr.x + 17, rr.y + (rr.h - 15) / 2, 15, 15), null);

        const val_num: f64 = @floatFromInt(@max(0, if (use_tokens) rt.total_tokens else rt.threads));
        const pct: i32 = if (denom > 0 and val_num > 0) @intFromFloat(@round(val_num * 100.0 / denom)) else 0;
        const main_val = if (use_tokens)
            (if (rt.total_tokens > 0) try tokenCount(f, rt.total_tokens) else "0")
        else
            try f.fmt("{d} {s}", .{ rt.threads, s.local("sessions", "会话") });
        const pct_lbl = try f.fmt("{d}%", .{pct});

        const right_w: f32 = 82;
        const tx = rr.x + 40;
        const tw = @max(40, rr.right() - right_w - tx - 6);
        try c.labelWeight(rect(tx, rr.y + 6, tw, 17), runtimeDisplayName(rt.runtime), 12.5, w.numericWeight(580), pal.text, false);

        var sub = try f.fmt("{d} {s} · {d} {s}", .{ rt.turns, s.local("turns", "回合"), rt.threads, s.local("sessions", "会话") });
        if (rt.avg_tok_per_sec > 0) sub = try f.fmt("{s} · {d:.0} tok/s", .{ sub, @round(rt.avg_tok_per_sec) });
        if (cacheHitRate(rt.input_tokens, rt.cache_read_tokens, rt.cache_write_tokens)) |hit| {
            sub = try f.fmt("{s} · {s} {d:.0}%", .{ sub, s.local("Hit", "命中"), @round(hit) });
        }
        try c.label(rect(tx, rr.y + 24, tw, 15), sub, 10.5, pal.text_subtle, false);

        try c.labelStyled(rect(rr.right() - right_w, rr.y + 6, right_w, 17), main_val, .{ .px = 12, .mono = true, .weight = .semibold, .align_x = .right, .color = pal.text });
        try c.labelStyled(rect(rr.right() - right_w, rr.y + 24, right_w, 15), pct_lbl, .{ .px = 10.5, .mono = true, .align_x = .right, .color = pal.text_subtle });
        y += row_h + 2;
    }
}

// ============================================================================
// Project activity and top models
// ============================================================================

const ProjectRow = struct {
    id: m.Str,
    name: m.Str,
    branch: m.Str,
    threads: i64,
    turns: i64,
    tokens: i64,

    fn score(self: ProjectRow) f64 {
        if (self.tokens > 0) return @floatFromInt(self.tokens);
        return @floatFromInt(@max(0, self.turns) * 100 + @max(0, self.threads));
    }

    fn higher(_: void, a: ProjectRow, b: ProjectRow) bool {
        if (a.tokens != b.tokens) return a.tokens > b.tokens;
        if (a.turns != b.turns) return a.turns > b.turns;
        return a.threads > b.threads;
    }
};

fn buildProjectRows(f: *m.Frame, stats: m.protocol.UsageStats) ![]const ProjectRow {
    const s = f.s;
    const by_proj = stats.by_project orelse &.{};
    var rows: std.ArrayList(ProjectRow) = .empty;
    if (s.data.projects.len > 0) {
        for (s.data.projects) |proj| {
            var ps = m.protocol.ProjectUsageStat{};
            for (by_proj) |item| {
                if (m.equal(item.project_id, proj.ID)) {
                    ps = item;
                    break;
                }
            }
            try rows.append(f.c.temp(), .{
                .id = proj.ID,
                .name = m.fallback(proj.Name, m.fallback(proj.Path, proj.ID)),
                .branch = proj.Branch,
                .threads = ps.threads,
                .turns = ps.turns,
                .tokens = ps.total_tokens,
            });
        }
        // Include any usage stat project not present in s.data.projects
        for (by_proj) |item| {
            for (rows.items) |existing| {
                if (m.equal(existing.id, item.project_id)) break;
            } else try rows.append(f.c.temp(), .{
                .id = item.project_id,
                .name = m.fallback(item.project_id, "—"),
                .branch = "",
                .threads = item.threads,
                .turns = item.turns,
                .tokens = item.total_tokens,
            });
        }
    } else {
        for (by_proj) |item| {
            try rows.append(f.c.temp(), .{
                .id = item.project_id,
                .name = projectName(s, item.project_id),
                .branch = "",
                .threads = item.threads,
                .turns = item.turns,
                .tokens = item.total_tokens,
            });
        }
    }
    std.mem.sort(ProjectRow, rows.items, {}, ProjectRow.higher);
    return rows.items;
}

fn paintProjectActivityCard(f: *m.Frame, card_r: w.Rect, rows: []const ProjectRow, limit: usize) !void {
    const c = f.c;
    const s = f.s;
    const pal = c.palette;
    try l.glassCardRadius(c, card_r, 14);
    const body = card_r.inset(.symmetric(16, 15));

    // Header
    try c.labelWeight(rect(body.x, body.y, body.w - 40, 20), s.local("Project activity", "项目活跃度"), 13.5, w.numericWeight(650), pal.text, false);
    try c.labelStyled(rect(body.right() - 40, body.y, 40, 20), try f.fmt("{d}", .{rows.len}), .{ .px = 11, .mono = true, .align_x = .right, .color = pal.text_subtle });

    var max_score: f64 = 0;
    for (rows) |row| max_score = @max(max_score, row.score());

    var y = body.y + 30;
    for (rows[0..limit], 0..) |item, i| {
        const rr = rect(body.x, y, body.w, 48);
        if (i + 1 < limit) try c.divider(rect(rr.x, rr.bottom() - 1, rr.w, 1));

        // 24x24 Monogram avatar
        var init_buf: [2]u8 = undefined;
        const initials = projectInitials(item.name, &init_buf);
        const hue = projectHue(pal, item.name);
        const av = rect(rr.x + 2, rr.y + (rr.h - 24) / 2, 24, 24);
        try c.border(av, 7, alpha(hue, if (pal.dark) 0.22 else 0.14), alpha(hue, 0.26), 1 / c.scale);
        try c.labelWeight(av, initials, 10, .bold, hue, true);

        // Right-aligned metrics
        const right_w: f32 = 118;
        const top_val = if (item.tokens > 0)
            try f.fmt("{s} tok", .{try tokenCount(f, item.tokens)})
        else
            try f.fmt("{d} {s}", .{ item.threads, s.local("sessions", "会话") });
        const sub_val = try f.fmt("{d} {s} · {d} {s}", .{ item.turns, s.local("turns", "回合"), item.threads, s.local("sessions", "会话") });
        const has_sub = item.tokens > 0 or item.turns > 0;
        try c.labelStyled(rect(rr.right() - right_w, if (has_sub) rr.y + 7 else rr.y + 15, right_w, 17), top_val, .{ .px = 12, .mono = true, .weight = .semibold, .align_x = .right, .color = pal.text });
        if (has_sub) {
            try c.labelStyled(rect(rr.right() - right_w, rr.y + 25, right_w, 15), sub_val, .{ .px = 10.5, .mono = true, .align_x = .right, .color = pal.text_subtle });
        }

        // Middle: project name + branch/folder pill + proportional fuel bar
        const mx = av.right() + 10;
        const mw = @max(40, rr.right() - right_w - mx - 10);
        const name_w = @min(mw * 0.56, try textWidth(c, item.name, 12.5, w.numericWeight(580)) + 2);
        try c.labelWeight(rect(mx, rr.y + 7, name_w, 18), item.name, 12.5, w.numericWeight(580), pal.text, false);

        const is_branch = item.branch.len > 0;
        const chip_lbl = if (is_branch) item.branch else s.local("Local folder", "本地文件夹");
        const chip_max_w = @max(0, mw - name_w - 8);
        if (chip_max_w >= 46) {
            const chip_w = @min(chip_max_w, try textWidth(c, chip_lbl, 10, .medium) + 24);
            const chip_r = rect(mx + name_w + 6, rr.y + 7, chip_w, 18);
            try c.border(chip_r, 9, l.glassTint(pal, 0.50, 0.36), pal.border_subtle, 1 / c.scale);
            try c.icon(if (is_branch) .git_branch else .folder, rect(chip_r.x + 6, chip_r.y + 4, 10, 10), pal.icon_muted);
            try c.label(rect(chip_r.x + 18, chip_r.y, chip_r.w - 22, chip_r.h), chip_lbl, 10, pal.text_muted, false);
        }

        const sc = item.score();
        if (max_score > 0 and sc > 0) {
            const pct: f32 = @floatCast(std.math.clamp(sc * 100.0 / max_score, 0, 100));
            try progress(c, rect(mx, rr.y + 32, mw, 3.5), pct, pal.accent);
        }
        y += 50;
    }
}

fn paintTopModelsCard(f: *m.Frame, card_r: w.Rect, models: []const m.protocol.ModelUsageStat, limit: usize) !void {
    const c = f.c;
    const s = f.s;
    const pal = c.palette;
    try l.glassCardRadius(c, card_r, 14);
    const body = card_r.inset(.symmetric(16, 15));

    try c.labelWeight(rect(body.x, body.y, body.w - 40, 20), s.local("Top models", "常用模型"), 13.5, w.numericWeight(650), pal.text, false);
    try c.labelStyled(rect(body.right() - 40, body.y, 40, 20), try f.fmt("{d}", .{models.len}), .{ .px = 11, .mono = true, .align_x = .right, .color = pal.text_subtle });

    var y = body.y + 30;
    for (models[0..limit], 0..) |item, i| {
        const rr = rect(body.x, y, body.w, 48);
        if (i + 1 < limit) try c.divider(rect(rr.x, rr.bottom() - 1, rr.w, 1));

        try c.modelBrand(quotaProviderKey(item.runtime), item.model, rect(rr.x + 2, rr.y + (rr.h - 16) / 2, 16, 16), null);

        const right_w: f32 = 86;
        const val_txt = if (item.total_tokens > 0) try tokenCount(f, item.total_tokens) else try f.fmt("{d} {s}", .{ item.turns, s.local("turns", "回合") });
        try c.labelStyled(rect(rr.right() - right_w, rr.y + 7, right_w, 17), val_txt, .{ .px = 12, .mono = true, .weight = .semibold, .align_x = .right, .color = pal.text });
        if (item.total_tokens > 0) {
            try c.labelStyled(rect(rr.right() - right_w, rr.y + 25, right_w, 15), try f.fmt("{d} {s}", .{ item.turns, s.local("turns", "回合") }), .{ .px = 10.5, .mono = true, .align_x = .right, .color = pal.text_subtle });
        }

        const mx = rr.x + 26;
        const mw = @max(40, rr.right() - right_w - mx - 8);
        try c.labelWeight(rect(mx, rr.y + 7, mw, 17), m.fallback(item.model, "—"), 12.5, w.numericWeight(580), pal.text, false);

        var sub = runtimeDisplayName(item.runtime);
        if (item.avg_tok_per_sec > 0) sub = try f.fmt("{s} · {d:.0} tok/s", .{ sub, @round(item.avg_tok_per_sec) });
        if (cacheHitRate(item.input_tokens, item.cache_read_tokens, item.cache_write_tokens)) |hit| {
            sub = try f.fmt("{s} · {s} {d:.0}%", .{ sub, s.local("Hit", "命中"), @round(hit) });
        }
        try c.label(rect(mx, rr.y + 25, mw, 15), sub, 10.5, pal.text_subtle, false);
        y += 50;
    }
}

fn resetLabel(f: *m.Frame, stamp: i64) !m.Str {
    const seconds = normalizeUnixSec(stamp);
    if (seconds <= 0 or seconds > 253402300799) return "";
    const now = nowSeconds();
    if (seconds <= now) return f.s.local("Reset due", "待重置");
    const minutes = @divTrunc(seconds - now + 59, 60);
    const prefix = f.s.local("Resets in", "距重置");
    if (minutes < 60) return f.fmt("{s} {d}m", .{ prefix, minutes });
    if (minutes < 1440) return f.fmt("{s} {d}h {d}m", .{ prefix, @divTrunc(minutes, 60), @rem(minutes, 60) });
    return f.fmt("{s} {d}d {d}h", .{ prefix, @divTrunc(minutes, 1440), @rem(@divTrunc(minutes, 60), 24) });
}

const Bucket = m.protocol.QuotaBucket;
const Provider = m.protocol.ProviderQuotaInfo;

fn remaining(bucket: Bucket) f32 {
    return @floatCast(std.math.clamp(100 - bucket.used_percent, 0, 100));
}

fn quotaInk(pal: ui.theme.Palette, pct: f32) w.Color {
    return if (pct >= 50) pal.success else if (pct >= 20) pal.warning else pal.danger;
}

fn percent(f: *m.Frame, pct: f32) !m.Str {
    return f.fmt("{d}%", .{@as(u8, @intFromFloat(@round(pct)))});
}

fn shortTag(f: *m.Frame, b: Bucket) !m.Str {
    const label = std.mem.trim(u8, b.label, " \t\r\n");
    const mins = b.window_minutes;
    if (mins == 300 or std.ascii.eqlIgnoreCase(label, "5h window") or std.ascii.eqlIgnoreCase(label, "rolling")) return "5h";
    if (mins >= 40320 or std.ascii.findIgnoreCase(label, "month") != null) return "30d";
    if (mins == 10080 or std.ascii.findIgnoreCase(label, "week") != null) return "7d";
    if (mins == 1440 or m.equal(label, "1d") or std.ascii.findIgnoreCase(label, "daily") != null) return "24h";
    if (label.len > 0) return label;
    if (mins <= 0) return m.fallback(b.id, "—");
    if (@mod(mins, 60) == 0) return f.fmt("{d}h", .{@divTrunc(mins, 60)});
    return f.fmt("{d}m", .{mins});
}

fn windowLabel(f: *m.Frame, b: Bucket) !m.Str {
    const tag = try shortTag(f, b);
    for ([_]m.Str{ "5h", "7d", "30d", "24h" }, [_]m.Str{ "5h 窗口", "周额度", "月额度", "日额度" }) |en, zh| {
        if (m.equal(tag, en)) return f.s.local(en, zh);
    }
    return tag;
}

fn groupLabel(s: *const m.SettingsState, group: m.Str) m.Str {
    for ([_]m.Str{ "Gemini Models", "Claude Models", "Claude + GPT Models" }, [_]m.Str{ "Gemini 模型", "Claude 模型", "Claude + GPT 模型" }) |en, zh| {
        if (std.ascii.eqlIgnoreCase(group, en)) return s.local(group, zh);
    }
    return group;
}

// Convert each instant with the host time zone. Calendar offsets below count civil
// dates, so a 23- or 25-hour day still occupies exactly one cell.
const LocalTime = extern struct {
    second: c_int,
    minute: c_int,
    hour: c_int,
    day: c_int,
    month: c_int,
    year: c_int,
    weekday: c_int,
    yearday: c_int,
    dst: c_int,
    offset: c_long,
    zone: ?[*:0]const u8,

    extern "c" fn _localtime64_s(out: *LocalTime, stamp: *const i64) c_int;
    extern "c" fn localtime_r(stamp: *const std.c.time_t, out: *LocalTime) ?*LocalTime;

    fn from(stamp: i64) ?LocalTime {
        if (stamp <= 0 or stamp > 253402300799) return null;
        var result: LocalTime = std.mem.zeroes(LocalTime);
        if (@import("builtin").os.tag == .windows) {
            if (_localtime64_s(&result, &stamp) != 0) return null;
        } else {
            const raw = std.math.cast(std.c.time_t, stamp) orelse return null;
            _ = localtime_r(&raw, &result) orelse return null;
        }
        return result;
    }

    fn ordinal(t: LocalTime) i32 {
        const previous_year = t.year + 1899;
        return 365 * previous_year + @divFloor(previous_year, 4) - @divFloor(previous_year, 100) + @divFloor(previous_year, 400) + t.yearday;
    }

    fn clock(t: LocalTime, f: *m.Frame) !m.Str {
        return f.fmt("{d:0>2}:{d:0>2}", .{ @as(u8, @intCast(t.hour)), @as(u8, @intCast(t.minute)) });
    }

    fn milestone(t: LocalTime, f: *m.Frame, today: LocalTime) !m.Str {
        const day = t.ordinal() - today.ordinal();
        const label = switch (day) {
            0 => f.s.local("Today", "今天"),
            1 => f.s.local("Tomorrow", "明天"),
            2...6 => weekdayName(f.s, @intCast(t.weekday)),
            else => try f.fmt("{d:0>2}/{d:0>2}", .{ @as(u8, @intCast(t.month + 1)), @as(u8, @intCast(t.day)) }),
        };
        return f.fmt("{s} {s}", .{ label, try t.clock(f) });
    }

    fn compactMilestone(t: LocalTime, f: *m.Frame, today: LocalTime) !m.Str {
        const day = t.ordinal() - today.ordinal();
        const label = switch (day) {
            0 => f.s.local("Today", "今天"),
            1 => f.s.local("Tomorrow", "明天"),
            2...6 => weekdayName(f.s, @intCast(t.weekday)),
            else => return f.fmt("{d:0>2}/{d:0>2}", .{ @as(u8, @intCast(t.month + 1)), @as(u8, @intCast(t.day)) }),
        };
        return f.fmt("{s} {s}", .{ label, try t.clock(f) });
    }

    fn dateAt(t: LocalTime, f: *m.Frame, offset: usize) !m.Str {
        var date = std.time.epoch.YearAndDay{ .year = @intCast(t.year + 1900), .day = @intCast(t.yearday + @as(i32, @intCast(offset))) };
        const year_len = std.time.epoch.getDaysInYear(date.year);
        if (date.day >= year_len) {
            date.year += 1;
            date.day -= year_len;
        }
        const md = date.calculateMonthDay();
        return f.fmt("{d:0>2}/{d:0>2}", .{ md.month.numeric(), md.day_index + 1 });
    }
};

fn weekdayName(s: *const m.SettingsState, weekday: usize) m.Str {
    const en = [_]m.Str{ "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" };
    const zh = [_]m.Str{ "周日", "周一", "周二", "周三", "周四", "周五", "周六" };
    return s.local(en[weekday], zh[weekday]);
}

fn countdown(f: *m.Frame, stamp: i64, now: i64) !m.Str {
    if (stamp <= now) return f.s.local("Due", "待重置");
    const mins = @max(1, @divTrunc(stamp - now, 60));
    const hours = @divTrunc(mins, 60);
    if (hours >= 24) return f.fmt("{d}d {d}h", .{ @divTrunc(hours, 24), @mod(hours, 24) });
    if (hours > 0) return f.fmt("{d}h {d}m", .{ hours, @mod(mins, 60) });
    return f.fmt("{d}m", .{mins});
}

fn textWidth(c: *w.UiContext, label: m.Str, px: f32, weight: w.FontWeight) !f32 {
    const size = try c.text.measure(label, .{ .px = px * c.scale, .weight = weight }, 0);
    return @ceil(size.width / c.scale);
}

fn monoWidth(c: *w.UiContext, label: m.Str, px: f32, weight: w.FontWeight) !f32 {
    const size = try c.text.measure(label, .{ .px = px * c.scale, .weight = weight, .mono = true }, 0);
    return @ceil(size.width / c.scale);
}

fn progress(c: *w.UiContext, r: w.Rect, pct: f32, color: w.Color) !void {
    try c.box(r, r.h / 2, alpha(c.palette.text_subtle, 0.16));
    if (pct > 0) try c.box(rect(r.x, r.y, r.w * pct / 100, r.h), r.h / 2, color);
}

const Pill = struct {
    label: m.Str,
    tint: ?w.Color = null,
    selected: bool = false,
    brand: ?m.Str = null,
    dot: bool = false,
    key: ?u64 = null,
    enabled: bool = true,
    px: f32 = 10.5,

    fn width(v: Pill, c: *w.UiContext) !f32 {
        return 16 + try textWidth(c, v.label, v.px, .medium) + @as(f32, if (v.brand != null) 17 else 0) + @as(f32, if (v.dot) 8 else 0);
    }

    fn paint(v: Pill, c: *w.UiContext, r: w.Rect) !bool {
        if (r.intersect(c.layer.clip).isEmpty()) return false;
        const hit = if (v.key) |key| try c.control(key, r, v.enabled) else w.Interaction{};
        const fg = if (v.key != null) ui.glass.buttonInk(c.palette, .glass, !v.enabled) else v.tint orelse c.palette.text_muted;
        if (v.key) |key| {
            const ht = try c.tweenInteractive(w.childId(key, 777), if (v.enabled and hit.hovered and c.pressed == null) 1.0 else 0.0, 0.13, .disclosureOpen);
            try ui.glass.paintLiquidButtonEx(c, r, r.h / 2, if (v.selected) .accent_subtle else .glass, hit.hovered, hit.pressed, hit.focused, !v.enabled, ht, 0, 0, .{});
        } else {
            const bg = if (v.tint != null) alpha(fg, 0.10) else l.glassTint(c.palette, 0.44, 0.34);
            const edge = if (v.tint != null) alpha(fg, 0.24) else c.palette.border_subtle;
            try c.border(r, r.h / 2, bg, edge, 1 / c.scale);
        }
        var label_r = r.inset(.symmetric(5, 0));
        if (v.dot) {
            try c.box(rect(label_r.x + 2, r.y + (r.h - 4.5) / 2, 4.5, 4.5), 2.25, fg);
            label_r = label_r.inset(.{ .left = 8 });
        }
        if (v.brand) |key| {
            try c.runtimeBrand(key, rect(label_r.x + 3, r.y + (r.h - 13) / 2, 13, 13), null);
            label_r = label_r.inset(.{ .left = 18 });
        }
        try c.labelWeight(label_r, v.label, v.px, .medium, fg, true);
        return hit.clicked;
    }
};

fn providerName(provider: Provider) m.Str {
    return m.fallback(provider.provider_name, m.fallback(provider.provider_id, "—"));
}

fn brandKey(provider: Provider) m.Str {
    return quotaProviderKey(m.fallback(provider.provider_id, provider.provider_name));
}

fn isCodex(card: CockpitCard) bool {
    return card.builtin and m.equal(card.provider.provider_id, "codex");
}

fn cardBuckets(card: CockpitCard) []const Bucket {
    const q = card.provider.quota orelse return &.{};
    return q.buckets orelse &.{};
}

const glass_seg_height = w.ControlMetrics.regular;
const glass_seg_pad = w.ControlMetrics.segmentInset(glass_seg_height);
const glass_seg_gap = w.ControlMetrics.segment_gap;

const GlassChoice = struct {
    label: m.Str,
    icon: ?w.IconId = null,
    brand: ?m.Str = null,
    item_id: ?u64 = null,
};

fn choiceNaturalWidth(c: *w.UiContext, choice: GlassChoice) !f32 {
    const has_media = choice.icon != null or choice.brand != null;
    return 20 + @as(f32, if (has_media) 18 else 0) + try textWidth(c, choice.label, 12, w.numericWeight(540));
}

fn segmentChoicesWidth(c: *w.UiContext, choices: []const GlassChoice) !f32 {
    if (choices.len == 0) return 0;
    var width: f32 = 2 * glass_seg_pad + glass_seg_gap * l.num(choices.len - 1);
    for (choices) |ch| width += try choiceNaturalWidth(c, ch);
    return width;
}

fn segmentWidth(c: *w.UiContext, options: []const m.Str) !f32 {
    if (options.len == 0) return 0;
    var width: f32 = 2 * glass_seg_pad + glass_seg_gap * l.num(options.len - 1);
    for (options) |label| width += 20 + try textWidth(c, label, 12, w.numericWeight(540));
    return width;
}

fn segmentIconsWidth(c: *w.UiContext, options: []const m.Str, icons: []const ?w.IconId) !f32 {
    if (options.len == 0) return 0;
    var width: f32 = 2 * glass_seg_pad + glass_seg_gap * l.num(options.len - 1);
    for (options, 0..) |label, i| {
        const has_icon = i < icons.len and icons[i] != null;
        width += 20 + @as(f32, if (has_icon) 18 else 0) + try textWidth(c, label, 12, w.numericWeight(540));
    }
    return width;
}

fn segment(c: *w.UiContext, key: u64, r: w.Rect, options: []const m.Str, value: usize) !usize {
    return segmentWithIcons(c, key, r, options, &.{}, value);
}

fn segmentWithIcons(c: *w.UiContext, key: u64, r: w.Rect, options: []const m.Str, icons: []const ?w.IconId, value: usize) !usize {
    const choices = try c.temp().alloc(GlassChoice, options.len);
    for (options, 0..) |label, i| {
        choices[i] = .{ .label = label, .icon = if (i < icons.len) icons[i] else null };
    }
    return segmentChoices(c, key, r, choices, value);
}

fn segmentChoices(c: *w.UiContext, key: u64, r: w.Rect, choices: []const GlassChoice, value: usize) !usize {
    if (choices.len == 0 or r.intersect(c.layer.clip).isEmpty()) return value;
    const track = rect(r.x, r.y + (r.h - glass_seg_height) / 2, r.w, glass_seg_height);

    const inner = track.inset(.all(glass_seg_pad));
    const total_gap = glass_seg_gap * l.num(choices.len - 1);
    var natural_items: f32 = 0;
    const widths = try c.temp().alloc(f32, choices.len);
    for (choices, widths) |ch, *cw| {
        cw.* = try choiceNaturalWidth(c, ch);
        natural_items += cw.*;
    }
    const avail = @max(1, inner.w - total_gap);
    const shrink = @min(1.0, avail / @max(1, natural_items));
    const extra = @max(0, avail - natural_items) / l.num(choices.len);

    const tiles = try c.temp().alloc(w.Rect, choices.len);
    const hits = try c.temp().alloc(w.Interaction, choices.len);
    var x = inner.x;
    const ids = try c.temp().alloc(u64, choices.len);
    for (choices, widths, 0..) |ch, cw, i| {
        const tile_w = cw * shrink + extra;
        const tile = rect(x, inner.y, tile_w, inner.h);
        tiles[i] = tile;
        ids[i] = ch.item_id orelse w.childId(key, i);
        x = tile.right() + glass_seg_gap;
    }
    const page_tabs = key == id("usage.filter") or key == id("usage.view");
    const choice = try ui.liquid.choose(c, key, tiles, value, .{ .bar = true, .snap_on_change = page_tabs, .ids = ids, .hits = hits });
    if (page_tabs and choice.changed) c.instant_transition = true;
    const selected = choice.index;
    if (choice.changed) c.requestFrame();
    try choice.paintTrack(c, track, track.h / 2);
    try choice.lens.paint(c, choice.lens.bounds, inner.h / 2, 1);

    const pal = c.palette;
    const hov_bg = pal.surface_hover;
    for (choices, tiles, hits, 0..) |ch, tile, hit, i| {
        const active = i == selected;
        if (!active and hit.hovered and c.pressed == null) {
            try c.box(tile, tile.h / 2, hov_bg);
        }
        if (hit.focused and c.focus_visible) {
            try c.border(tile, tile.h / 2, @splat(0), pal.focus, 1 / c.scale);
        }
        const content_mark = c.scene.items.items.len;
        const content_clip = c.scene.clips.items.len;
        const fg = if (active or hit.hovered) pal.text else pal.text_muted;
        const weight = if (active) w.numericWeight(600) else w.numericWeight(540);
        if (ch.brand != null or ch.icon != null) {
            const tw = try textWidth(c, ch.label, 12, weight);
            const media: f32 = 13;
            const mgap: f32 = 5;
            const content_w = media + mgap + tw;
            const start_x = tile.x + @max(6, (tile.w - content_w) / 2);
            const media_r = rect(start_x, tile.y + (tile.h - media) / 2, media, media);
            if (ch.brand) |bk| {
                try c.runtimeBrand(bk, media_r, if (active) pal.text else null);
            } else if (ch.icon) |ic| {
                try c.icon(ic, media_r, if (active) pal.text else pal.icon_muted);
            }
            try c.labelWeight(rect(start_x + media + mgap, tile.y, @max(0, tile.right() - (start_x + media + mgap) - 4), tile.h), ch.label, 12, weight, fg, false);
        } else {
            try c.labelWeight(tile, ch.label, 12, weight, fg, true);
        }
        choice.lens.magnify(c, tile, content_mark, content_clip);
    }
    return selected;
}

fn cockpitHeader(p: *Pane, cards: []const CockpitCard) !void {
    const c = p.f.c;
    const s = p.f.s;
    const pal = c.palette;
    const title = s.local("Quota overview", "配额概览");
    const categories = [_]m.Str{ s.local("All", "全部"), s.local("Subscriptions", "订阅 Agent"), s.local("Model providers", "模型供应商") };
    const modes = [_]m.Str{ s.local("Dashboard", "仪表盘"), s.local("Compact", "紧凑") };
    const mode_icons = [_]?w.IconId{ .gauge, .align_left };
    const cat_w = @min(p.body.w, try segmentWidth(c, &categories));
    const mode_w = @min(p.body.w, try segmentIconsWidth(c, &modes, &mode_icons));
    const count_lbl = try p.f.fmt("{d}", .{cards.len});
    var low: usize = 0;
    for (cards) |card| {
        for (cardBuckets(card)) |b| if (remaining(b) < 25) {
            low += 1;
            break;
        };
    }
    const low_lbl = if (low > 0) try p.f.fmt("{d}{s}", .{ low, s.local(" low", " 项偏低") }) else "";
    const name_w = try textWidth(c, title, 14.5, w.numericWeight(640));
    const count_w = @max(24, try monoWidth(c, count_lbl, 10.5, w.numericWeight(540)) + 16);
    const low_w = if (low > 0) 16 + 5.5 + 5 + try textWidth(c, low_lbl, 10.5, w.numericWeight(580)) else 0;
    const controls_w = cat_w + mode_w + 8;
    const separate = name_w + 8 + count_w + (if (low > 0) low_w + 8 else 0) + controls_w + 16 > p.body.w;
    var row = p.spacedRow(glass_seg_height, if (separate) 6 else 10);
    try c.labelWeight(rect(row.x, row.y, name_w, row.h), title, 14.5, w.numericWeight(640), pal.text, false);
    const count_r = rect(row.x + name_w + 8, row.y + (row.h - 21) / 2, count_w, 21);
    try c.border(count_r, 10.5, l.glassTint(pal, 0.44, 0.34), pal.border_subtle, 1 / c.scale);
    try c.labelStyled(count_r, count_lbl, .{ .px = 10.5, .mono = true, .weight = w.numericWeight(540), .align_x = .center, .color = pal.text_muted });
    if (low > 0) {
        const warn_r = rect(count_r.right() + 8, count_r.y, low_w, 21);
        try c.border(warn_r, 10.5, pal.warning_surface, alpha(pal.warning, 0.28), 1 / c.scale);
        try c.box(rect(warn_r.x + 8, warn_r.y + (warn_r.h - 5.5) / 2, 5.5, 5.5), 2.75, pal.warning);
        try c.labelWeight(rect(warn_r.x + 18.5, warn_r.y, warn_r.w - 24, warn_r.h), low_lbl, 10.5, w.numericWeight(580), pal.warning, false);
    }
    if (separate) row = p.spacedRow(glass_seg_height, 10);
    const wrap = controls_w > row.w;
    const x = if (separate) row.x else row.right() - controls_w;
    s.usage_filter = try segment(c, id("usage.filter"), rect(x, row.y, cat_w, glass_seg_height), &categories, s.usage_filter);
    if (wrap) row = p.spacedRow(glass_seg_height, 10);
    s.usage_compact = (try segmentWithIcons(c, id("usage.view"), rect(if (wrap) row.x else x + cat_w + 8, row.y, mode_w, glass_seg_height), &modes, &mode_icons, @intFromBool(s.usage_compact))) == 1;
}

const Group = struct {
    name: m.Str,
    dials: [3]Bucket = undefined,
    count: usize = 0,
    minimum: f32 = 100,
};

fn bucketGroups(c: *w.UiContext, buckets: []const Bucket) ![]const Group {
    var groups: std.ArrayList(Group) = .empty;
    for (buckets) |b| {
        const name = std.mem.trim(u8, b.group, " \t\r\n");
        const group = for (groups.items) |*existing| {
            if (m.equal(existing.name, name)) break existing;
        } else blk: {
            try groups.append(c.temp(), .{ .name = name });
            break :blk &groups.items[groups.items.len - 1];
        };
        if (group.count < group.dials.len) {
            group.dials[group.count] = b;
            group.count += 1;
        }
        group.minimum = @min(group.minimum, remaining(b));
    }
    return groups.items;
}

fn quotaStatus(s: *const m.SettingsState, p: ui.theme.Palette, provider: Provider, minimum: ?f32) Pill {
    if (provider.@"error".len > 0) return .{ .label = s.local("Error", "错误"), .tint = p.danger };
    if (provider.quota != null and provider.quota.?.note.len > 0) return .{ .label = s.local("Last fetched quota", "上次拉取配额"), .tint = p.warning };
    const pct = minimum orelse {
        if (provider.quota) |q| {
            if (q.unlimited) return .{ .label = s.local("Unlimited", "无限制"), .tint = p.success };
        }
        if (balanceValue(provider).len > 0) {
            if (m.equal(provider.balance_status, "empty")) return .{ .label = s.local("Depleted", "已耗尽"), .tint = p.danger };
            if (m.equal(provider.balance_status, "low")) return .{ .label = s.local("Low balance", "余额偏低"), .tint = p.warning };
            if (m.equal(provider.balance_status, "ok")) return .{ .label = s.local("Available", "可用"), .tint = p.success };
            return .{ .label = s.local("Balance", "余额"), .tint = p.text_muted };
        }
        return .{ .label = s.local("No data", "暂无数据"), .tint = p.text_subtle };
    };
    if (pct <= 1) return .{ .label = s.local("Depleted", "已耗尽"), .tint = p.danger };
    if (pct <= 30) return .{ .label = s.local("Running low", "偏紧"), .tint = p.warning };
    if (pct <= 60) return .{ .label = s.local("Steady", "平稳"), .tint = p.accent };
    return .{ .label = s.local("Healthy", "充裕"), .tint = p.success };
}

fn providerHeader(f: *m.Frame, r: w.Rect, card: CockpitCard, minimum: ?f32) !void {
    const c = f.c;
    const pal = c.palette;
    const provider = card.provider;
    const status = quotaStatus(f.s, pal, provider, minimum);
    const sw = try status.width(c);
    _ = try status.paint(c, rect(r.right() - sw, r.y + (r.h - 20) / 2, sw, 20));
    const bkey = brandKey(provider);
    if (card.builtin) {
        try c.agentTile(bkey, rect(r.x, r.y + (r.h - 22) / 2, 22, 22), false);
    } else {
        try c.border(rect(r.x, r.y + (r.h - 22) / 2, 22, 22), 6, l.glassTint(pal, 0.62, 0.44), pal.border_subtle, 1 / c.scale);
        try c.runtimeBrand(bkey, rect(r.x + 4, r.y + (r.h - 14) / 2, 14, 14), null);
    }
    const name = providerName(provider);
    const plan = provider.plan;
    const repeated = plan.len > 0 and std.ascii.endsWithIgnoreCase(name, plan) and (name.len == plan.len or name[name.len - plan.len - 1] == ' ');
    const sub = if (repeated) card.email else m.fallback(plan, card.email);
    const text = rect(r.x + 30, r.y, @max(0, r.w - 30 - sw - 8), r.h);
    const nw = @min(text.w, try textWidth(c, name, 13.5, w.numericWeight(650)) + 1);
    try c.labelWeight(rect(text.x, text.y, nw, text.h), name, 13.5, w.numericWeight(650), pal.text, false);
    if (sub.len > 0 and text.w > nw + 10) {
        try c.label(text.inset(.{ .left = nw + 6 }), sub, 11, pal.text_subtle, false);
    }
}

fn drawDial(f: *m.Frame, key: u64, slot: w.Rect, b: Bucket, now: i64, today: LocalTime) !void {
    const c = f.c;
    const pal = c.palette;
    const stamp = normalizeUnixSec(b.resets_at);
    const local_opt = LocalTime.from(stamp);
    const beside = slot.w >= 218 and local_opt != null;
    const cap_h: f32 = if (beside or local_opt == null) 0 else 31;
    const size = @min(slot.w - 4, slot.h - cap_h, if (beside) @as(f32, 90) else 80);
    const stroke = std.math.clamp(size * 0.074, 5, 7);
    const pct_px = std.math.clamp(size * 0.205, 13, 19);
    const offset: f32 = if (beside) 126 else 0;
    const dial = rect(slot.x + (slot.w - size - offset) / 2, slot.y + (slot.h - size - cap_h) / 2, size, size);

    const target = remaining(b);
    const mem = try c.memory(key);
    var gauge_starting = false;
    if (mem.tween == null) {
        mem.tween = .init(target, target, 0, .disclosureOpen);
    } else if (mem.tween.?.to != target) {
        mem.tween.?.retarget(target, 0.28, .disclosureOpen);
        gauge_starting = true;
    }
    const tw = &mem.tween.?;
    const gauge_dt: f64 = if (gauge_starting) @min(c.dt, 1.0 / 60.0) else c.dt;
    if (c.scheduler.reduce_motion or c.instant_transition) tw.snap() else if (!c.paused() and tw.step(gauge_dt)) c.animate();
    const pct: f32 = @floatCast(tw.value);
    const ink = quotaInk(pal, pct);
    const arc_fg: w.Color = if (pct <= 0.4) @splat(0) else ink;
    try ui.kubai_motion.paintArcGauge(c, dial, stroke, pct, arc_fg, alpha(pal.text_subtle, if (pal.dark) 0.22 else 0.14));

    const cy = dial.y + size / 2;
    try c.labelStyled(rect(dial.x + 4, cy - pct_px, size - 8, pct_px + 6), try percent(f, pct), .{
        .px = pct_px,
        .weight = .bold,
        .tnum = true,
        .align_x = .center,
        .color = pal.text,
    });
    try c.label(rect(dial.x + 7, cy + 5, size - 14, 14), try windowLabel(f, b), if (size < 76) 9.5 else 10.5, pal.text_muted, true);

    if (local_opt) |t| {
        const eta = try countdown(f, stamp, now);
        if (beside) {
            const x = dial.right() + 18;
            const width = slot.right() - x;
            try c.label(rect(x, cy - 32, width, 16), f.s.local("Resets in", "距重置"), 11, pal.text_muted, false);
            try c.labelStyled(rect(x, cy - 14, width, 26), eta, .{ .px = 17, .weight = .semibold, .tnum = true, .color = pal.text });
            try c.labelStyled(rect(x, cy + 14, width, 17), try t.milestone(f, today), .{ .px = 11, .tnum = true, .color = pal.text_muted });
        } else {
            const date = try t.compactMilestone(f, today);
            try c.labelStyled(rect(slot.x, dial.bottom(), slot.w, 16), date, .{ .px = 10.5, .weight = .medium, .tnum = true, .align_x = .center, .color = pal.text_muted });
            try c.labelStyled(rect(slot.x, dial.bottom() + 16, slot.w, 14), eta, .{ .px = 10.5, .tnum = true, .align_x = .center, .color = pal.text_subtle });
        }
    }
}

fn balanceLabel(f: *m.Frame, card: CockpitCard) !m.Str {
    const q = card.provider.quota orelse m.protocol.QuotaInfo{};
    if (card.provider.balance.len > 0) return card.provider.balance;
    if (q.credits.len == 0) return q.note;
    if (std.mem.startsWith(u8, q.credits, "$") or std.mem.startsWith(u8, q.credits, "¥") or std.mem.startsWith(u8, q.credits, "€") or std.mem.startsWith(u8, q.credits, "£")) return q.credits;
    return f.fmt("{s} {s}", .{ q.credits, f.s.local("credits", "积分余额") });
}

fn creditFooter(f: *m.Frame, r: w.Rect, card: CockpitCard, show_balance: bool) !void {
    const c = f.c;
    const s = f.s;
    const balance = Pill{ .label = if (show_balance) try balanceLabel(f, card) else "" };
    const credits = if (card.provider.quota) |q| q.reset_credits else 0;
    const action = Pill{ .label = if (s.language() == .en) try f.fmt("{d} resets", .{credits}) else try f.fmt("可用 {d} 次", .{credits}), .key = id("usage.reset"), .enabled = !s.data.codex_reset_busy };
    const aw = if (isCodex(card) and credits > 0) @min(r.w, try action.width(c)) else 0;
    const gap: f32 = if (aw > 0 and balance.label.len > 0) 6 else 0;
    const bw = if (balance.label.len > 0) @min(@max(0, r.w - aw - gap), try balance.width(c)) else 0;
    const x = r.x + (r.w - bw - aw - gap) / 2;
    if (bw > 0) _ = try balance.paint(c, rect(x, r.y, bw, r.h));
    if (aw > 0 and try action.paint(c, rect(x + bw + gap, r.y, aw, r.h))) {
        _ = s.ensureResetNonce();
        s.confirm_reset_open = true;
        c.requestFrame();
    }
}

fn paintGroupSwitcherPill(f: *m.Frame, key: u64, area: w.Rect, name: m.Str, page: usize, total: usize) !bool {
    const c = f.c;
    const pal = c.palette;
    const count_lbl = try f.fmt("{d}/{d}", .{ page + 1, total });
    const label_w = try textWidth(c, name, 10.5, .medium);
    const count_w = try monoWidth(c, count_lbl, 10, .medium) + 3;
    const dots_w: f32 = if (total <= 6) 12 + l.num(total - 1) * 7 else 0;
    const name_w = @min(label_w, @max(0, area.w - dots_w - count_w - 47));
    const pill_w = @min(area.w, 18 + name_w + 7 + dots_w + 7 + count_w + 15);
    const pill_r = l.centered(area, pill_w, 22);
    const hit = try c.control(key, pill_r, true);
    try ui.glass.paintLiquidButton(c, pill_r, 11, .glass, hit.hovered, hit.pressed, hit.focused, false, 0, 0, .{});
    const ink = ui.glass.buttonInk(pal, .glass, false);
    var x = pill_r.x + 9;
    try c.labelWeight(rect(x, pill_r.y, name_w + 2, pill_r.h), name, 10.5, .medium, ink, false);
    x += name_w + 7;
    for (0..if (dots_w > 0) total else 0) |gi| {
        const dw: f32 = if (gi == page) 12 else 4;
        const dc = if (gi == page) ink else alpha(pal.text_subtle, 0.38);
        try c.box(rect(x, pill_r.y + (pill_r.h - 4) / 2, dw, 4), 2, dc);
        x += dw + 3;
    }
    x += 4;
    try c.labelStyled(rect(x, pill_r.y, count_w, pill_r.h), count_lbl, .{ .px = 10, .mono = true, .color = pal.text_subtle });
    try c.icon(.chevron_right, rect(pill_r.right() - 15, pill_r.y + (pill_r.h - 10) / 2, 10, 10), ink);
    return hit.clicked;
}

fn cardDetail(f: *m.Frame, card: CockpitCard) !m.Str {
    const provider = card.provider;
    const q = provider.quota orelse m.protocol.QuotaInfo{};
    const note = if (provider.balance.len > 0 or q.credits.len > 0) q.note else "";
    var detail: m.Str = "";
    for ([_]m.Str{ provider.@"error", provider.balance_sub, note }) |line| {
        if (line.len > 0) detail = if (detail.len == 0) line else try f.fmt("{s} · {s}", .{ detail, line });
    }
    return detail;
}

fn hasCredits(card: CockpitCard) bool {
    const q = card.provider.quota orelse m.protocol.QuotaInfo{};
    return card.provider.balance.len > 0 or q.credits.len > 0 or q.note.len > 0 or (isCodex(card) and q.reset_credits > 0);
}

fn balanceValue(provider: Provider) m.Str {
    if (provider.balance.len > 0) return provider.balance;
    return if (provider.quota) |q| q.credits else "";
}

fn balanceSummary(f: *m.Frame, area: w.Rect, card: CockpitCard, today: LocalTime) !void {
    const c = f.c;
    const pal = c.palette;
    const provider = card.provider;
    const value = balanceValue(provider);
    const unlimited = provider.quota != null and provider.quota.?.unlimited;
    if (value.len == 0) {
        const note = if (provider.quota) |q| q.note else "";
        const caption = if (unlimited) f.s.local("No usage limit", "用量不受限") else m.fallback(note, f.s.local("No quota windows", "暂无配额窗口"));
        try c.labelWeight(area, caption, if (unlimited) 16 else 12, .medium, pal.text_muted, true);
        return;
    }

    const updated = LocalTime.from(normalizeUnixSec(provider.updated_at));
    const label = if (provider.balance.len > 0) f.s.local("Account balance", "账户余额") else f.s.local("Credits", "积分余额");
    const size: f32 = if (area.w >= 240) 26 else 21;
    const cy = area.y + area.h / 2 - @as(f32, if (updated != null) 10 else 0);
    const label_w = try textWidth(c, label, 11.5, .medium) + 20;
    const top = rect(area.x + (area.w - label_w) / 2, cy - 27, label_w, 17);
    try c.icon(.coins, rect(top.x, top.y + 2, 13, 13), pal.text_muted);
    try c.labelWeight(top.inset(.{ .left = 18 }), label, 11.5, .medium, pal.text_muted, false);
    try c.labelStyled(rect(area.x, cy - 7, area.w, 36), value, .{ .px = size, .weight = .bold, .tnum = true, .align_x = .center, .color = pal.text });
    if (updated) |time| {
        const stamp = try f.fmt("{s} {s}", .{ f.s.local("Updated", "更新于"), try time.milestone(f, today) });
        try c.labelStyled(rect(area.x, cy + 34, area.w, 17), stamp, .{ .px = 11, .tnum = true, .align_x = .center, .color = pal.text_muted });
    }
}

const CardView = struct {
    const side_by_side_width = 540;
    index: usize,
    card: CockpitCard,
    groups: []const Group,
    detail: m.Str,

    fn footer(v: CardView) bool {
        if (v.groups.len != 0) return hasCredits(v.card);
        return isCodex(v.card) and v.card.provider.quota != null and v.card.provider.quota.?.reset_credits > 0;
    }

    fn infoHeight(v: CardView) f32 {
        var h: f32 = 26;
        if (v.footer()) h += 28;
        if (v.groups.len > 1) h += 28;
        if (v.detail.len > 0) h += 20;
        return h;
    }

    fn height(v: CardView, width: f32) f32 {
        const content: f32 = if (v.groups.len > 0) 112 else if (balanceValue(v.card.provider).len > 0) 88 else 38;
        // A lone provider or a wide pair can put identity and actions beside the gauges.
        if (width >= side_by_side_width) return 24 + @max(content, v.infoHeight());
        return 24 + v.infoHeight() + 8 + content;
    }

    fn paint(v: CardView, f: *m.Frame, tile: w.Rect, now: i64, today: LocalTime) !void {
        const c = f.c;
        const s = f.s;
        try l.glassCardRadius(c, tile, 14);
        const body = tile.inset(.symmetric(14, 12));
        const key = w.childId(id("usage.group"), v.index);
        const stored = if (v.index < s.usage_group_page.len) s.usage_group_page[v.index] else (try c.memory(key)).index;
        const page = stored % @max(1, v.groups.len);
        const group = if (v.groups.len > 0) v.groups[page] else null;
        const wide = tile.w >= side_by_side_width;
        const info_w = if (wide) std.math.clamp(body.w * 0.40, 206, 390) else body.w;
        const info = rect(body.x, body.y, info_w, body.h);
        const offset = if (wide) @max(0, (info.h - v.infoHeight()) / 2) else 0;
        try providerHeader(f, rect(info.x, info.y + offset, info.w, 26), v.card, if (group) |grp| grp.minimum else null);
        var bottom = info.bottom() - offset;
        if (v.groups.len > 1) {
            const name = m.fallback(groupLabel(s, v.groups[page].name), s.local("General", "通用"));
            if (try paintGroupSwitcherPill(f, key, rect(info.x, bottom - 22, info.w, 22), name, page, v.groups.len)) {
                const next = (page + 1) % v.groups.len;
                if (v.index < s.usage_group_page.len) s.usage_group_page[v.index] = next else (try c.memory(key)).index = next;
                c.requestFrame();
            }
            bottom -= 28;
        }
        if (v.footer()) {
            try creditFooter(f, rect(info.x, bottom - 22, info.w, 22), v.card, group != null);
            bottom -= 28;
        }
        if (v.detail.len > 0) {
            try c.label(rect(info.x, bottom - 17, info.w, 17), v.detail, 11, c.palette.text_muted, true);
            bottom -= 20;
        }
        const content = if (wide) body.inset(.{ .left = info.w + 24 }) else rect(body.x, body.y + 34, body.w, bottom - body.y - 34);
        if (wide) try c.divider(rect(info.right() + 12, info.y + 5, 1 / c.scale, info.h - 10));
        if (group) |grp| {
            for (grp.dials[0..grp.count], 0..) |b, i| {
                const slot = l.column(content, i, grp.count, 6);
                try drawDial(f, w.childId(w.childId(key, page), i + 100), slot, b, now, today);
            }
        } else {
            try balanceSummary(f, content, v.card, today);
        }
    }
};

fn highlightProvider(p: *Pane, card: CockpitCard, tile: w.Rect) !void {
    const s = p.f.s;
    if (s.usage_target == null and s.usage_highlight == null) return;
    const key = display.target(card.provider);
    const c = p.f.c;
    if (s.usage_target == key) {
        s.usage_target = null;
        s.usage_highlight = key;
        s.usage_highlight_until = c.now + 1.5;
        if (tile.y < p.view.y or tile.bottom() > p.view.bottom()) {
            p.scroll.offset = @max(0, tile.y - p.start - 12);
            c.requestFrame();
        }
    }
    if (s.usage_highlight != key) return;
    if (c.now >= s.usage_highlight_until) {
        s.usage_highlight = null;
        return;
    }
    if (!tile.intersect(p.view).isEmpty()) try c.border(tile, 14, @splat(0), c.palette.focus, 2);
    c.scheduleWake(s.usage_highlight_until - c.now);
}

fn compactCard(p: *Pane, card: CockpitCard, now: i64, today: LocalTime) !void {
    const f = p.f;
    const c = f.c;
    const buckets = cardBuckets(card);
    const detail = try cardDetail(f, card);
    const head_h: f32 = 26;
    const height = 22 + head_h + 26 * l.num(buckets.len) + @as(f32, if (hasCredits(card)) 26 else 0) + @as(f32, if (detail.len > 0) 18 else 0);
    const r = p.spacedRow(height, 10);
    try highlightProvider(p, card, r);
    if (r.intersect(p.view).isEmpty()) return;
    try l.glassCardRadius(c, r, 14);
    const body = r.inset(.symmetric(16, 12));
    var min_pct: f32 = 100;
    for (buckets) |b| min_pct = @min(min_pct, remaining(b));
    try providerHeader(f, rect(body.x, body.y, body.w, head_h), card, if (buckets.len > 0) min_pct else null);
    var y = body.y + head_h + 4;
    for (buckets) |b| {
        const pct = remaining(b);
        const label = try bucketName(f, card.provider, b);
        const stamp = normalizeUnixSec(b.resets_at);
        const reset = if (LocalTime.from(stamp)) |t| try f.fmt("{s} · {s}", .{ try t.milestone(f, today), try countdown(f, stamp, now) }) else "";
        const reset_w = if (body.w >= 440 and reset.len > 0) try textWidth(c, reset, 10.5, .regular) + 12 else 0;
        const track_w = @min(180, body.w * 0.28);
        const x = body.right() - reset_w - 43 - track_w;
        try c.label(rect(body.x, y, x - body.x - 8, 24), label, 12, c.palette.text, false);
        try progress(c, rect(x, y + 10, track_w, 4), pct, quotaInk(c.palette, pct));
        try l.numericLabel(c, rect(x + track_w, y, 43, 24), try percent(f, pct), 11.5, quotaInk(c.palette, pct));
        if (reset_w > 0) try c.labelStyled(rect(body.right() - reset_w, y, reset_w, 24), reset, .{ .px = 10.5, .align_x = .right, .color = c.palette.text_muted });
        y += 26;
    }
    if (detail.len > 0) {
        try c.label(rect(body.x, y, body.w, 17), detail, 11.5, c.palette.text_muted, true);
        y += 18;
    }
    if (hasCredits(card)) try creditFooter(f, rect(body.x, y + 2, body.w, 21), card, true);
}

fn cockpitEmptyCard(p: *Pane, show_refresh: bool) !void {
    const f = p.f;
    const c = f.c;
    const s = f.s;
    const pal = c.palette;
    const r = p.spacedRow(68, 12);
    if (r.intersect(p.view).isEmpty()) return;
    try l.glassCardRadius(c, r, 14);
    const body = r.inset(.symmetric(18, 14));
    try c.icon(.gauge, rect(body.x, body.y + (body.h - 18) / 2, 18, 18), pal.icon_muted);
    const btn_lbl = if (s.data.quotas_loading) s.local("Refreshing…", "查询中…") else s.local("Refresh quota", "刷新配额");
    // The page header already owns Refresh. Keep the in-row fallback only
    // when the header has scrolled away and the empty state is still visible.
    const inline_refresh = show_refresh and p.start + 32 < p.view.y;
    const btn_w = if (inline_refresh) @min(148, try l.buttonWidth(c, btn_lbl, .refresh)) else 0;
    const text_x = body.x + 30;
    const text_w = @max(40, body.right() - text_x - (if (btn_w > 0) btn_w + 12 else 0));
    try c.labelWeight(rect(text_x, body.y + 1, text_w, 19), s.local("Quota overview", "配额概览"), 13.5, .semibold, pal.text, false);
    const sub = if (s.data.quotas_loading)
        s.local("Checking connected providers for live quota…", "正在向已连接供应商查询实时配额…")
    else
        s.local("No live quota reported yet.", "暂无实时配额数据。");
    try c.label(rect(text_x, body.y + 21, text_w, 17), sub, 12, pal.text_muted, false);
    if (inline_refresh) {
        if (try l.glassButtonState(c, id("usage.empty.refresh"), rect(body.right() - btn_w, body.y + (body.h - 28) / 2, btn_w, 28), btn_lbl, .refresh, true, s.data.quotas_loading)) {
            try f.emit(.refresh_usage);
        }
    }
}

fn quotaColumns(width: f32, count: usize) usize {
    // Leave room for three dials per provider. Keep the last row balanced.
    if (count <= 1) return 1;
    const min_width = 270;
    const capacity: usize = if (width >= 4 * min_width + 30) 4 else if (width >= 3 * min_width + 20) 3 else if (width >= 2 * min_width + 10) 2 else 1;
    const rows = std.math.divCeil(usize, count, capacity) catch unreachable;
    return std.math.divCeil(usize, count, rows) catch unreachable;
}

fn cockpitDeck(p: *Pane, cards: []const CockpitCard, now: i64, today: LocalTime) !void {
    if (cards.len == 0) {
        try cockpitEmptyCard(p, true);
        return;
    }
    try cockpitHeader(p, cards);
    const s = p.f.s;
    var views: std.ArrayList(CardView) = .empty;
    var shown: usize = 0;
    for (cards, 0..) |card, index| {
        if ((s.usage_filter == 1 and !card.builtin) or (s.usage_filter == 2 and card.builtin)) continue;
        shown += 1;
        if (s.usage_compact) {
            try compactCard(p, card, now, today);
        } else try views.append(p.f.c.temp(), .{
            .index = index,
            .card = card,
            .groups = try bucketGroups(p.f.c, cardBuckets(card)),
            .detail = try cardDetail(p.f, card),
        });
    }
    if (shown == 0) try cockpitEmptyCard(p, false);
    const cols = quotaColumns(p.body.w, views.items.len);
    var start: usize = 0;
    while (start < views.items.len) : (start += cols) {
        const group = views.items[start..@min(start + cols, views.items.len)];
        const width = l.column(p.body, 0, group.len, 10).w;
        var height: f32 = 0;
        for (group) |v| height = @max(height, v.height(width));
        const row = p.spacedRow(height, 10);
        for (group, 0..) |v, i| {
            const tile = l.column(row, i, group.len, 10);
            if (!row.intersect(p.view).isEmpty()) try v.paint(p.f, tile, now, today);
            try highlightProvider(p, v.card, tile);
        }
    }
}

fn bucketName(f: *m.Frame, provider: Provider, b: Bucket) !m.Str {
    const window = try windowLabel(f, b);
    const group = groupLabel(f.s, b.group);
    if (group.len > 0 and !std.ascii.eqlIgnoreCase(group, providerName(provider)) and !std.ascii.eqlIgnoreCase(group, provider.provider_id))
        return f.fmt("{s} · {s}", .{ group, window });
    return window;
}

const ResetEvent = struct {
    index: usize,
    bucket: Bucket,
    stamp: i64,
    local: LocalTime,
    day: i32,

    fn earlier(_: void, a: ResetEvent, b: ResetEvent) bool {
        return a.stamp < b.stamp;
    }
};

fn scheduleHeader(p: *Pane, cards: []const CockpitCard, has_events: []const bool, first: ResetEvent, today: LocalTime, now: i64) !void {
    const f = p.f;
    const s = f.s;
    const c = f.c;
    const pal = c.palette;
    p.y += 4;
    const title = s.local("Reset schedule", "重置日程");
    const tw = try textWidth(c, title, 14.5, w.numericWeight(640));

    const next_lbl = try f.fmt("{s} · {s} ({s})", .{ s.local("Next reset", "下次重置"), try countdown(f, first.stamp, now), try first.local.milestone(f, today) });
    const next_w = 20 + 5.5 + 6 + 12.5 + 6 + try textWidth(c, next_lbl, 11, w.numericWeight(540));

    var choices: std.ArrayList(GlassChoice) = .empty;
    var values: std.ArrayList(usize) = .empty;
    var active_idx: usize = 0;
    for (0..cards.len + 1) |i| {
        if (i > 0 and !has_events[i - 1]) continue;
        if (s.usage_schedule_filter == i) active_idx = choices.items.len;
        try choices.append(c.temp(), .{
            .label = if (i == 0) s.local("All", "全部") else providerName(cards[i - 1].provider),
            .brand = if (i == 0) null else brandKey(cards[i - 1].provider),
            .item_id = w.childId(id("usage.schedule.provider"), i),
        });
        try values.append(c.temp(), i);
    }

    const show_filter = choices.items.len > 2;
    const seg_w = if (show_filter) try segmentChoicesWidth(c, choices.items) else 0;
    const use_seg = show_filter and choices.items.len <= 6 and seg_w <= p.body.w;
    const separate = show_filter and (tw + 10 + next_w + 14 + seg_w > p.body.w);

    var row = p.spacedRow(glass_seg_height, if (separate) 6 else 10);
    try c.labelWeight(rect(row.x, row.y, tw, row.h), title, 14.5, w.numericWeight(640), pal.text, false);

    // Paint frosted "Next reset" capsule
    const nx = row.x + tw + 10;
    const nw = @min(@max(0, row.right() - nx), next_w);
    if (nw > 36) {
        const nr = rect(nx, row.y + (row.h - 25) / 2, nw, 25);
        try c.border(nr, 12.5, l.glassTint(pal, 0.62, 0.46), ui.glass.liquidGlassBorder(pal), 1 / c.scale);
        const dot_col = quotaInk(pal, remaining(first.bucket));
        try c.box(rect(nr.x + 10, nr.y + (nr.h - 5.5) / 2, 5.5, 5.5), 2.75, dot_col);
        try c.runtimeBrand(brandKey(cards[first.index].provider), rect(nr.x + 21.5, nr.y + (nr.h - 12.5) / 2, 12.5, 12.5), null);
        try c.labelWeight(rect(nr.x + 40, nr.y, @max(0, nr.right() - (nr.x + 40) - 8), nr.h), next_lbl, 11, w.numericWeight(540), pal.text_muted, false);
    }

    if (!show_filter) return;
    if (separate) row = p.spacedRow(glass_seg_height, 10);

    if (use_seg) {
        const sx = if (separate) row.x else row.right() - seg_w;
        const next_idx = try segmentChoices(c, id("usage.schedule.provider"), rect(sx, row.y, seg_w, glass_seg_height), choices.items, active_idx);
        if (next_idx != active_idx and next_idx < values.items.len) {
            s.usage_schedule_filter = values.items[next_idx];
            s.usage_selected_day = null;
            c.requestFrame();
        }
    } else {
        // Fallback wrapped pills for >5 providers or narrow widths
        var x = row.x;
        for (choices.items, values.items) |ch, val| {
            const pill = Pill{
                .label = ch.label,
                .brand = ch.brand,
                .key = ch.item_id,
                .selected = s.usage_schedule_filter == val,
                .px = 11.5,
            };
            const pw = @min(row.w, try pill.width(c) + 4);
            if (x > row.x and x + pw > row.right() + 0.1) {
                row = p.spacedRow(28, 6);
                x = row.x;
            }
            if (try pill.paint(c, rect(x, row.y + (row.h - 26) / 2, pw, 26))) {
                s.usage_schedule_filter = val;
                s.usage_selected_day = null;
                c.requestFrame();
            }
            x += pw + 6;
        }
    }
}

const calendar_inline_width = 144;
const agenda_inline_width = 540;
const agenda_gap = 18;

// The week is a filter. Show who resets on each day, and keep timestamps and
// window details together in the agenda, including resets beyond this week.
fn calendarCell(f: *m.Frame, r: w.Rect, day: usize, today: LocalTime, events: []const ResetEvent, cards: []const CockpitCard) !void {
    const s = f.s;
    const c = f.c;
    const pal = c.palette;
    const pinned = s.usage_selected_day == day;
    const enabled = events.len > 0;
    const key = w.childId(id("usage.schedule.day"), day);
    const hit = try c.control(key, r, enabled or pinned);
    if (hit.clicked) {
        s.usage_selected_day = if (pinned) null else day;
        c.requestFrame();
    }
    const hover = try c.tweenInteractive(w.childId(key, 777), if (enabled and hit.hovered and c.pressed == null) 1.0 else 0.0, 0.13, .disclosureOpen);
    const fill = if (pinned) alpha(pal.accent, 0.14) else if (enabled) l.glassTint(pal, 0.62, 0.56) else alpha(pal.text, 0.028);
    const edge = if (hit.focused and c.focus_visible) pal.focus else if (pinned) pal.accent else if (enabled) pal.border else pal.border_subtle;
    try c.border(r, 10, ui.theme.mixSurface(fill, ui.glass.glassHoverBg(pal), hover), edge, if (pinned) 1.5 else 1 / c.scale);
    const week = if (day == 0) s.local("Today", "今天") else weekdayName(s, (@as(usize, @intCast(today.weekday)) + day) % 7);
    const date = try today.dateAt(f, day);
    const week_ink = if (pinned or day == 0) pal.accent else if (enabled) pal.text else pal.text_muted;

    const stacked = r.w < calendar_inline_width;
    const limit: usize = if (r.w < 60) 1 else if (r.w < 164) 2 else 3;
    const count = @min(events.len, limit);
    const extra = if (events.len > limit) try f.fmt("+{d}", .{events.len - limit}) else "";
    const extra_w = if (extra.len > 0) try monoWidth(c, extra, 10, .medium) + 3 else 0;
    const icons_w = l.num(count) * 17 + extra_w;
    const label_w = if (stacked) r.w else try textWidth(c, week, 11.5, .semibold) + 40;
    const gap: f32 = if (enabled and !stacked) 9 else 0;
    const group = l.centered(r, label_w + gap + icons_w, r.h);
    const x = if (stacked) r.x else group.x;
    const label_y = if (stacked) r.y + 4 else r.y + (r.h - 18) / 2;
    const label = rect(x, label_y, if (stacked) r.w else label_w - 38, 18);
    try c.labelWeight(label, week, 11.5, .semibold, week_ink, stacked);
    const date_r = if (stacked) rect(x, label.bottom() - 1, r.w, 15) else rect(label.right() + 4, label.y, 34, label.h);
    try c.labelStyled(date_r, date, .{ .px = 10.5, .tnum = true, .align_x = .center, .color = if (enabled) pal.text_muted else pal.text_subtle });
    if (!enabled) return;
    var icon_x = if (stacked) r.x + (r.w - icons_w) / 2 else x + label_w + gap;
    const icon_y = if (stacked) r.bottom() - 20 else r.y + (r.h - 15) / 2;
    for (events[0..count]) |ev| {
        try c.runtimeBrand(brandKey(cards[ev.index].provider), rect(icon_x + 1.5, icon_y + 0.5, 14, 14), null);
        icon_x += 17;
    }
    if (extra.len > 0) try c.labelStyled(rect(icon_x, icon_y, extra_w, 15), extra, .{ .px = 10, .mono = true, .weight = .medium, .align_x = .center, .color = pal.text_muted });
}

fn agendaRow(f: *m.Frame, r: w.Rect, ev: ResetEvent, card: CockpitCard, today: LocalTime, now: i64, is_first: bool, idx: usize) !void {
    const c = f.c;
    const s = f.s;
    const pal = c.palette;
    const provider = card.provider;
    const row_id = w.childId(id("usage.schedule.row"), idx);
    try c.region(row_id, r, false, .default);
    const hovered = c.hovered == row_id;

    if (is_first) try c.box(r, 9, l.glassTint(pal, 0.38, 0.32));
    _ = try l.hoverGlassTween(c, w.childId(row_id, 777), r, 10, hovered and c.pressed == null);

    const inner = r.inset(.symmetric(9, 6));
    const narrow = r.w < agenda_inline_width;
    const label_row = rect(inner.x, inner.y, inner.w, if (narrow) 24 else inner.h);
    const pct = remaining(ev.bucket);
    const ink = quotaInk(pal, pct);
    const imminent = ev.stamp > now and (ev.stamp - now) <= 2 * 3600;
    const time_lbl = try ev.local.milestone(f, today);
    const badge_w: f32 = if (s.language() == .en) 126 else 106;
    const tr = rect(inner.x, label_row.y + (label_row.h - 24) / 2, badge_w, 24);
    if (is_first or imminent) try c.border(tr, 7, alpha(pal.accent, 0.10), alpha(pal.accent, 0.24), 1 / c.scale);
    try c.box(rect(tr.x + 9, tr.y + (tr.h - 5.5) / 2, 5.5, 5.5), 2.75, ink);
    try c.labelStyled(rect(tr.x + 20, tr.y, tr.w - 24, tr.h), time_lbl, .{
        .px = 11,
        .mono = true,
        .weight = w.numericWeight(580),
        .color = if (is_first or imminent) pal.accent else if (hovered) pal.text else pal.text_muted,
    });

    try c.runtimeBrand(brandKey(provider), rect(tr.right() + 10, label_row.y + (label_row.h - 15) / 2, 15, 15), null);
    const full = pct >= 99.5;
    const eta = try countdown(f, ev.stamp, now);
    const meta = rect(inner.x, if (narrow) label_row.bottom() + 2 else inner.y, inner.w, if (narrow) 18 else inner.h);
    const eta_w: f32 = 65;
    const val_w: f32 = 77;
    const bar_w: f32 = if (narrow) @max(36, inner.w - eta_w - val_w - 16) else std.math.clamp(inner.w * 0.10, 40, 100);
    const eta_r = rect(meta.right() - eta_w, meta.y, eta_w, meta.h);
    const value_r = rect(eta_r.x - val_w - 8, meta.y, val_w, meta.h);
    const bar = rect(value_r.x - bar_w - 8, meta.y + (meta.h - 4.5) / 2, bar_w, 4.5);

    // Bold provider name + subtle separator + muted bucket label (no email)
    const name_x = tr.right() + 32;
    const name_max_r = if (narrow) inner.right() else bar.x - 10;
    const prov_name = providerName(provider);
    const prov_w = @min(@max(0, name_max_r - name_x), try textWidth(c, prov_name, 12, w.numericWeight(620)) + 1);
    try c.labelWeight(rect(name_x, label_row.y, prov_w, label_row.h), prov_name, 12, w.numericWeight(620), pal.text, false);
    const sep_x = name_x + prov_w + 3;
    if (sep_x + 11 < name_max_r) {
        try c.label(rect(sep_x, label_row.y, 8, label_row.h), "·", 12, pal.text_subtle, true);
        const bkt_x = sep_x + 10;
        try c.labelWeight(rect(bkt_x, label_row.y, @max(0, name_max_r - bkt_x), label_row.h), try bucketName(f, provider, ev.bucket), 12, .medium, pal.text_muted, false);
    }

    try progress(c, bar, pct, ink);
    if (full) {
        const p100_w = try monoWidth(c, "100%", 11.5, w.numericWeight(620)) + 2;
        try c.labelStyled(rect(value_r.x, value_r.y, p100_w, value_r.h), "100%", .{ .px = 11.5, .mono = true, .weight = w.numericWeight(620), .color = pal.success });
        try c.label(rect(value_r.x + p100_w + 3, value_r.y, @max(0, value_r.w - p100_w - 3), value_r.h), s.local("Full", "已满"), 10.5, pal.text_subtle, false);
    } else {
        const pct_s = try percent(f, pct);
        const pct_w = try monoWidth(c, pct_s, 11.5, w.numericWeight(650)) + 2;
        try c.labelStyled(rect(value_r.x, value_r.y, pct_w, value_r.h), pct_s, .{ .px = 11.5, .mono = true, .weight = w.numericWeight(650), .color = ink });
        try c.labelStyled(rect(value_r.x + pct_w + 3, value_r.y, @max(0, value_r.w - pct_w - 3), value_r.h), "→ 100%", .{ .px = 10.5, .mono = true, .color = pal.text_subtle });
    }
    try c.labelStyled(eta_r, eta, .{ .px = 11.5, .mono = true, .weight = w.numericWeight(520), .align_x = .right, .color = if (imminent) pal.accent else pal.text_muted });
}

fn agendaRows(p: *Pane, queue: []const ResetEvent, cards: []const CockpitCard, today: LocalTime, now: i64, start: usize) !void {
    const c = p.f.c;
    const cols: usize = if (p.body.w >= 2 * agenda_inline_width + agenda_gap and queue.len > 1) 2 else 1;
    const row_h: f32 = if (p.body.w < agenda_inline_width) 58 else 36;
    var row: w.Rect = undefined;
    for (queue, start..) |ev, idx| {
        const col = (idx - start) % cols;
        if (col == 0) row = p.spacedRow(row_h, 2);
        if (row.intersect(p.view).isEmpty()) continue;
        const cell = l.column(row, col, cols, agenda_gap);
        if (col == 1) try c.divider(rect(cell.x - agenda_gap / 2, row.y, 1 / c.scale, row.h));
        try agendaRow(p.f, cell, ev, cards[ev.index], today, now, idx == 0 and p.f.s.usage_selected_day == null, idx);
    }
}

fn resetSchedule(p: *Pane, cards: []const CockpitCard, now: i64, today: LocalTime) !void {
    const f = p.f;
    const c = f.c;
    const s = f.s;
    var all: std.ArrayList(ResetEvent) = .empty;
    const has_events = try c.temp().alloc(bool, cards.len);
    @memset(has_events, false);
    for (cards, 0..) |card, i| {
        for (cardBuckets(card)) |b| {
            const stamp = normalizeUnixSec(b.resets_at);
            if (stamp <= now) continue;
            const local = LocalTime.from(stamp) orelse continue;
            try all.append(c.temp(), .{ .index = i, .bucket = b, .stamp = stamp, .local = local, .day = local.ordinal() - today.ordinal() });
            has_events[i] = true;
        }
    }
    if (all.items.len == 0) return;
    std.mem.sort(ResetEvent, all.items, {}, ResetEvent.earlier);
    const filter = s.usage_schedule_filter;
    if (filter > cards.len or (filter > 0 and !has_events[filter - 1])) {
        s.usage_schedule_filter = 0;
        s.usage_selected_day = null;
    }
    const first = for (all.items) |ev| {
        if (s.usage_schedule_filter == 0 or s.usage_schedule_filter == ev.index + 1) break ev;
    } else unreachable;
    try scheduleHeader(p, cards, has_events, first, today, now);
    var days: [7]std.ArrayList(ResetEvent) = @splat(.empty);
    var filtered: std.ArrayList(ResetEvent) = .empty;
    for (all.items) |ev| {
        if (s.usage_schedule_filter != 0 and s.usage_schedule_filter != ev.index + 1) continue;
        if (ev.day >= 0 and ev.day < 7) try days[@intCast(ev.day)].append(c.temp(), ev);
        try filtered.append(c.temp(), ev);
    }
    if (s.usage_selected_day) |day| {
        if (day >= days.len or days[day].items.len == 0) s.usage_selected_day = null;
    }

    const card_outer_x = p.body.x;
    const card_outer_w = p.body.w;
    const card_top = p.y;
    const first_item = c.scene.items.items.len;
    p.body = p.body.inset(.symmetric(12, 0));
    p.y += 12;

    const gap: f32 = if (p.body.w < 480) 4 else 6;
    const width = l.column(p.body, 0, 7, gap).w;
    const strip = p.spacedRow(if (width < calendar_inline_width) 60 else 40, 10);
    if (!strip.intersect(p.view).isEmpty()) {
        for (days, 0..) |day, i| try calendarCell(f, l.column(strip, i, 7, gap), i, today, day.items, cards);
    }

    const queue = if (s.usage_selected_day) |day| days[day].items else filtered.items;
    const can_collapse = s.usage_selected_day == null and queue.len > 6;
    const head_len = if (can_collapse) 6 else queue.len;
    try agendaRows(p, queue[0..head_len], cards, today, now, 0);
    if (can_collapse) {
        if (try l.Disclosure.begin(p, id("usage.schedule.disclosure"), s.usage_schedule_expanded)) |disc| {
            try agendaRows(p, queue[head_len..], cards, today, now, head_len);
            try disc.finish();
        }
        const toggle_row = p.spacedRow(30, 4);
        if (!toggle_row.intersect(p.view).isEmpty()) {
            const lbl = if (s.usage_schedule_expanded)
                s.local("Show fewer resets", "收起部分重置")
            else if (s.language() == .en)
                try f.fmt("Show all {d} resets", .{queue.len})
            else
                try f.fmt("展开全部 {d} 项重置", .{queue.len});
            const bw = @min(toggle_row.w, try textWidth(c, lbl, 11, .medium) + 34);
            const br = l.centered(toggle_row, bw, 26);
            const hit = try c.control(id("usage.schedule.expand"), br, true);
            if (hit.clicked) {
                s.usage_schedule_expanded = !s.usage_schedule_expanded;
                c.requestFrame();
            }
            const ht = try c.tweenInteractive(w.childId(id("usage.schedule.expand"), 777), if (hit.hovered and c.pressed == null) 1.0 else 0.0, 0.13, .disclosureOpen);
            const bg = ui.theme.mixSurface(l.glassTint(c.palette, 0.44, 0.34), ui.glass.glassHoverBg(c.palette), ht);
            const edge = if (hit.focused and c.focus_visible) c.palette.focus else ui.theme.mix(c.palette.border_subtle, ui.glass.glassHoverBorder(c.palette), ht);
            try c.border(br, 13, bg, edge, 1 / c.scale);
            try c.labelWeight(rect(br.x + 12, br.y, br.w - 30, br.h), lbl, 11, .medium, ui.theme.mix(c.palette.text_muted, c.palette.text, ht), false);
            const chev_rot = try c.tweenInteractive(id("usage.schedule.chev"), if (s.usage_schedule_expanded) 1.0 else 0.0, if (s.usage_schedule_expanded) 0.22 else 0.16, if (s.usage_schedule_expanded) .disclosureOpen else .softEase);
            try l.rotatedIcon(c, .chevron_down, rect(br.right() - 20, br.y + 7.5, 11, 11), c.palette.text_subtle, chev_rot * std.math.pi);
        }
    }
    p.y += 10;
    const card = rect(card_outer_x, card_top, card_outer_w, p.y - card_top);
    if (!card.intersect(p.view).isEmpty()) {
        const count = c.scene.items.items.len - first_item;
        try l.glassCardRadius(c, card, 14);
        const items = c.scene.items.items[first_item..];
        std.mem.rotate(@TypeOf(items[0]), items, count);
        c.refraction.shift(c.scene, first_item, items.len - count);
    }
    p.body.x = card_outer_x;
    p.body.w = card_outer_w;
    p.y = card.bottom() + 14;
}

fn projectName(s: *const m.SettingsState, project_id: m.Str) m.Str {
    for (s.data.projects) |project| {
        if (m.equal(project.ID, project_id)) return m.fallback(project.Name, m.fallback(project.Path, project_id));
    }
    return m.fallback(project_id, "—");
}

fn totalRuntime(f: *m.Frame, duration_ms: i64) !m.Str {
    if (duration_ms <= 0) return f.s.local("Waiting for timed runs", "等待计时执行");
    const minutes: u64 = @intCast(@divTrunc(duration_ms, 60_000));
    const h = minutes / 60;
    const min = minutes % 60;
    if (f.s.language() == .en) return f.fmt("Total runtime {d}h {d:0>2}m", .{ h, min });
    return f.fmt("累计执行 {d} 小时 {d:0>2} 分", .{ h, min });
}

fn telemetry(p: *Pane) !void {
    const f = p.f;
    const s = f.s;
    const c = f.c;
    const pal = c.palette;
    const stats = s.data.usage_stats;
    const v = stats orelse m.protocol.UsageStats{};
    const projects = v.by_project orelse &.{};
    const hit_opt = cacheHitRate(v.input_tokens, v.cache_read_tokens, v.cache_write_tokens);
    const hit_pct = hit_opt orelse 0;
    const hit_lbl = if (s.language() == .en) try f.fmt("{d:.1}% hit", .{hit_pct}) else try f.fmt("命中 {d:.1}%", .{hit_pct});
    const detail_tokens = if (v.cache_read_tokens > 0)
        try f.fmt("{s} {s} · {s} {s} · {s} {s}", .{ s.local("Read", "读"), try tokenCount(f, v.cache_read_tokens), s.local("In", "输入"), try tokenCount(f, v.input_tokens), s.local("Out", "输出"), try tokenCount(f, v.output_tokens) })
    else if (v.input_tokens > 0 or v.output_tokens > 0)
        try f.fmt("{s} {s} · {s} {s}", .{ s.local("In", "输入"), try tokenCount(f, v.input_tokens), s.local("Out", "输出"), try tokenCount(f, v.output_tokens) })
    else if (v.total_tokens > 0)
        s.local("Tracked tokens", "已统计令牌")
    else
        s.local("No runs recorded yet", "尚未记录执行");
    const turns_detail = if (v.active_runs > 0)
        try f.fmt("{d} {s} · {d} {s}", .{ v.threads, s.local("sessions", "会话"), v.active_runs, s.local("running", "运行中") })
    else
        try f.fmt("{d} {s}", .{ v.threads, s.local("sessions", "会话") });

    const Metric = struct { title: m.Str, value: m.Str, detail: m.Str, icon: w.IconId, ink: w.Color };
    const metrics = [_]Metric{
        .{ .title = s.local("Total tokens", "累计令牌"), .value = if (v.total_tokens > 0) try tokenCount(f, v.total_tokens) else "—", .detail = detail_tokens, .icon = .sparkles, .ink = pal.accent },
        .{ .title = s.local("Completed turns", "已完成回合"), .value = try f.fmt("{d}", .{v.completed_runs}), .detail = turns_detail, .icon = .layers, .ink = pal.success },
        .{ .title = s.local("Average speed", "平均速率"), .value = if (v.avg_tok_per_sec > 0) try f.fmt("{d:.1} tok/s", .{v.avg_tok_per_sec}) else "—", .detail = try totalRuntime(f, v.total_duration_ms), .icon = .zap, .ink = pal.warning },
        .{ .title = s.local("Active projects", "活跃项目"), .value = try f.fmt("{d}", .{v.projects}), .detail = if (projects.len > 0) try f.fmt("{s} · {s}", .{ s.local("Most active", "最活跃"), projectName(s, projects[0].project_id) }) else try f.fmt("{d} {s}", .{ v.threads, s.local("sessions", "会话") }), .icon = .folder_kanban, .ink = pal.icon_muted },
    };
    const cols: usize = if (p.body.w >= 820) 4 else if (p.body.w >= 400) 2 else 1;
    const inner_w = l.column(p.body, 0, cols, 10).w - 30;
    var lines = try c.text.layoutLines(c.temp(), detail_tokens, .{ .px = 11 * c.scale, .tnum = true }, @max(1, inner_w * c.scale), .word, false);
    defer lines.deinit();
    const line_h = lines.metrics.height / c.scale;
    const row_h = @max(94, 80 + line_h);
    var row: w.Rect = undefined;
    for (metrics, 0..) |metric, i| {
        if (i % cols == 0) {
            row = p.spacedRow(row_h, if (i + cols == metrics.len) 16 else 10);
            if (!row.intersect(p.view).isEmpty()) try l.glassCardRadius(c, row, 12);
        }
        const tile = l.column(row, i % cols, cols, 10);
        if (tile.intersect(p.view).isEmpty()) continue;
        if (i % cols != 0) try c.divider(rect(tile.x - 5, tile.y + 14, 1 / c.scale, tile.h - 28));
        const body = tile.inset(.symmetric(15, 10));
        try c.icon(metric.icon, rect(body.x, body.y + 3.5, 13, 13), metric.ink);
        try c.labelWeight(rect(body.x + 19, body.y, body.w - 19, 20), metric.title, 11.5, w.numericWeight(560), pal.text_muted, false);
        const value = if (stats != null) metric.value else "—";
        const val_r = rect(body.x, body.y + 21, body.w, 28);
        const badge_w = if (i == 0 and hit_opt != null) try monoWidth(c, hit_lbl, 10, .semibold) + 14 else 0;
        const px: f32 = if (body.w < 190) 19 else 22;
        var value_layout = try c.text.layoutLines(c.temp(), value, .{ .px = px * c.scale, .weight = w.numericWeight(680), .tnum = true }, @max(1, val_r.w) * c.scale, .none, true);
        defer value_layout.deinit();
        const vw = value_layout.metrics.width / c.scale;
        try value_layout.emitGlyphs(c.scene, val_r.x * c.scale, (val_r.y + val_r.h / 2) * c.scale - value_layout.line_height / 2, pal.text);
        if (badge_w > 0) {
            const pr = if (vw + 6 + badge_w <= val_r.w)
                rect(val_r.x + vw + 6, val_r.y + 4.5, badge_w, 19)
            else
                rect(body.right() - badge_w, body.y, badge_w, 19);
            try c.box(pr, 9.5, if (hit_pct >= 50) pal.success_surface else pal.surface);
            try c.labelStyled(pr, hit_lbl, .{ .px = 10, .mono = true, .weight = .semibold, .align_x = .center, .color = if (hit_pct >= 50) pal.success else pal.text_muted });
            try paintTokenStackedBar(c, rect(body.x, val_r.bottom() + 3, body.w, 3), v.cache_read_tokens, v.cache_write_tokens, v.input_tokens, v.output_tokens);
        }
        if (i == 0 and stats != null) {
            try lines.emitGlyphs(c.scene, body.x * c.scale, (val_r.bottom() + 8) * c.scale, pal.text_muted);
        } else try c.labelStyled(rect(body.x, val_r.bottom() + 8, body.w, 18), if (stats != null) metric.detail else "—", .{ .px = 11, .tnum = true, .color = pal.text_muted });
    }
}

test "quota cards fit four providers at full width and rebalance before shrinking the dials" {
    const t = std.testing;
    try t.expectEqual(@as(usize, 4), quotaColumns(1280, 4));
    try t.expectEqual(@as(usize, 3), quotaColumns(1280, 5));
    try t.expectEqual(@as(usize, 2), quotaColumns(980, 4));
    try t.expectEqual(@as(usize, 3), quotaColumns(980, 3));
    try t.expectEqual(@as(usize, 2), quotaColumns(640, 4));
    try t.expectEqual(@as(usize, 1), quotaColumns(510, 4));
    try t.expectEqual(@as(usize, 1), quotaColumns(1280, 1));
}

test "balance-only providers use the reported status, value and refresh time" {
    const t = std.testing;
    var state = m.SettingsState.init(t.allocator);
    defer state.deinit();
    state.prefs.Language = "zh-CN";
    var card = CockpitCard{ .builtin = false, .provider = .{ .kind = "balance", .balance = "¥281.10" } };
    for ([_]m.Str{ "", "ok", "low", "empty" }, [_]m.Str{ "余额", "可用", "余额偏低", "已耗尽" }) |status, label| {
        card.provider.balance_status = status;
        for ([_]bool{ false, true }) |dark| {
            const pill = quotaStatus(&state, ui.theme.palette(.spring_missive, dark), card.provider, null);
            try t.expectEqualStrings(label, pill.label);
        }
    }
    card.merge(.{ .balance = "¥12.34", .balance_status = "ok", .updated_at = 1_800_000_000_000 });
    try t.expectEqualStrings("¥12.34", balanceValue(card.provider));
    try t.expectEqual(@as(i64, 1_800_000_000), normalizeUnixSec(card.provider.updated_at));
    const view = CardView{ .index = 0, .card = card, .groups = &.{}, .detail = "" };
    try t.expect(!view.footer());
    card.provider.@"error" = "offline";
    try t.expectEqualStrings("错误", quotaStatus(&state, ui.theme.palette(.spring_missive, false), card.provider, null).label);
}

test "MyGo usage cockpit switches groups and filters the local reset calendar" {
    const t = std.testing;
    const Tester = ui.tester.Tester;
    const Fixture = struct {
        fn draw(c: *w.UiContext, r: w.Rect) !void {
            const state: *m.SettingsState = @ptrCast(@alignCast(c.user_data.?));
            _ = try m.paintSettingsModal(c, r, state);
        }
        fn bounds(a: *Tester, key: u64) !w.Rect {
            for (a.ctx.layout.regions.items) |region| {
                if (region.id != key) continue;
                const r = region.rect.intersect(region.clip);
                if (!r.isEmpty()) return r;
            }
            return error.MissingUsageControl;
        }
        fn click(a: *Tester, key: u64) !void {
            const r = try bounds(a, key);
            const x = r.x + r.w / 2;
            const y = r.y + r.h / 2;
            try t.expectEqual(@as(?u64, key), a.hitIdAt(x, y));
            try a.click(x, y);
            try a.advance(16);
        }
        fn arcs(a: *Tester) usize {
            var count: usize = 0;
            for (a.ctx.scene.items.items) |item| {
                if (item.i.params[2] == 6 and item.stops_len == 4 and item.i.uv[0] >= 5.0 and item.i.uv[0] <= 7.5) count += 1;
            }
            return count;
        }
    };
    const a = try Tester.init(t.allocator, 1600, 1000, true);
    defer a.deinit();
    var state = m.SettingsState.init(t.allocator);
    defer state.deinit();
    state.prefs.Language = "zh-CN";
    const palette = a.ctx.palette;
    for ([_]f32{ 1, 30, 60, 61 }, [_]m.Str{ "已耗尽", "偏紧", "平稳", "充裕" }, [_]w.Color{ palette.danger, palette.warning, palette.accent, palette.success }) |pct, label, ink| {
        const status = quotaStatus(&state, palette, .{}, pct);
        try t.expectEqualStrings(label, status.label);
        try t.expectEqual(ink, status.tint.?);
    }
    const cached = m.protocol.QuotaInfo{ .note = "cached" };
    try t.expectEqualStrings("错误", quotaStatus(&state, palette, .{ .quota = cached, .@"error" = "offline" }, 60).label);
    try t.expectEqualStrings("上次拉取配额", quotaStatus(&state, palette, .{ .quota = cached }, null).label);
    try t.expectEqualStrings("暂无数据", quotaStatus(&state, palette, .{}, null).label);
    const now = nowSeconds();
    const soon = now + 4 * 3600 + 55 * 60;
    const weekly = now + 4 * 86400 + 19 * 3600;
    const monthly = (now + 29 * 86400 + 17 * 3600) * 1000;
    const windows = [_]Bucket{
        .{ .group = "Gemini Models", .window_minutes = 300, .used_percent = 1, .resets_at = soon },
        .{ .group = "Claude Models", .window_minutes = 10080, .used_percent = 96, .resets_at = weekly },
        .{ .group = "Gemini Models", .window_minutes = 10080, .used_percent = 0, .resets_at = weekly },
        .{ .group = "Gemini Models", .window_minutes = 43200, .used_percent = 0, .resets_at = monthly },
    };
    state.data.runtimes = &.{
        .{ .ID = "codex", .Account = .{ .plan = "Pro" }, .Quota = .{ .credits = "47,410", .reset_credits = 2, .buckets = &.{.{ .window_minutes = 300, .used_percent = 1, .resets_at = soon }} } },
        .{ .ID = "agy", .Account = .{ .plan = "Ultra", .email = "dev@example.com" }, .Quota = .{ .buckets = &windows } },
    };
    state.data.quotas = &.{.{ .provider_id = "anthropic", .provider_name = "Anthropic", .plan = "Max", .quota = .{ .buckets = &.{.{ .window_minutes = 10080, .used_percent = 96, .resets_at = weekly }} } }};
    state.data.projects = &.{
        .{ .ID = "project", .Name = "Akivili", .Branch = "main" },
        .{ .ID = "idle", .Name = "ct" },
    };
    state.data.usage_stats = .{
        .total_tokens = 2880400000,
        .cache_read_tokens = 2754200000,
        .input_tokens = 137100000,
        .output_tokens = 13700000,
        .threads = 51,
        .completed_runs = 387,
        .active_runs = 1,
        .avg_tok_per_sec = 284.1,
        .total_duration_ms = (74 * 60 + 34) * 60000,
        .projects = 2,
        .daily = &.{
            .{ .date = "2026-12-08", .turns = 12, .total_tokens = 42000000, .input_tokens = 2000000, .output_tokens = 400000, .cache_read_tokens = 39600000 },
            .{ .date = "2026-12-09", .turns = 28, .total_tokens = 96000000, .input_tokens = 4000000, .output_tokens = 900000, .cache_read_tokens = 91100000 },
        },
        .hourly_turns = &.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 4, 8, 12, 6, 9, 14, 18, 22, 31, 19, 11, 8, 5, 2, 1 },
        .weekday_turns = &.{ 30, 22, 18, 15, 25, 10, 8 },
        .by_runtime = &.{
            .{ .runtime = "codex", .threads = 21, .turns = 200, .total_tokens = 1400000000, .input_tokens = 50000000, .cache_read_tokens = 1350000000, .avg_tok_per_sec = 320 },
            .{ .runtime = "agy", .threads = 30, .turns = 187, .total_tokens = 1480400000, .input_tokens = 87100000, .cache_read_tokens = 1393300000, .avg_tok_per_sec = 111 },
        },
        .by_model = &.{
            .{ .runtime = "agy", .model = "Gemini 4 Neon", .turns = 187, .total_tokens = 1480400000, .input_tokens = 87100000, .cache_read_tokens = 1393300000, .avg_tok_per_sec = 111 },
        },
        .by_project = &.{.{ .project_id = "project", .threads = 32, .turns = 322, .total_tokens = 1885500000 }},
    };
    state.show(.usage);
    a.setView(Fixture.draw, &state);
    try a.frame();
    for (0..30) |_| try a.advance(16);
    // Each nonempty dial paints one track and one fill. The first group has
    // three interleaved windows, the second has one.
    try t.expectEqual(@as(usize, 10), Fixture.arcs(a));
    // Two providers reset at the same instant. Keep both in the agenda.
    const first = try Fixture.bounds(a, w.childId(id("usage.schedule.row"), 0));
    const second = try Fixture.bounds(a, w.childId(id("usage.schedule.row"), 1));
    const third = try Fixture.bounds(a, w.childId(id("usage.schedule.row"), 2));
    try t.expect(first.y == second.y and first.right() < second.x);
    try t.expect(third.y > first.bottom() and third.x == first.x);
    for ([_]u32{ 1080, 580 }) |width| {
        const small = try Tester.init(t.allocator, width, 1000, false);
        defer small.deinit();
        small.setView(Fixture.draw, &state);
        try small.frame();
        const reset = try Fixture.bounds(small, id("usage.reset"));
        const group = try Fixture.bounds(small, w.childId(id("usage.group"), 1));
        if (width == 1080) try t.expect(reset.y == group.y and reset.right() < group.x) else try t.expect(group.y > reset.bottom());
    }

    try Fixture.click(a, w.childId(id("usage.group"), 1));
    try t.expectEqual(@as(usize, 1), state.usage_group_page[1]);
    try a.frame();
    for (0..30) |_| try a.advance(16);
    try t.expectEqual(@as(usize, 6), Fixture.arcs(a));
    try Fixture.click(a, w.childId(id("usage.filter"), 2));
    try t.expectEqual(@as(usize, 2), state.usage_filter);
    try t.expectEqual(@as(usize, 2), Fixture.arcs(a));
    try Fixture.click(a, w.childId(id("usage.view"), 1));
    try t.expect(state.usage_compact);
    try t.expectEqual(@as(usize, 0), Fixture.arcs(a));
    try Fixture.click(a, w.childId(id("usage.schedule.provider"), 2));
    try t.expectEqual(@as(usize, 2), state.usage_schedule_filter);
    const day: usize = @intCast(LocalTime.from(soon).?.ordinal() - LocalTime.from(now).?.ordinal());
    try Fixture.click(a, w.childId(id("usage.schedule.day"), day));
    try t.expectEqual(@as(?usize, day), state.usage_selected_day);
    try Fixture.click(a, w.childId(id("usage.schedule.day"), day));
    try t.expectEqual(@as(?usize, null), state.usage_selected_day);
}

test "MyGo usage bento toggles trend period/unit, agent metric, schedule expand, and settles to 0 FPS" {
    const t = std.testing;
    const Tester = ui.tester.Tester;
    const Fixture = struct {
        fn draw(c: *w.UiContext, r: w.Rect) !void {
            const state: *m.SettingsState = @ptrCast(@alignCast(c.user_data.?));
            _ = try m.paintSettingsModal(c, r, state);
        }
        fn bounds(a: *Tester, key: u64) !w.Rect {
            for (a.ctx.layout.regions.items) |region| {
                if (region.id != key) continue;
                const r = region.rect.intersect(region.clip);
                if (!r.isEmpty()) return r;
            }
            return error.MissingUsageControl;
        }
        fn click(a: *Tester, key: u64) !void {
            const r = try bounds(a, key);
            try a.click(r.x + r.w / 2, r.y + r.h / 2);
            try a.advance(16);
        }
    };
    const a = try Tester.init(t.allocator, 1520, 960, true);
    defer a.deinit();
    var state = m.SettingsState.init(t.allocator);
    defer state.deinit();
    state.prefs.Language = "zh-Hans";
    state.prefs.Appearance = "light";
    const now = nowSeconds();
    const t1 = now + 47 * 60;
    const t2 = now + 134 * 60;
    const t3 = now + 299 * 60;
    const t4 = now + 2 * 86400 + 22 * 3600;
    const t5 = now + 3 * 86400 + 20 * 3600;
    const t6 = now + 4 * 86400 + 4 * 3600;
    const t7 = now + 6 * 86400 + 2 * 3600;
    state.data.runtimes = &.{
        .{ .ID = "codex", .Account = .{ .plan = "Pro" }, .Quota = .{ .credits = "41,296", .reset_credits = 1, .buckets = &.{.{ .window_minutes = 10080, .used_percent = 100, .resets_at = t6 }} } },
        .{ .ID = "agy", .Account = .{ .plan = "consumer", .email = "vikingc602@gmail.com" }, .Quota = .{ .buckets = &.{
            .{ .group = "Gemini Models", .window_minutes = 300, .used_percent = 21, .resets_at = t2 },
            .{ .group = "Gemini Models", .window_minutes = 10080, .used_percent = 29, .resets_at = t7 },
            .{ .group = "Claude Models", .window_minutes = 300, .used_percent = 5, .resets_at = t1 },
            .{ .group = "Claude Models", .window_minutes = 10080, .used_percent = 96, .resets_at = t4 },
        } } },
    };
    state.data.quotas = &.{
        .{ .provider_id = "opencode-go", .provider_name = "OpenCode Go", .plan = "Go", .quota = .{ .buckets = &.{
            .{ .window_minutes = 300, .used_percent = 0, .resets_at = t3 },
            .{ .window_minutes = 10080, .used_percent = 0, .resets_at = t5 },
            .{ .window_minutes = 43200, .used_percent = 0, .resets_at = now + 29 * 86400 },
        } } },
        .{ .provider_id = "anthropic", .provider_name = "Anthropic", .plan = "Max", .quota = .{ .buckets = &.{
            .{ .window_minutes = 300, .used_percent = 12, .resets_at = t1 + 600 },
        } } },
    };
    state.data.projects = &.{
        .{ .ID = "p1", .Name = "Akivili", .Branch = "main" },
        .{ .ID = "p2", .Name = "shark-cmdb", .Branch = "master" },
        .{ .ID = "p3", .Name = "Kephal", .Branch = "main" },
        .{ .ID = "p4", .Name = "ct" },
    };
    state.data.usage_stats = .{
        .total_tokens = 3654100000,
        .cache_read_tokens = 3547900000,
        .input_tokens = 90500000,
        .output_tokens = 14900000,
        .threads = 78,
        .completed_runs = 815,
        .active_runs = 1,
        .avg_tok_per_sec = 244.7,
        .total_duration_ms = (86 * 60 + 5) * 60000,
        .projects = 4,
        .daily = &.{
            .{ .date = "2026-11-26", .turns = 86, .total_tokens = 320000000, .input_tokens = 11000000, .output_tokens = 1900000, .cache_read_tokens = 307100000 },
            .{ .date = "2026-11-27", .turns = 10, .total_tokens = 35000000, .input_tokens = 1200000, .output_tokens = 200000, .cache_read_tokens = 33600000 },
            .{ .date = "2026-11-29", .turns = 41, .total_tokens = 152000000, .input_tokens = 5000000, .output_tokens = 900000, .cache_read_tokens = 146100000 },
            .{ .date = "2026-11-30", .turns = 89, .total_tokens = 266200000, .input_tokens = 8300000, .output_tokens = 1200000, .cache_read_tokens = 256700000 },
            .{ .date = "2026-12-01", .turns = 78, .total_tokens = 240000000, .input_tokens = 7400000, .output_tokens = 1100000, .cache_read_tokens = 231500000 },
            .{ .date = "2026-12-02", .turns = 123, .total_tokens = 410000000, .input_tokens = 14000000, .output_tokens = 2400000, .cache_read_tokens = 393600000 },
            .{ .date = "2026-12-03", .turns = 45, .total_tokens = 160000000, .input_tokens = 5200000, .output_tokens = 900000, .cache_read_tokens = 153900000 },
            .{ .date = "2026-12-06", .turns = 42, .total_tokens = 155000000, .input_tokens = 4900000, .output_tokens = 850000, .cache_read_tokens = 149250000 },
            .{ .date = "2026-12-07", .turns = 104, .total_tokens = 360000000, .input_tokens = 11500000, .output_tokens = 1800000, .cache_read_tokens = 346700000 },
            .{ .date = "2026-12-08", .turns = 94, .total_tokens = 310000000, .input_tokens = 9600000, .output_tokens = 1500000, .cache_read_tokens = 298900000 },
            .{ .date = "2026-12-09", .turns = 36, .total_tokens = 132000000, .input_tokens = 4100000, .output_tokens = 700000, .cache_read_tokens = 127200000 },
        },
        .hourly_turns = &.{ 8, 2, 0, 0, 0, 0, 0, 0, 0, 12, 4, 2, 0, 0, 0, 16, 42, 68, 52, 22, 18, 28, 34, 41 },
        .weekday_turns = &.{ 140, 96, 118, 84, 34, 18, 42 },
        .by_runtime = &.{
            .{ .runtime = "codex", .threads = 41, .turns = 495, .total_tokens = 1386500000, .input_tokens = 28000000, .cache_read_tokens = 1358500000, .avg_tok_per_sec = 340 },
            .{ .runtime = "claude", .threads = 0, .turns = 0, .total_tokens = 0 },
            .{ .runtime = "agy", .threads = 36, .turns = 350, .total_tokens = 2267600000, .input_tokens = 68000000, .cache_read_tokens = 2199600000, .avg_tok_per_sec = 110 },
            .{ .runtime = "pi", .threads = 0, .turns = 0, .total_tokens = 0 },
            .{ .runtime = "dim", .threads = 1, .turns = 2, .total_tokens = 18800, .avg_tok_per_sec = 71 },
        },
        .by_model = &.{
            .{ .runtime = "agy", .model = "Gemini 4 Neon", .turns = 343, .total_tokens = 2230100000, .input_tokens = 67000000, .cache_read_tokens = 2163100000, .avg_tok_per_sec = 111 },
            .{ .runtime = "codex", .model = "GPT-6.2-Sol", .turns = 442, .total_tokens = 1185800000, .input_tokens = 23700000, .cache_read_tokens = 1162100000, .avg_tok_per_sec = 357 },
            .{ .runtime = "codex", .model = "GPT-6.2-Astra", .turns = 53, .total_tokens = 200600000, .input_tokens = 2000000, .cache_read_tokens = 198600000, .avg_tok_per_sec = 199 },
            .{ .runtime = "agy", .model = "Gemini 4 Carbon", .turns = 7, .total_tokens = 37500000, .input_tokens = 1125000, .cache_read_tokens = 36375000, .avg_tok_per_sec = 66 },
        },
        .by_project = &.{
            .{ .project_id = "p1", .threads = 32, .turns = 322, .total_tokens = 1885500000 },
            .{ .project_id = "p2", .threads = 38, .turns = 359, .total_tokens = 1279400000 },
            .{ .project_id = "p3", .threads = 2, .turns = 18, .total_tokens = 217900000 },
        },
    };
    state.show(.usage);
    a.setView(Fixture.draw, &state);
    try a.frame();
    for (0..35) |_| try a.advance(16);

    // Neighboring providers keep their footer controls aligned.
    const reset_btn = try Fixture.bounds(a, id("usage.reset"));
    const agy_grp = try Fixture.bounds(a, w.childId(id("usage.group"), 1));
    try t.expect(reset_btn.y == agy_grp.y and agy_grp.x > reset_btn.right());

    // Expand reset schedule button (> 6 events) toggles cleanly.
    state.pages[@backingInt(m.SettingsTab.usage)].offset = 240;
    try a.frame();
    try Fixture.click(a, id("usage.schedule.expand"));
    try t.expect(state.usage_schedule_expanded);
    state.pages[@backingInt(m.SettingsTab.usage)].offset = 420;
    try a.frame();
    try Fixture.click(a, id("usage.schedule.expand"));
    try t.expect(!state.usage_schedule_expanded);
    state.pages[@backingInt(m.SettingsTab.usage)].offset = 0;
    try a.frame();

    // Scroll down to Analytics Bento & Leaderboards and verify toggles.
    state.pages[@backingInt(m.SettingsTab.usage)].offset = 920;
    try a.frame();
    for (0..35) |_| try a.advance(16);
    try Fixture.click(a, w.childId(id("usage.days"), 0));
    try t.expectEqual(@as(usize, 0), state.trend_range);
    try Fixture.click(a, w.childId(id("usage.days"), 2));
    try t.expectEqual(@as(usize, 2), state.trend_range);
    try Fixture.click(a, w.childId(id("usage.days"), 1));
    try t.expectEqual(@as(usize, 1), state.trend_range);
    try Fixture.click(a, w.childId(id("usage.unit"), 1));
    try t.expect(state.trend_tokens);
    try Fixture.click(a, w.childId(id("usage.agent.metric"), 1));
    try t.expect(state.usage_agent_sessions);
    try Fixture.click(a, w.childId(id("usage.agent.metric"), 0));
    try t.expect(!state.usage_agent_sessions);

    // Settle animations and verify 0.0 FPS idle invariance.
    for (0..45) |_| try a.advance(16);
    try a.frame();
    try t.expect(!a.frameRequested() and a.ctx.next_wake_at == 0);
}

test "quota links distinguish balance from subscription, reveal the right card once and tolerate removal" {
    const t = std.testing;
    const Fixture = struct {
        fn draw(c: *w.UiContext, r: w.Rect) !void {
            const state: *m.SettingsState = @ptrCast(@alignCast(c.user_data.?));
            _ = try m.paintSettingsModal(c, r, state);
        }
    };
    const a = try ui.tester.Tester.init(t.allocator, 790, 600, true);
    defer a.deinit();
    var state = m.SettingsState.init(t.allocator);
    defer state.deinit();
    const rows = [_]m.protocol.ProviderQuotaInfo{
        .{ .provider_id = "z", .kind = "balance", .balance = "$80" },
        .{ .provider_id = "a", .quota = .{ .note = "a" } },
        .{ .provider_id = "z", .quota = .{ .note = "subscription" } },
        .{ .provider_id = "b", .quota = .{ .note = "b" } },
        .{ .provider_id = "c", .quota = .{ .note = "c" } },
        .{ .provider_id = "d", .quota = .{ .note = "d" } },
    };
    state.data.quotas = &rows;
    state.data.settings.model_providers = &.{ .{ .id = "z" }, .{ .id = "b" } };
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const cards = try cockpitCards(arena.allocator(), &state.data);
    try t.expectEqual(rows.len, cards.len);
    try t.expect(display.same(cards[0].provider, rows[2]));
    try t.expect(display.same(cards[1].provider, rows[3]));
    try t.expect(display.same(cards[cards.len - 1].provider, rows[0]));
    const balance_target = display.target(rows[0]);
    state.show(.usage);
    state.usage_filter = 1;
    state.usage_target = balance_target;
    a.setView(Fixture.draw, &state);
    try a.frame();
    for (0..20) |_| try a.advance(16);
    try t.expect(state.usage_target == null);
    try t.expectEqual(@as(usize, 0), state.usage_filter);
    try t.expectEqual(balance_target, state.usage_highlight.?);
    const page = &state.pages[@backingInt(m.SettingsTab.usage)];
    try t.expect(page.offset > 0);
    const until = state.usage_highlight_until;
    try a.advance(50);
    try t.expectEqual(until, state.usage_highlight_until);
    state.data.quotas = rows[1..];
    try a.frame();
    try t.expect(state.usage_highlight == null);
    try t.expectEqual(@as(f32, 0), page.offset);
    state.usage_target = balance_target;
    try a.frame();
    try t.expect(state.usage_target == null and state.usage_highlight == null);
}
