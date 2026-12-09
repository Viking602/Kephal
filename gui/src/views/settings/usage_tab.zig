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
    const n: f64 = @floatFromInt(count);
    for ([_]f64{ 1e9, 1e6, 1e3 }, [_]m.Str{ "B", "M", "K" }) |unit, suffix| {
        if (n >= unit) return f.fmt("{d:.1}{s}", .{ n / unit, suffix });
    }
    return f.fmt("{d}", .{count});
}

const CockpitCard = struct {
    provider: m.protocol.ProviderQuotaInfo,
    builtin: bool,

    fn hasData(card: CockpitCard) bool {
        const p = card.provider;
        if (p.balance.len > 0 or p.balance_sub.len > 0 or p.@"error".len > 0) return true;
        const q = p.quota orelse return false;
        const buckets = q.buckets orelse &.{};
        return buckets.len > 0 or q.unlimited or q.note.len > 0 or
            (card.builtin and m.equal(p.provider_id, "codex") and q.reset_credits > 0);
    }

    fn merge(card: *CockpitCard, incoming: m.protocol.ProviderQuotaInfo) void {
        const p = &card.provider;
        p.plan = m.fallback(incoming.plan, p.plan);
        p.balance = m.fallback(incoming.balance, p.balance);
        p.balance_sub = m.fallback(incoming.balance_sub, p.balance_sub);
        p.balance_status = m.fallback(incoming.balance_status, p.balance_status);
        p.@"error" = m.fallback(incoming.@"error", p.@"error");
        var q = incoming.quota orelse return;
        if (p.quota) |previous| {
            const buckets = q.buckets orelse &.{};
            if (buckets.len == 0) q.buckets = previous.buckets;
            q.unlimited = q.unlimited or previous.unlimited;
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

fn cockpitCards(allocator: std.mem.Allocator, data: *const m.SettingsData) ![]const CockpitCard {
    var cards: std.ArrayList(CockpitCard) = .empty;
    for (g.runtime_ids, g.runtime_names) |key, name| {
        const rt = g.runtime(data, key) orelse continue;
        const account = rt.Account orelse m.protocol.AccountInfo{};
        if (rt.Quota == null and !account.logged_in) continue;
        try cards.append(allocator, .{ .builtin = true, .provider = .{ .provider_id = key, .provider_name = name, .quota = rt.Quota, .plan = account.plan } });
    }
    for (data.quotas) |provider| {
        const key = quotaProviderKey(provider.provider_id);
        for (cards.items) |*card| {
            if (key.len == 0 or !std.ascii.eqlIgnoreCase(key, quotaProviderKey(card.provider.provider_id))) continue;
            card.merge(provider);
            break;
        } else try cards.append(allocator, .{ .builtin = false, .provider = provider });
    }

    for (cards.items) |card| {
        if (card.hasData()) break;
    } else return cards.items;

    var visible: usize = 0;
    for (cards.items) |card| {
        if (card.builtin and !card.hasData()) continue;
        cards.items[visible] = card;
        visible += 1;
    }
    return cards.items[0..visible];
}

fn findCodexQuota(cards: []const CockpitCard) m.protocol.QuotaInfo {
    for (cards) |card| {
        if (card.builtin and m.equal(card.provider.provider_id, "codex")) {
            return card.provider.quota orelse .{};
        }
    }
    return .{};
}

fn nowSeconds() i64 {
    return std.Io.Clock.real.now(std.Io.Threaded.global_single_threaded.io()).toSeconds();
}

fn normalizeUnixSec(stamp: i64) i64 {
    return if (stamp > 1_000_000_000_000) @divTrunc(stamp, 1000) else stamp;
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
    const inner = r.inset(.all(18));
    const cards = ctx.quota.reset_cards orelse &.{};

    // Header
    try c.icon(.rotate_ccw, rect(inner.x, inner.y + 4, 18, 18), pal.accent);
    const credits_label = try f.fmt("{s} ×{d}", .{ s.local("Credits", "可用重置"), @max(0, ctx.quota.reset_credits) });
    const credits_m = try c.text.measure(credits_label, .{ .px = 11 * c.scale }, 0);
    const credits_w = @min(140, @max(64, @ceil(credits_m.width / c.scale) + 16));
    try c.labelWeight(rect(inner.x + 26, inner.y, inner.w - credits_w - 34, 26), s.local("Reset Codex quota", "重置 Codex 配额"), 16, .semibold, pal.text, false);
    try w.badge(c, rect(inner.right() - credits_w, inner.y + 3, credits_w, 20), credits_label, .accent);

    var y = inner.y + 34;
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
        const max_cards = @min(cards.len, 4);
        for (cards[0..max_cards], 0..) |card, i| {
            const avail = cardAvailable(card, now);
            const active = avail and selected_id.len > 0 and m.equal(card.id, selected_id);
            const row_r = rect(inner.x, y, inner.w, 48);
            const row_in = try c.control(w.childId(id("usage.reset.card"), i), row_r, avail);
            const fill = if (active) pal.accent_surface else if (row_in.hovered and avail) pal.surface_hover else pal.surface;
            const edge = if (active) pal.accent else pal.border_subtle;
            try c.border(row_r, 9, fill, edge, if (active) 1.5 else 1 / c.scale);
            const title = m.fallback(card.title, s.local("Codex Reset Card", "Codex 重置卡"));
            try c.labelWeight(rect(row_r.x + 12, row_r.y + 6, row_r.w - 110, 18), title, 13, .semibold, if (avail) pal.text else pal.text_subtle, false);
            const exp_str = if (card.expires_at > 0) try resetLabel(f, card.expires_at) else s.local("No expiration", "永久有效");
            try c.label(rect(row_r.x + 12, row_r.y + 25, row_r.w - 110, 16), m.fallback(exp_str, card.id), 11.5, pal.text_muted, false);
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
            try w.badge(c, rect(row_r.right() - 88, row_r.y + 14, 76, 20), status_txt, if (active) .accent else if (avail) .success else .neutral);
            if (row_in.clicked and avail) {
                s.setSelectedResetCard(card.id);
                c.requestFrame();
            }
            y += 54;
        }
    } else {
        const empty_r = rect(inner.x, y, inner.w, 44);
        try c.border(empty_r, 9, pal.surface, pal.border_subtle, 1 / c.scale);
        try c.label(empty_r.inset(.symmetric(12, 0)), s.local("Card details unavailable — Codex will pick an available reset card.", "未获取到重置卡明细，将由 Codex 自动选择可用重置卡。"), 12, pal.text_muted, false);
        y += 52;
    }

    const nonce = s.ensureResetNonce();
    try c.labelStyled(rect(inner.x, y, inner.w, 18), try f.fmt("{s}: {s}", .{ s.local("Idempotency key", "幂等键"), nonce }), .{ .px = 10.5, .mono = true, .color = pal.text_subtle });
    y += 22;

    if (s.data.codex_reset_error.len > 0) {
        try c.label(rect(inner.x, y, inner.w, 18), s.data.codex_reset_error, 12, pal.danger, false);
    }

    // Footer buttons
    const foot = rect(inner.x, inner.bottom() - 30, inner.w, 30);
    const ref_lbl = s.local("Refresh", "刷新");
    const refresh_w = @min(120, try l.buttonWidth(c, ref_lbl, .refresh));
    if (try l.glassButton(c, id("usage.reset.refresh"), rect(foot.x, foot.y + 1, refresh_w, 28), ref_lbl, .refresh, !s.data.codex_reset_busy)) {
        try f.emit(.refresh_usage);
    }
    const cancel_lbl = s.tr(.cancel);
    const confirm_lbl = s.local("Confirm reset", "确认重置");
    const cancel_w = @max(72, try l.buttonWidth(c, cancel_lbl, null));
    const confirm_w = @max(112, try l.buttonWidth(c, confirm_lbl, .rotate_ccw));
    if (try l.glassButton(c, id("usage.reset.cancel"), rect(foot.right() - confirm_w - cancel_w - 8, foot.y + 1, cancel_w, 28), cancel_lbl, null, true)) {
        s.clearResetAttempt();
        c.requestFrame();
    }
    const can_confirm = !s.data.codex_reset_busy and ctx.quota.reset_credits > 0 and (cards.len == 0 or available_count > 0);
    if (try l.accentButton(c, id("usage.reset.confirm"), rect(foot.right() - confirm_w, foot.y + 1, confirm_w, 28), confirm_lbl, .rotate_ccw, can_confirm)) {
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
    try p.heading(s.local("Provider quotas", "配额驾驶舱"), null);
    const cockpit = try cockpitCards(c.temp(), &s.data);
    if (cockpit.len == 0) try p.note(s.local("Quota data unavailable", "暂未获取到实时配额数据"));
    const cols: usize = if (p.body.w >= 900) 3 else if (p.body.w >= 560) 2 else 1;
    var i: usize = 0;
    while (i < cockpit.len) : (i += cols) {
        var bottom = p.y;
        for (cockpit[i..@min(i + cols, cockpit.len)], 0..) |entry, j| {
            var card = p.*;
            card.body = l.column(p.body, j, cols, 12);
            try quotaCard(&card, entry.provider, entry.builtin);
            try card.endSection();
            bottom = @max(bottom, card.y);
        }
        p.y = bottom;
    }

    // 7-day quota reset timeline bar (only when any bucket has a future reset timestamp)
    try resetTimeline(p, cockpit);

    try p.heading(s.local("Usage telemetry", "用量统计"), null);
    const stats = s.data.usage_stats;
    const values = if (stats) |v| [4]m.Str{
        try tokenCount(f, v.total_tokens),
        try f.fmt("{s} · {s}", .{ try tokenCount(f, v.input_tokens), try tokenCount(f, v.output_tokens) }),
        try tokenCount(f, v.cache_read_tokens),
        try f.fmt("{d} · {d}", .{ v.threads, v.completed_runs }),
    } else [4]m.Str{ "—", "—", "—", "—" };
    const labels = [_]m.Str{ s.local("Total tokens", "累计 Token"), s.local("Input · Output", "输入 · 输出"), s.local("Cache reads", "缓存命中"), s.local("Sessions · Turns", "会话 · 轮次") };
    const kpi_cols: usize = if (p.body.w >= 620) 4 else if (p.body.w >= 280) 2 else 1;
    var row: w.Rect = undefined;
    for (labels, values, [_]w.IconId{ .coins, .activity, .database, .message_square }, 0..) |label, value, icon, j| {
        if (j % kpi_cols == 0) row = p.row(84);
        const tile = l.column(row, j % kpi_cols, kpi_cols, 10);
        try l.glassCard(c, tile);
        const inner = tile.inset(.symmetric(14, 9));
        const emblem = rect(inner.right() - 26, inner.y, 26, 26);
        try c.border(emblem, 8, c.palette.accent_surface, alpha(c.palette.accent, 0.2), 1 / c.scale);
        try c.icon(icon, l.centered(emblem, 13, 13), c.palette.accent);
        try c.labelWeight(rect(inner.x, inner.y, inner.w - 30, 26), label, 12, .medium, c.palette.text_muted, false);
        try c.labelWeight(rect(inner.x, inner.y + 29, inner.w, 32), value, 22, .semibold, c.palette.text, false);
    }
    var windows: std.ArrayList(m.Str) = .empty;
    for (s.data.usage, [_]m.Str{ s.local("Today", "今日"), s.local("7 days", "近 7 天"), s.local("30 days", "近 30 天") }) |summary, period| {
        if (summary) |v| try windows.append(c.temp(), try f.fmt("{s}  {d} {s}{s}", .{ period, v.tokens, s.local("tokens", "Token"), if (v.cost_usd) |cost| try f.fmt(" · ${d:.2}", .{cost}) else "" }));
    }
    if (windows.items.len > 0) try p.note(try std.mem.join(c.temp(), "     ·     ", windows.items));

    if (stats) |v| {
        if (v.by_runtime) |items| if (items.len > 0) {
            try p.section(s.local("By runtime", "按智能体分布"));
            var total: f32 = 0;
            for (items) |item| total += l.num(@max(0, item.total_tokens));
            for (items, 0..) |item, idx| {
                const bar = try p.flatRow(item.runtime, "", @min(240, p.body.w * 0.5), 22, idx + 1 < items.len);
                const track = bar.inset(.{ .right = 50, .top = 7, .bottom = 9 });
                const pct = l.num(@max(0, item.total_tokens)) / @max(total, 1);
                try c.box(track, 3, c.palette.border_subtle);
                try c.box(rect(track.x, track.y, track.w * pct, track.h), 3, c.palette.accent);
                try l.numericLabel(c, rect(bar.right() - 46, bar.y, 46, 22), try f.fmt("{d}%", .{@as(u8, @intFromFloat(@round(100 * pct)))}), 12, c.palette.text_muted);
            }
        };

        // 14/30d token trend bar chart
        if (v.daily) |days| if (days.len > 0) try dailyTrendChart(p, days);

        // 24-hour & weekday activity rhythm heatbars
        const hourly = v.hourly_turns orelse &.{};
        const weekday = v.weekday_turns orelse &.{};
        if (hourly.len > 0 or weekday.len > 0) try activityRhythm(p, hourly, weekday);

        // Top Models & Top Projects ranking tables
        if (v.by_model) |models| if (models.len > 0) try topModelsTable(p, models);
        if (v.by_project) |projs| if (projs.len > 0) try topProjectsTable(p, projs);
    }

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
            .radius = 16,
            .content = resetModalBody,
        });
        if (res.dismissed and f.actions.items.len == before_actions) s.clearResetAttempt();
    }
}

fn resetTimeline(p: *Pane, cockpit: []const CockpitCard) !void {
    const f = p.f;
    const c = f.c;
    const s = f.s;
    const now = nowSeconds();
    const span_sec: i64 = 7 * 86400;
    const Event = struct { label: m.Str, frac: f32, resets_at: i64 };
    var events: std.ArrayList(Event) = .empty;
    for (cockpit) |card| {
        const q = card.provider.quota orelse continue;
        for (q.buckets orelse &.{}) |b| {
            const ts = normalizeUnixSec(b.resets_at);
            if (ts <= now or ts > now + span_sec) continue;
            const frac = @as(f32, @floatFromInt(ts - now)) / @as(f32, @floatFromInt(span_sec));
            const label = try f.fmt("{s} · {s}", .{ m.fallback(card.provider.provider_name, card.provider.provider_id), try windowLabel(f, b) });
            try events.append(c.temp(), .{ .label = label, .frac = std.math.clamp(frac, 0.02, 0.98), .resets_at = ts });
        }
    }
    if (events.items.len == 0) return;
    try p.section(s.local("7-day quota reset schedule", "未来 7 天配额重置日程"));
    const rail_r = p.row(36);
    if (!rail_r.intersect(p.view).isEmpty()) {
        const track = rect(rail_r.x, rail_r.y + 8, rail_r.w, 6);
        try c.box(track, 3, c.palette.border_subtle);
        for (0..8) |day| {
            const x = track.x + track.w * l.num(day) / 7;
            try c.box(rect(x, track.y - 2, 1, 10), 0, c.palette.border_strong);
            const lbl = if (day == 0) s.local("Now", "现在") else try f.fmt("+{d}d", .{day});
            try c.label(rect(@max(rail_r.x, x - 14), rail_r.y + 18, 34, 16), lbl, 10.5, c.palette.text_subtle, false);
        }
        for (events.items) |ev| {
            const mx = track.x + track.w * ev.frac;
            try c.box(rect(mx - 4, track.y - 1, 8, 8), 4, c.palette.accent);
        }
    }
    for (events.items[0..@min(events.items.len, 6)]) |ev| {
        try p.pair(ev.label, try resetLabel(f, ev.resets_at));
    }
}

fn dailyTrendChart(p: *Pane, days: []const m.protocol.UsageDayBucket) !void {
    const f = p.f;
    const c = f.c;
    const s = f.s;
    const count = @min(days.len, 30);
    const slice = days[days.len - count ..];
    try p.section(try f.fmt("{s} ({d}{s})", .{ s.local("Token trend", "Token 趋势"), count, s.local("d", " 天") }));
    const chart = p.row(92);
    if (chart.intersect(p.view).isEmpty()) return;
    var max_tok: i64 = 1;
    for (slice) |d| max_tok = @max(max_tok, d.total_tokens);
    const plot = rect(chart.x, chart.y + 6, chart.w, 64);
    const gap: f32 = if (count > 20) 3 else 5;
    const bw = @max(4, (plot.w - gap * l.num(count - 1)) / l.num(count));
    for (slice, 0..) |d, idx| {
        const frac = @as(f32, @floatFromInt(@max(0, d.total_tokens))) / @as(f32, @floatFromInt(max_tok));
        const h = @max(3, plot.h * frac);
        const bx = plot.x + l.num(idx) * (bw + gap);
        try c.box(rect(bx, plot.bottom() - h, bw, h), @min(3, bw / 2), if (idx + 1 == count) c.palette.accent else alpha(c.palette.accent, 0.55));
    }
    try c.label(rect(chart.x, plot.bottom() + 4, chart.w * 0.4, 16), slice[0].date, 10.5, c.palette.text_subtle, false);
    try c.labelStyled(rect(chart.x + chart.w * 0.4, plot.bottom() + 4, chart.w * 0.6, 16), try f.fmt("{s} {s} · {s}", .{ s.local("Peak", "峰值"), try tokenCount(f, max_tok), slice[count - 1].date }), .{ .px = 10.5, .color = c.palette.text_subtle, .align_x = .right });
}

fn activityRhythm(p: *Pane, hourly: []const i64, weekday: []const i64) !void {
    const f = p.f;
    const c = f.c;
    const s = f.s;
    try p.section(s.local("Activity rhythm", "活跃节律"));
    if (hourly.len > 0) {
        const n = @min(hourly.len, 24);
        var max_v: i64 = 1;
        for (hourly[0..n]) |v| max_v = @max(max_v, v);
        try p.note(s.local("24-hour distribution", "24 小时活跃分布"));
        const r = p.row(38);
        if (!r.intersect(p.view).isEmpty()) {
            const gap: f32 = 3;
            const cw = @max(4, (r.w - gap * l.num(n - 1)) / l.num(n));
            for (hourly[0..n], 0..) |v, idx| {
                const intensity = @as(f32, @floatFromInt(@max(0, v))) / @as(f32, @floatFromInt(max_v));
                const tile = rect(r.x + l.num(idx) * (cw + gap), r.y, cw, 18);
                try c.box(tile, 3, if (v <= 0) c.palette.border_subtle else alpha(c.palette.accent, 0.18 + 0.82 * intensity));
                if (idx % 6 == 0) try c.label(rect(tile.x, tile.bottom() + 2, 26, 14), try f.fmt("{d:0>2}h", .{idx}), 10, c.palette.text_subtle, false);
            }
        }
    }
    if (weekday.len > 0) {
        const n = @min(weekday.len, 7);
        var max_v: i64 = 1;
        for (weekday[0..n]) |v| max_v = @max(max_v, v);
        const names_en = [_]m.Str{ "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" };
        const names_zh = [_]m.Str{ "周日", "周一", "周二", "周三", "周四", "周五", "周六" };
        const r = p.row(36);
        if (!r.intersect(p.view).isEmpty()) {
            for (weekday[0..n], 0..) |v, idx| {
                const cell = l.column(r, idx, n, 6);
                const intensity = @as(f32, @floatFromInt(@max(0, v))) / @as(f32, @floatFromInt(max_v));
                try c.box(rect(cell.x, cell.y, cell.w, 16), 4, if (v <= 0) c.palette.border_subtle else alpha(c.palette.primary, 0.18 + 0.82 * intensity));
                try c.label(rect(cell.x, cell.y + 18, cell.w, 16), s.local(names_en[idx], names_zh[idx]), 10.5, c.palette.text_muted, true);
            }
        }
    }
}

fn topModelsTable(p: *Pane, models: []const m.protocol.ModelUsageStat) !void {
    const f = p.f;
    const s = f.s;
    try p.section(s.local("Top models", "热门模型"));
    const limit = @min(models.len, 8);
    for (models[0..limit]) |item| {
        const label = try f.fmt("{s} · {s}", .{ m.fallback(item.model, "—"), m.fallback(item.runtime, "—") });
        const right = try f.fmt("{s} · {d} {s}", .{ try tokenCount(f, item.total_tokens), item.turns, s.local("turns", "轮") });
        try p.pair(label, right);
    }
}

fn topProjectsTable(p: *Pane, projects: []const m.protocol.ProjectUsageStat) !void {
    const f = p.f;
    const s = f.s;
    try p.section(s.local("Top projects", "活跃项目"));
    const limit = @min(projects.len, 8);
    for (projects[0..limit]) |item| {
        var name = item.project_id;
        for (s.data.projects) |proj| {
            if (m.equal(proj.ID, item.project_id)) {
                name = m.fallback(proj.Name, proj.Path);
                break;
            }
        }
        const right = try f.fmt("{s} · {d} {s}", .{ try tokenCount(f, item.total_tokens), item.turns, s.local("turns", "轮") });
        try p.pair(m.fallback(name, "—"), right);
    }
}

fn remaining(bucket: m.protocol.QuotaBucket) f32 {
    return @floatCast(std.math.clamp(100 - bucket.used_percent, 0, 100));
}

fn quotaInk(pal: ui.theme.Palette, pct: f32) w.Color {
    return if (pct >= 50) pal.success else if (pct >= 20) pal.warning else pal.danger;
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

fn windowLabel(f: *m.Frame, b: m.protocol.QuotaBucket) !m.Str {
    if (b.window_minutes <= 0) return m.fallback(b.label, m.fallback(b.id, f.s.local("Quota", "配额")));
    const minutes = b.window_minutes;
    const span = if (@rem(minutes, 1440) == 0)
        try f.fmt("{d}d", .{@divTrunc(minutes, 1440)})
    else if (@rem(minutes, 60) == 0)
        try f.fmt("{d}h", .{@divTrunc(minutes, 60)})
    else
        try f.fmt("{d}m", .{minutes});
    if (b.label.len == 0 or m.equal(span, b.label)) return span;
    return f.fmt("{s} · {s}", .{ b.label, span });
}

fn quotaCard(p: *Pane, provider: m.protocol.ProviderQuotaInfo, builtin: bool) !void {
    const f = p.f;
    const c = f.c;
    const s = f.s;
    const quota = provider.quota orelse m.protocol.QuotaInfo{};
    const buckets = quota.buckets orelse &.{};
    const pal = c.palette;
    const track = alpha(pal.text_subtle, 0.18);
    try p.beginSection();
    const header = p.row(52);
    if (!header.intersect(p.view).isEmpty()) {
        const gauge = rect(header.right() - 46, header.y + 3, 46, 46);
        var tightest: f32 = 100;
        for (buckets) |bucket| tightest = @min(tightest, remaining(bucket));
        const ink = if (buckets.len > 0) quotaInk(pal, tightest) else pal.text_muted;
        const center = if (buckets.len > 0) try f.fmt("{d}%", .{@as(u8, @intFromFloat(@round(tightest)))}) else if (quota.unlimited) "∞" else "—";
        try ui.kubai_motion.paintArcGauge(c, gauge, 4, if (buckets.len > 0) tightest else 0, ink, track);
        try l.numericLabel(c, gauge, center, 13, ink);
        const name = m.fallback(provider.provider_name, provider.provider_id);
        const key = m.fallback(provider.provider_id, name);
        try c.agentTile(key, rect(header.x, header.y + 13, 26, 26), false);
        const title = header.inset(.{ .left = 34, .right = 52 });
        try c.labelWeight(rect(title.x, title.y, title.w, if (provider.plan.len > 0) 27 else 52), name, 15, .semibold, pal.text, false);
        if (provider.plan.len > 0) {
            const size = try c.text.measure(provider.plan, .{ .px = 11 * c.scale }, 0);
            try w.badge(c, rect(title.x, title.y + 29, @min(title.w, 14 + size.width / c.scale), 19), provider.plan, .accent);
        }
    }
    if (builtin and m.equal(provider.provider_id, "codex") and quota.reset_credits > 0) {
        if (try l.settingsGlassButton(c, id("usage.reset"), p.row(28), s.local("Reset Codex quota", "重置 Codex 配额"), .refresh, !s.data.codex_reset_busy)) {
            _ = s.ensureResetNonce();
            s.confirm_reset_open = true;
            c.requestFrame();
        }
    }
    for (buckets) |bucket| {
        const reset = try resetLabel(f, bucket.resets_at);
        const below = reset.len > 0 and p.body.w < 290;
        const row = p.row(if (below) 48 else 30);
        if (row.intersect(p.view).isEmpty()) continue;
        const pct = remaining(bucket);
        const ink = quotaInk(pal, pct);
        const meta: f32 = if (below or reset.len == 0) 0 else 102;
        try c.label(rect(row.x, row.y, row.w - meta - 48, 20), try windowLabel(f, bucket), 12, pal.text, false);
        if (reset.len > 0) try c.labelStyled(if (below) rect(row.x, row.y + 30, row.w, 18) else rect(row.right() - meta - 48, row.y, meta, 20), reset, .{ .px = 11, .color = pal.text_muted, .align_x = if (below) .left else .right });
        try l.numericLabel(c, rect(row.right() - 42, row.y, 42, 20), try f.fmt("{d}%", .{@as(u8, @intFromFloat(@round(pct)))}), 12, ink);
        const bar = rect(row.x, row.y + 23, row.w, 5);
        try c.box(bar, 2.5, track);
        try c.box(rect(bar.x, bar.y, bar.w * pct / 100, bar.h), 2.5, ink);
    }
    if (provider.balance.len > 0) {
        try p.note(provider.balance);
        if (provider.balance_status.len > 0) {
            // Balance progress indicator (height 6 so it stays distinct from 5px quota buckets)
            const br = p.row(8);
            if (!br.intersect(p.view).isEmpty()) {
                const ok = std.ascii.eqlIgnoreCase(provider.balance_status, "ok") or std.ascii.eqlIgnoreCase(provider.balance_status, "active");
                const low = std.ascii.eqlIgnoreCase(provider.balance_status, "low") or std.ascii.eqlIgnoreCase(provider.balance_status, "warning");
                const frac: f32 = if (ok) 0.85 else if (low) 0.25 else 0.5;
                try c.box(rect(br.x, br.y + 1, br.w, 6), 3, track);
                try c.box(rect(br.x, br.y + 1, br.w * frac, 6), 3, c.palette.accent);
            }
        }
    }
    for ([_]m.Str{ provider.balance_sub, quota.note, provider.@"error" }) |note| if (note.len > 0) try p.note(note);
}
