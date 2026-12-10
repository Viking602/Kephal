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
    for ([_]f64{ 1e6, 1e3 }, [_]m.Str{ "M", "K" }) |unit, suffix| {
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
        return buckets.len > 0 or q.unlimited or q.credits.len > 0 or q.note.len > 0 or
            (isCodex(card) and q.reset_credits > 0);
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
        const list = rect(inner.x, y, inner.w, @min(l.num(cards.len) * 63 - 5, @max(0, @min(286, r.h - 186))));
        var pane = try l.Pane.begin(f, list, list.w, id("usage.reset.cards"), &s.reset_scroll);
        defer pane.restore();
        for (cards, 0..) |card, i| {
            const avail = cardAvailable(card, now);
            const active = avail and selected_id.len > 0 and m.equal(card.id, selected_id);
            const row_r = pane.spacedRow(58, 5);
            if (row_r.intersect(list).isEmpty()) continue;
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
        }
        try pane.finish();
        y = list.bottom() + 5;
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
    const cockpit = try cockpitCards(c.temp(), &s.data);
    const now = nowSeconds();
    const today = LocalTime.from(now) orelse return error.InvalidLocalTime;
    try cockpitDeck(p, cockpit, now, today);
    try resetSchedule(p, cockpit, now, today);
    try telemetry(p);
    const stats = s.data.usage_stats;
    const days: []const m.protocol.UsageDayBucket = if (stats) |v| v.daily orelse &.{} else &.{};
    // Some older snapshots only carry aggregate periods.
    if (days.len == 0) {
        var windows: std.ArrayList(m.Str) = .empty;
        for (s.data.usage, [_]m.Str{ s.local("Today", "今日"), s.local("7 days", "近 7 天"), s.local("30 days", "近 30 天") }) |summary, period| {
            if (summary) |v| try windows.append(c.temp(), try f.fmt("{s}  {d} {s}{s}", .{ period, v.tokens, s.local("tokens", "令牌"), if (v.cost_usd) |cost| try f.fmt(" · ${d:.2}", .{cost}) else "" }));
        }
        if (windows.items.len > 0) try p.note(try std.mem.join(c.temp(), "     ·     ", windows.items));
    }

    if (stats) |v| {
        // 14/30d token trend bar chart
        if (days.len > 0) try dailyTrendChart(p, days);

        // 24-hour & weekday activity rhythm heatbars
        const hourly = v.hourly_turns orelse &.{};
        const weekday = v.weekday_turns orelse &.{};
        if (hourly.len > 0 or weekday.len > 0) try activityRhythm(p, hourly, weekday);

        if (v.by_runtime) |items| if (items.len > 0) {
            try p.section(s.local("By runtime", "按智能体分布"));
            var total: f32 = 0;
            for (items) |item| total += l.num(@max(0, item.total_tokens));
            for (items) |item| {
                const row = p.spacedRow(28, 0);
                if (row.intersect(p.view).isEmpty()) continue;
                const width = @min(200, row.w * 0.32);
                const track = rect(row.right() - 48 - width, row.y + 12, width, 4);
                const pct = l.num(@max(0, item.total_tokens)) / @max(total, 1);
                try c.label(rect(row.x, row.y, track.x - row.x - 8, row.h), item.runtime, 12.5, c.palette.text, false);
                try progress(c, track, pct * 100, c.palette.accent);
                try l.numericLabel(c, rect(row.right() - 42, row.y, 42, row.h), try percent(f, pct * 100), 12, c.palette.text_muted);
            }
        };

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
            .dialog_material = true,
            .content = resetModalBody,
        });
        if (res.dismissed and f.actions.items.len == before_actions) s.clearResetAttempt();
    }
}

fn dailyTrendChart(p: *Pane, days: []const m.protocol.UsageDayBucket) !void {
    const f = p.f;
    const c = f.c;
    const s = f.s;
    if (days.len == 0) return;
    const range = try p.segment(id("usage.days"), s.local("Period", "时段"), &.{ "7d", "14d", "30d" }, s.trend_range);
    if (range) |index| s.trend_range = index;
    if (try p.segment(id("usage.unit"), s.local("Measure", "统计指标"), &.{ s.local("Turns", "轮次"), s.local("Tokens", "Token") }, @intFromBool(s.trend_tokens))) |index| s.trend_tokens = index == 1;
    const ranges = [_]usize{ 7, 14, 30 };
    const count = @min(days.len, ranges[s.trend_range]);
    const slice = days[days.len - count ..];
    try p.section(try f.fmt("{s} ({d}{s})", .{ s.local("Daily activity", "每日活跃度"), count, s.local("d", " 天") }));
    const chart = p.row(92);
    if (chart.intersect(p.view).isEmpty()) return;
    var max_tok: i64 = 1;
    var total: f32 = 0;
    for (slice) |d| {
        const v = if (s.trend_tokens) d.total_tokens else d.turns;
        max_tok = @max(max_tok, v);
        total += l.num(@max(0, v));
    }
    const plot = rect(chart.x, chart.y + 6, chart.w, 64);
    const gap: f32 = if (count > 20) 3 else 5;
    const bw = @max(1, (plot.w - gap * l.num(count - 1)) / l.num(count));
    var hovered: ?usize = null;
    for (slice, 0..) |d, idx| {
        const frac = @as(f32, @floatFromInt(@max(0, if (s.trend_tokens) d.total_tokens else d.turns))) / @as(f32, @floatFromInt(max_tok));
        const item_id = m.keyed(id("usage.trend.bar"), d.date);
        const entry = try c.memory(item_id);
        if (!entry.flag) {
            entry.flag = true;
            entry.stamp = c.now + l.num(idx) * 0.012;
        }
        const age = std.math.clamp((c.now - entry.stamp) / 0.28, 0, 1);
        const reveal: f32 = if (c.scheduler.reduce_motion or c.instant_transition) 1 else @floatCast(1 - std.math.pow(f64, 1 - age, 3));
        if (reveal < 1 and !c.paused()) {
            if (c.now < entry.stamp) c.scheduleWake(entry.stamp - c.now) else c.animate();
        }
        const h = @max(2, plot.h * frac * reveal);
        const bx = plot.x + l.num(idx) * (bw + gap);
        try c.region(item_id, rect(bx, plot.y, bw, plot.h), false, .default);
        if (c.hovered == item_id) hovered = idx;
        try c.box(rect(bx, plot.bottom() - h, bw, h), @min(3, bw / 2), if (idx + 1 == count) c.palette.accent else alpha(c.palette.accent, 0.55));
    }
    const average = plot.bottom() - plot.h * total / l.num(count) / l.num(max_tok);
    var dash = plot.x;
    while (dash < plot.right()) : (dash += 7) try c.box(rect(dash, average, @min(4, plot.right() - dash), 1), 0, c.palette.text_muted);
    if (hovered) |idx| {
        const d = slice[idx];
        try c.labelWeight(rect(chart.x, plot.bottom() + 4, chart.w, 18), try f.fmt("{s} · {d}", .{ d.date, if (s.trend_tokens) d.total_tokens else d.turns }), 12, .medium, c.palette.text, true);
        return;
    }
    try c.label(rect(chart.x, plot.bottom() + 4, chart.w * 0.4, 16), slice[0].date, 12, c.palette.text_subtle, false);
    try c.labelStyled(rect(chart.x + chart.w * 0.4, plot.bottom() + 4, chart.w * 0.6, 16), try f.fmt("{s} {s} · {s}", .{ s.local("Peak", "峰值"), try tokenCount(f, max_tok), slice[count - 1].date }), .{ .px = 12, .color = c.palette.text_subtle, .align_x = .right });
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
            const gap: f32 = 2;
            const cw = @max(4, (r.w - gap * l.num(n - 1)) / l.num(n));
            for (hourly[0..n], 0..) |v, idx| {
                const intensity = @as(f32, @floatFromInt(@max(0, v))) / @as(f32, @floatFromInt(max_v));
                const tile = rect(r.x + l.num(idx) * (cw + gap), r.y + 26 - @max(2, 26 * intensity), cw, @max(2, 26 * intensity));
                try c.box(tile, 3, if (v <= 0) c.palette.border_subtle else alpha(c.palette.accent, 0.18 + 0.82 * intensity));
                if (idx % 6 == 0) try c.label(rect(tile.x, tile.bottom() + 2, 26, 14), try f.fmt("{d:0>2}h", .{idx}), 12, c.palette.text_subtle, false);
            }
        }
    }
    if (weekday.len > 0) {
        const n = @min(weekday.len, 7);
        var max_v: i64 = 1;
        for (weekday[0..n]) |v| max_v = @max(max_v, v);
        const r = p.row(36);
        if (!r.intersect(p.view).isEmpty()) {
            for (weekday[0..n], 0..) |v, idx| {
                const cell = l.column(r, idx, n, 4);
                const intensity = @as(f32, @floatFromInt(@max(0, v))) / @as(f32, @floatFromInt(max_v));
                try c.box(rect(cell.x, cell.y + 26 - @max(2, 26 * intensity), cell.w, @max(2, 26 * intensity)), 4, if (v <= 0) c.palette.border_subtle else alpha(c.palette.primary, 0.18 + 0.82 * intensity));
                try c.label(rect(cell.x, cell.y + 28, cell.w, 16), weekdayName(s, idx), 12, c.palette.text_muted, true);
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
        try tableRow(p, label, right);
    }
}

fn topProjectsTable(p: *Pane, projects: []const m.protocol.ProjectUsageStat) !void {
    const f = p.f;
    const s = f.s;
    try p.section(s.local("Top projects", "活跃项目"));
    const limit = @min(projects.len, 8);
    for (projects[0..limit]) |item| {
        const name = projectName(s, item.project_id);
        const right = try f.fmt("{s} · {d} {s}", .{ try tokenCount(f, item.total_tokens), item.turns, s.local("turns", "轮") });
        try tableRow(p, name, right);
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

fn progress(c: *w.UiContext, r: w.Rect, pct: f32, color: w.Color) !void {
    try c.box(r, r.h / 2, alpha(c.palette.text_subtle, 0.16));
    if (pct > 0) try c.box(rect(r.x, r.y, r.w * pct / 100, r.h), r.h / 2, color);
}

const Pill = struct {
    label: m.Str,
    tint: ?w.Color = null,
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
        const fg = if (v.enabled) v.tint orelse c.palette.text_muted else c.palette.text_subtle;
        const bg = if (v.tint != null) alpha(fg, if (hit.hovered) 0.19 else 0.10) else if (hit.hovered) c.palette.surface_hover else l.glassTint(c.palette, 0.44, 0.34);
        const edge = if (hit.focused and c.focus_visible) c.palette.focus else if (v.tint != null) alpha(fg, 0.24) else c.palette.border_subtle;
        try c.border(r, r.h / 2, bg, edge, 1 / c.scale);
        var label_r = r.inset(.symmetric(5, 0));
        if (v.dot) {
            try c.box(rect(label_r.x + 2, r.y + (r.h - 4) / 2, 4, 4), 2, fg);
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

fn segmentWidth(c: *w.UiContext, options: []const m.Str) !f32 {
    var width: f32 = 4;
    for (options) |label| width += 16 + try textWidth(c, label, 11.5, .medium);
    return width;
}

fn segment(c: *w.UiContext, key: u64, r: w.Rect, options: []const m.Str, value: usize) !usize {
    if (r.intersect(c.layer.clip).isEmpty()) return value;
    try c.border(r, r.h / 2, l.glassTint(c.palette, 0.44, 0.34), c.palette.border_subtle, 1 / c.scale);
    const fit = (r.w - 4) / @max(1, try segmentWidth(c, options) - 4);
    var x = r.x + 2;
    var selected = value;
    for (options, 0..) |label, i| {
        const tile = rect(x, r.y + 2, fit * (16 + try textWidth(c, label, 11.5, .medium)), r.h - 4);
        const hit = try c.control(w.childId(key, i), tile, true);
        if (i == value or hit.hovered or (hit.focused and c.focus_visible)) {
            try c.border(tile, tile.h / 2, if (i == value) c.palette.surface_raised else c.palette.surface_hover, if (hit.focused and c.focus_visible) c.palette.focus else c.palette.border_subtle, 1 / c.scale);
        }
        try c.labelWeight(tile, label, 11.5, .medium, if (i == value) c.palette.text else c.palette.text_muted, true);
        if (hit.clicked) {
            selected = i;
            c.requestFrame();
        }
        x = tile.right();
    }
    return selected;
}

fn cockpitHeader(p: *Pane, cards: []const CockpitCard) !void {
    const c = p.f.c;
    const s = p.f.s;
    const title = s.local("Quota cockpit", "配额驾驶舱");
    const categories = [_]m.Str{ s.local("All", "全部"), s.local("Subscription agents", "订阅 Agent"), s.local("Model providers", "模型供应商") };
    const modes = [_]m.Str{ s.local("Dashboard", "仪表盘"), s.local("Compact", "紧凑") };
    const cat_w = @min(p.body.w, try segmentWidth(c, &categories));
    const mode_w = @min(p.body.w, try segmentWidth(c, &modes));
    const count = Pill{ .label = try p.f.fmt("{d}", .{cards.len}) };
    var low: usize = 0;
    for (cards) |card| {
        for (cardBuckets(card)) |b| if (remaining(b) < 25) {
            low += 1;
            break;
        };
    }
    const warning = Pill{ .label = try p.f.fmt("• {d}{s}", .{ low, s.local(" low", " 项偏低") }), .tint = c.palette.warning };
    const name_w = try textWidth(c, title, 12, .semibold);
    const count_w = try count.width(c);
    const low_w = if (low > 0) try warning.width(c) + 5 else 0;
    const controls_w = cat_w + mode_w + 6;
    const separate = name_w + count_w + low_w + controls_w + 20 > p.body.w;
    var row = p.spacedRow(26, if (separate) 4 else 8);
    try c.labelWeight(rect(row.x, row.y, name_w, row.h), title, 12, .semibold, c.palette.text_muted, false);
    const count_r = rect(row.x + name_w + 6, row.y + 3, count_w, 20);
    _ = try count.paint(c, count_r);
    if (low > 0) _ = try warning.paint(c, rect(count_r.right() + 5, count_r.y, low_w - 5, 20));
    if (separate) row = p.row(26);
    const wrap = controls_w > row.w;
    const x = if (separate) row.x else row.right() - controls_w;
    s.usage_filter = try segment(c, id("usage.filter"), rect(x, row.y, cat_w, 26), &categories, s.usage_filter);
    if (wrap) row = p.row(26);
    s.usage_compact = (try segment(c, id("usage.view"), rect(if (wrap) row.x else x + cat_w + 6, row.y, mode_w, 26), &modes, @intFromBool(s.usage_compact))) == 1;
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
    const pct = minimum orelse return .{ .label = s.local("No data", "暂无数据"), .tint = p.text_subtle };
    if (pct <= 1) return .{ .label = s.local("Depleted", "已耗尽"), .tint = p.danger };
    if (pct <= 30) return .{ .label = s.local("Running low", "偏紧"), .tint = p.warning };
    if (pct <= 60) return .{ .label = s.local("Steady", "平稳"), .tint = p.accent };
    return .{ .label = s.local("Healthy", "充裕"), .tint = p.success };
}

fn providerHeader(f: *m.Frame, r: w.Rect, card: CockpitCard, minimum: ?f32) !void {
    const c = f.c;
    const provider = card.provider;
    const status = quotaStatus(f.s, c.palette, provider, minimum);
    const sw = try status.width(c);
    _ = try status.paint(c, rect(r.right() - sw, r.y + 3, sw, 20));
    try c.runtimeBrand(brandKey(provider), rect(r.x, r.y + 4, 18, 18), null);
    const name = providerName(provider);
    const text = r.inset(.{ .left = 24, .right = sw + 5 });
    const nw = @min(text.w, try textWidth(c, name, 13, .semibold));
    try c.labelWeight(rect(text.x, text.y, nw, text.h), name, 13, .semibold, c.palette.text, false);
    try c.label(text.inset(.{ .left = nw + 5 }), provider.plan, 11.5, c.palette.text_muted, false);
}

fn drawDial(f: *m.Frame, key: u64, slot: w.Rect, b: Bucket, count: usize, now: i64, today: LocalTime) !void {
    const c = f.c;
    const small = count == 3;
    const size: f32 = @min(slot.w, if (small) @as(f32, 64) else 74);
    const dial = rect(slot.x + (slot.w - size) / 2, slot.y + (74 - size) / 2, size, size);
    const target = remaining(b);
    const mem = try c.memory(key);
    if (mem.tween == null) mem.tween = .init(0, target, 0.42, .easeOutCubic) else if (mem.tween.?.to != target) mem.tween.?.retarget(target, 0.36, .easeInOut);
    const tw = &mem.tween.?;
    if (c.scheduler.reduce_motion or c.instant_transition) tw.snap() else if (!c.paused() and tw.step(c.dt)) c.animate();
    const pct: f32 = @floatCast(tw.value);
    const ink = quotaInk(c.palette, pct);
    try ui.kubai_motion.paintArcGauge(c, dial, if (small) 5 else 5.5, pct, ink, alpha(c.palette.text_subtle, 0.17));
    const cy = dial.y + size / 2;
    const number = rect(dial.x, cy - 15, size, 22);
    const pixels = c.pixels(number);
    var digits = try c.text.layoutLines(c.temp(), try percent(f, pct), .{ .px = (if (small) @as(f32, 15) else 17) * c.scale, .weight = .bold, .tnum = true }, pixels[2], .none, true);
    defer digits.deinit();
    try digits.emitGlyphs(c.scene, pixels[0] + (pixels[2] - digits.metrics.width) / 2, pixels[1] + (pixels[3] - digits.line_height) / 2, c.palette.text);
    try c.label(rect(dial.x + 4, cy + 5, size - 8, 14), try windowLabel(f, b), 10, c.palette.text_muted, true);
    const stamp = normalizeUnixSec(b.resets_at);
    if (LocalTime.from(stamp)) |t| {
        const date = try t.milestone(f, today);
        const eta = try countdown(f, stamp, now);
        const both = try f.fmt("{s} · {s}", .{ date, eta });
        const caption = rect(slot.x, slot.y + 74, slot.w, 15);
        if (try textWidth(c, both, 10.5, .regular) <= slot.w) {
            try c.label(caption, both, 10.5, c.palette.text_muted, true);
        } else {
            try c.label(caption, date, 10.5, c.palette.text_muted, true);
            try c.label(rect(slot.x, caption.bottom(), slot.w, 14), eta, 10.5, c.palette.text_muted, true);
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

fn creditFooter(f: *m.Frame, r: w.Rect, card: CockpitCard) !void {
    const c = f.c;
    const s = f.s;
    const balance = Pill{ .label = try balanceLabel(f, card) };
    const credits = if (card.provider.quota) |q| q.reset_credits else 0;
    const action = Pill{ .label = if (s.language() == .en) try f.fmt("{d} resets", .{credits}) else try f.fmt("可用 {d} 次", .{credits}), .tint = c.palette.success, .key = id("usage.reset"), .enabled = !s.data.codex_reset_busy };
    const aw = if (isCodex(card) and credits > 0) @min(r.w, try action.width(c)) else 0;
    const gap: f32 = if (aw > 0 and balance.label.len > 0) 5 else 0;
    const bw = if (balance.label.len > 0) @min(@max(0, r.w - aw - gap), try balance.width(c)) else 0;
    const x = r.x + (r.w - bw - aw - gap) / 2;
    if (bw > 0) _ = try balance.paint(c, rect(x, r.y, bw, r.h));
    if (aw > 0 and try action.paint(c, rect(x + bw + gap, r.y, aw, r.h))) {
        _ = s.ensureResetNonce();
        s.confirm_reset_open = true;
        c.requestFrame();
    }
}

fn cardDetail(f: *m.Frame, card: CockpitCard) !m.Str {
    const provider = card.provider;
    const q = provider.quota orelse m.protocol.QuotaInfo{};
    // A note shown in the balance pill already has a place in the footer.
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

const CardView = struct {
    index: usize,
    card: CockpitCard,
    groups: []const Group,
    detail: m.Str,

    fn height(v: CardView) f32 {
        return 164 + @as(f32, if (hasCredits(v.card) or v.groups.len > 1) 26 else 0) +
            @as(f32, if (hasCredits(v.card) and v.groups.len > 1) 25 else 0) +
            @as(f32, if (v.detail.len > 0) 18 else 0);
    }

    fn paint(v: CardView, f: *m.Frame, tile: w.Rect, now: i64, today: LocalTime) !void {
        const c = f.c;
        const s = f.s;
        try l.glassCard(c, tile);
        const body = tile.inset(.symmetric(12, 10));
        const key = w.childId(id("usage.group"), v.index);
        const stored = if (v.index < s.usage_group_page.len) s.usage_group_page[v.index] else (try c.memory(key)).index;
        const page = stored % @max(1, v.groups.len);
        const group = if (v.groups.len > 0) v.groups[page] else null;
        try providerHeader(f, rect(body.x, body.y, body.w, 26), v.card, if (group) |grp| grp.minimum else null);
        if (group) |grp| {
            for (grp.dials[0..grp.count], 0..) |b, i| {
                const slot = l.column(rect(body.x, body.y + 33, body.w, 104), i, grp.count, 3);
                try drawDial(f, w.childId(w.childId(key, page), i + 100), slot, b, grp.count, now, today);
            }
        } else {
            const msg = if (v.card.provider.quota != null and v.card.provider.quota.?.unlimited) s.local("Unlimited", "无限制") else s.local("No quota windows", "暂无配额窗口");
            try c.label(rect(body.x, body.y + 36, body.w, 80), msg, 12, c.palette.text_muted, true);
        }
        var bottom = body.bottom();
        if (v.groups.len > 1) {
            const name = m.fallback(groupLabel(s, v.groups[page].name), s.local("General", "通用"));
            const pill = Pill{ .label = try f.fmt("{s} · {d}/{d} {s} ›", .{ name, page + 1, v.groups.len, s.local("Click to switch", "点击切换") }), .tint = c.palette.success, .key = key };
            const r = l.centered(rect(body.x, bottom - 20, body.w, 20), try pill.width(c), 20);
            if (try pill.paint(c, r)) {
                const next = (page + 1) % v.groups.len;
                if (v.index < s.usage_group_page.len) s.usage_group_page[v.index] = next else (try c.memory(key)).index = next;
                c.requestFrame();
            }
            bottom -= 25;
        }
        if (hasCredits(v.card)) {
            try creditFooter(f, rect(body.x, bottom - 20, body.w, 20), v.card);
            bottom -= 25;
        }
        try c.label(rect(body.x, bottom - 17, body.w, 17), v.detail, 11.5, c.palette.text_muted, true);
    }
};

fn compactCard(p: *Pane, card: CockpitCard, now: i64, today: LocalTime) !void {
    const f = p.f;
    const c = f.c;
    const buckets = cardBuckets(card);
    const detail = try cardDetail(f, card);
    const height = 46 + 26 * l.num(buckets.len) + @as(f32, if (hasCredits(card)) 24 else 0) + @as(f32, if (detail.len > 0) 18 else 0);
    const r = p.row(height);
    if (r.intersect(p.view).isEmpty()) return;
    try l.glassCard(c, r);
    const body = r.inset(.symmetric(14, 9));
    var min_pct: f32 = 100;
    for (buckets) |b| min_pct = @min(min_pct, remaining(b));
    try providerHeader(f, rect(body.x, body.y, body.w, 26), card, if (buckets.len > 0) min_pct else null);
    var y = body.y + 28;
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
    if (hasCredits(card)) try creditFooter(f, rect(body.x, y, body.w, 20), card);
}

fn cockpitDeck(p: *Pane, cards: []const CockpitCard, now: i64, today: LocalTime) !void {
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
    if (shown == 0) try p.note(s.local("No quota data", "暂无配额数据"));
    const cols: usize = if (p.body.w >= 860) 3 else if (p.body.w >= 540) 2 else 1;
    var start: usize = 0;
    while (start < views.items.len) : (start += cols) {
        const group = views.items[start..@min(start + cols, views.items.len)];
        var height: f32 = 0;
        for (group) |v| height = @max(height, v.height());
        const row = p.spacedRow(height, 12);
        if (row.intersect(p.view).isEmpty()) continue;
        for (group, 0..) |v, i| try v.paint(p.f, l.column(row, i, cols, 12), now, today);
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

fn scheduleColor(c: *w.UiContext, index: usize) w.Color {
    const colors = [_]w.Color{ c.palette.accent, c.palette.info, c.palette.warning, c.palette.success, c.palette.primary };
    return colors[index % colors.len];
}

fn scheduleHeader(p: *Pane, cards: []const CockpitCard, has_events: []const bool, first: ResetEvent, today: LocalTime, now: i64) !void {
    const f = p.f;
    const s = f.s;
    const c = f.c;
    const title = s.local("Reset schedule", "恢复周期日程");
    const tw = try textWidth(c, title, 12, .semibold);
    const next = Pill{ .dot = true, .brand = brandKey(cards[first.index].provider), .tint = scheduleColor(c, first.index), .label = try f.fmt("{s} · {s} ({s})", .{ s.local("Next reset", "下次刷新"), try countdown(f, first.stamp, now), try first.local.milestone(f, today) }) };
    const next_w = try next.width(c);
    const Filter = struct { pill: Pill, width: f32, value: usize };
    var filters: std.ArrayList(Filter) = .empty;
    var total: f32 = 0;
    for (0..cards.len + 1) |i| {
        if (i > 0 and !has_events[i - 1]) continue;
        const pill = Pill{
            .label = if (i == 0) s.local("All", "全部") else providerName(cards[i - 1].provider),
            .brand = if (i == 0) null else brandKey(cards[i - 1].provider),
            .key = w.childId(id("usage.schedule.provider"), i),
            .tint = if (s.usage_schedule_filter == i) c.palette.accent else null,
            .px = 11.5,
        };
        const width = @min(p.body.w, try pill.width(c));
        try filters.append(c.temp(), .{ .pill = pill, .width = width, .value = i });
        total += width + 4;
    }
    total -= 4;
    var row = p.spacedRow(24, 7);
    try c.labelWeight(rect(row.x, row.y, tw, row.h), title, 12, .semibold, c.palette.text_muted, false);
    const nx = row.x + tw + 6;
    _ = try next.paint(c, rect(nx, row.y + 2, @min(row.right() - nx, next_w), 20));
    if (tw + 16 + next_w + total > row.w) row = p.spacedRow(24, 7);
    var x = @max(row.x, row.right() - total);
    for (filters.items) |filter| {
        if (x > row.x and x + filter.width > row.right() + 0.1) {
            row = p.spacedRow(24, 7);
            x = row.x;
        }
        if (try filter.pill.paint(c, rect(x, row.y + 1, filter.width, 22))) {
            s.usage_schedule_filter = filter.value;
            s.usage_selected_day = null;
            c.requestFrame();
        }
        x += filter.width + 4;
    }
}

fn calendarCell(f: *m.Frame, r: w.Rect, day: usize, today: LocalTime, events: []const ResetEvent) !void {
    const s = f.s;
    const c = f.c;
    const pal = c.palette;
    const pinned = s.usage_selected_day == day;
    const hit = try c.control(w.childId(id("usage.schedule.day"), day), r, events.len > 0 or pinned);
    if (hit.clicked) {
        s.usage_selected_day = if (pinned) null else day;
        c.requestFrame();
    }
    const tint = pinned or day == 0;
    const fill = if (tint) alpha(pal.accent, if (pinned) 0.16 else 0.07) else if (hit.hovered and events.len > 0) pal.surface_hover else l.glassTint(pal, 0.30, 0.22);
    try c.border(r, 10, fill, if (hit.focused and c.focus_visible) pal.focus else if (tint) alpha(pal.accent, if (pinned) 0.58 else 0.32) else pal.border_subtle, if (pinned) 1.5 else 1 / c.scale);
    const body = r.inset(.symmetric(if (r.w >= 80) 7 else 2, 5));
    const week = if (day == 0) s.local("Today", "今天") else weekdayName(s, (@as(usize, @intCast(today.weekday)) + day) % 7);
    const date = try today.dateAt(f, day);
    const stacked = body.w < 72;
    const top = rect(body.x, body.y, body.w, 16);
    try c.labelWeight(top, week, 11, .medium, if (tint) pal.accent else pal.text_muted, stacked);
    try c.labelStyled(rect(top.x, if (stacked) top.bottom() else top.y, top.w, 15), date, .{ .px = 10, .mono = true, .align_x = if (stacked) .center else .right, .color = pal.text_subtle });
    const y = top.bottom() + @as(f32, if (stacked) 16 else 4);
    if (events.len == 0) {
        try c.label(rect(body.x, y, body.w, body.bottom() - y), "—", 11, pal.text_subtle, true);
        return;
    }
    const short = body.w < 57;
    const step: f32 = if (short) 30 else 20;
    for (events[0..@min(3, events.len)], 0..) |ev, i| {
        const chip = rect(body.x, y + step * l.num(i), body.w, step - 2);
        try c.border(chip, 5, l.glassTint(pal, 0.70, 0.48), pal.border_subtle, 1 / c.scale);
        const dot: f32 = if (chip.w >= 42) 4 else 0;
        if (dot > 0) try c.box(rect(chip.x + 3, chip.y + 7, dot, dot), 2, scheduleColor(c, ev.index));
        const clock_r = chip.inset(.{ .left = dot + 4, .right = 2, .bottom = if (short) 12 else 0 });
        try c.labelStyled(clock_r, try ev.local.clock(f), .{ .px = 10, .mono = true, .weight = .medium, .color = pal.text });
        const tag = if (short) chip.inset(.{ .top = 14 }) else chip.inset(.{ .left = 39, .right = 4 });
        try c.labelStyled(tag, try shortTag(f, ev.bucket), .{ .px = 10, .align_x = if (short) .center else .right, .color = pal.text_muted });
    }
}

fn agendaRow(f: *m.Frame, r: w.Rect, ev: ResetEvent, provider: Provider, today: LocalTime, now: i64) !void {
    const c = f.c;
    const s = f.s;
    const narrow = r.w < 460;
    const label_row = rect(r.x, r.y, r.w, if (narrow) 24 else r.h);
    const ink = scheduleColor(c, ev.index);
    const time = Pill{ .label = try f.fmt("• {s}", .{try ev.local.milestone(f, today)}), .tint = ink };
    const tr = rect(r.x, label_row.y + (label_row.h - 20) / 2, try time.width(c), 20);
    _ = try time.paint(c, tr);
    try c.runtimeBrand(brandKey(provider), rect(tr.right() + 8, label_row.y + (label_row.h - 14) / 2, 14, 14), null);
    const pct = remaining(ev.bucket);
    const full = pct >= 100;
    const value = if (full) s.local("100% full", "100% 已满") else try f.fmt("{s} → 100%", .{try percent(f, pct)});
    const eta = try countdown(f, ev.stamp, now);
    const meta = rect(r.x, if (narrow) label_row.bottom() else r.y, r.w, if (narrow) 19 else r.h);
    const eta_r = rect(meta.right() - 66, meta.y, 66, meta.h);
    const value_r = rect(eta_r.x - 85, meta.y, 78, meta.h);
    const bar = rect(value_r.x - 64, meta.y + (meta.h - 4) / 2, 56, 4);
    const name_x = tr.right() + 27;
    const name = try f.fmt("{s} · {s}", .{ providerName(provider), try bucketName(f, provider, ev.bucket) });
    try c.labelWeight(rect(name_x, label_row.y, (if (narrow) r.right() else bar.x - 8) - name_x, label_row.h), name, 12, .medium, c.palette.text, false);
    try progress(c, bar, pct, quotaInk(c.palette, pct));
    try c.labelStyled(value_r, value, .{ .px = 11, .color = if (full) c.palette.success else c.palette.text_muted, .align_x = .right });
    try c.labelStyled(eta_r, eta, .{ .px = 11, .mono = true, .align_x = .right, .color = c.palette.text_muted });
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
    try p.beginSection();
    p.y += 6;
    var max_entries: usize = 0;
    for (days) |d| max_entries = @max(max_entries, @min(3, d.items.len));
    const gap: f32 = if (p.body.w < 480) 3 else 6;
    const width = l.column(p.body, 0, 7, gap).w;
    const cell_body_w = width - @as(f32, if (width >= 80) 14 else 4);
    const cell_top: f32 = if (cell_body_w < 72) 44 else 32;
    const chip_step: f32 = if (cell_body_w < 57) 30 else 20;
    const strip = p.row(@max(86, cell_top + chip_step * l.num(max_entries)));
    for (days, 0..) |day, i| {
        if (!strip.intersect(p.view).isEmpty()) try calendarCell(f, l.column(strip, i, 7, gap), i, today, day.items);
    }
    const divider = p.spacedRow(1, 5);
    if (!divider.intersect(p.view).isEmpty()) try w.divider(c, divider, false);
    const queue = if (s.usage_selected_day) |day| days[day].items else filtered.items;
    for (queue[0..@min(8, queue.len)]) |ev| {
        const row = p.spacedRow(if (p.body.w < 460) 46 else 30, 2);
        if (!row.intersect(p.view).isEmpty()) try agendaRow(f, row, ev, cards[ev.index].provider, today, now);
    }
    p.y += 5;
    try p.endSection();
}

fn projectName(s: *const m.SettingsState, project_id: m.Str) m.Str {
    for (s.data.projects) |project| {
        if (m.equal(project.ID, project_id)) return m.fallback(project.Name, m.fallback(project.Path, project_id));
    }
    return m.fallback(project_id, "—");
}

fn totalRuntime(f: *m.Frame, duration_ms: i64) !m.Str {
    if (duration_ms <= 0) return "—";
    const minutes = @divTrunc(duration_ms, 60_000);
    const h = @divTrunc(minutes, 60);
    const min = @mod(minutes, 60);
    if (f.s.language() == .en) return f.fmt("Total runtime {d}h {d}m", .{ h, min });
    return f.fmt("累计执行 {d} 小时 {d} 分", .{ h, min });
}

fn telemetry(p: *Pane) !void {
    const f = p.f;
    const s = f.s;
    const c = f.c;
    const pal = c.palette;
    const stats = s.data.usage_stats;
    const v = stats orelse m.protocol.UsageStats{};
    const projects = v.by_project orelse &.{};
    const cached: f64 = @floatFromInt(@max(0, v.cache_read_tokens));
    const denominator = cached + @as(f64, @floatFromInt(@max(0, v.input_tokens))) + @as(f64, @floatFromInt(@max(0, v.cache_write_tokens)));
    const hit_pct = if (cached > 0) cached * 100 / denominator else 0;
    const hit = Pill{ .label = if (s.language() == .en) try f.fmt("{d:.1}% hit", .{hit_pct}) else try f.fmt("命中 {d:.1}%", .{hit_pct}), .tint = pal.success, .px = 10 };
    const detail_tokens = if (v.cache_read_tokens > 0)
        try f.fmt("{s} {s} · {s} {s} · {s} {s}", .{ s.local("Read", "读"), try tokenCount(f, v.cache_read_tokens), s.local("In", "输入"), try tokenCount(f, v.input_tokens), s.local("Out", "输出"), try tokenCount(f, v.output_tokens) })
    else
        try f.fmt("{s} {s} · {s} {s}", .{ s.local("In", "输入"), try tokenCount(f, v.input_tokens), s.local("Out", "输出"), try tokenCount(f, v.output_tokens) });
    const Metric = struct { title: m.Str, value: m.Str, detail: m.Str, icon: w.IconId, ink: w.Color };
    const metrics = [_]Metric{
        .{ .title = s.local("Total tokens", "累计令牌"), .value = try tokenCount(f, v.total_tokens), .detail = detail_tokens, .icon = .sparkles, .ink = pal.accent },
        .{ .title = s.local("Completed turns", "已完成回合"), .value = try f.fmt("{d}", .{v.completed_runs}), .detail = try f.fmt("{d} {s}", .{ v.threads, s.local("sessions", "会话") }), .icon = .layers, .ink = pal.success },
        .{ .title = s.local("Average speed", "平均速率"), .value = if (v.avg_tok_per_sec > 0) try f.fmt("{d:.1} tok/s", .{v.avg_tok_per_sec}) else "—", .detail = try totalRuntime(f, v.total_duration_ms), .icon = .zap, .ink = pal.warning },
        .{ .title = s.local("Active projects", "活跃项目"), .value = try f.fmt("{d}", .{v.projects}), .detail = if (projects.len > 0) try f.fmt("{s} · {s}", .{ s.local("Most active", "最活跃"), projectName(s, projects[0].project_id) }) else "—", .icon = .folder_kanban, .ink = pal.icon_muted },
    };
    const cols: usize = if (p.body.w >= 760) 4 else if (p.body.w >= 380) 2 else 1;
    const inner_w = l.column(p.body, 0, cols, 10).w - 24;
    var lines = try c.text.layoutLines(c.temp(), detail_tokens, .{ .px = 11 * c.scale }, @max(1, inner_w * c.scale), .word, false);
    defer lines.deinit();
    const line_h = lines.metrics.height / c.scale;
    var row: w.Rect = undefined;
    for (metrics, 0..) |metric, i| {
        if (i % cols == 0) row = p.spacedRow(if (i == 0) @max(94, 78 + line_h) else 94, 10);
        const tile = l.column(row, i % cols, cols, 10);
        if (tile.intersect(p.view).isEmpty()) continue;
        try l.glassCardRadius(c, tile, 14);
        const body = tile.inset(.symmetric(15, 13));
        const emblem = rect(body.right() - 26, body.y, 26, 26);
        try c.border(emblem, 8, alpha(metric.ink, 0.11), alpha(metric.ink, 0.20), 1);
        try c.icon(metric.icon, l.centered(emblem, 12.5, 12.5), metric.ink);
        try c.labelWeight(rect(body.x, body.y, body.w - 26, 22), metric.title, 11.5, w.numericWeight(540), pal.text_muted, false);
        const value = if (stats != null) metric.value else "—";
        const val_r = rect(body.x, body.y + 23, body.w, 27);
        const show_hit = i == 0 and cached > 0;
        const badge_w = if (show_hit) try hit.width(c) else 0;
        var value_layout = try c.text.layoutLines(c.temp(), value, .{ .px = 22 * c.scale, .weight = w.numericWeight(680), .tnum = true }, @max(1, val_r.w - badge_w - 4) * c.scale, .none, true);
        defer value_layout.deinit();
        const vw = value_layout.metrics.width / c.scale;
        try value_layout.emitGlyphs(c.scene, val_r.x * c.scale, (val_r.y + val_r.h / 2) * c.scale - value_layout.line_height / 2, pal.text);
        if (show_hit) {
            _ = try hit.paint(c, rect(val_r.x + vw + 4, val_r.y + 4, badge_w, 19));
            try progress(c, rect(body.x, val_r.bottom() + 2, body.w, 3.5), @floatCast(hit_pct), pal.success);
        }
        if (i == 0 and stats != null) {
            try lines.emitGlyphs(c.scene, body.x * c.scale, (val_r.bottom() + 8) * c.scale, pal.text_muted);
        } else try c.label(rect(body.x, val_r.bottom() + 5, body.w, 20), if (stats != null) metric.detail else "—", 11.5, pal.text_muted, false);
    }
}

fn tableRow(p: *Pane, name: m.Str, detail: m.Str) !void {
    const r = p.spacedRow(28, 0);
    if (r.intersect(p.view).isEmpty()) return;
    const c = p.f.c;
    const meta_w = @min(r.w * 0.52, try textWidth(c, detail, 12, .regular));
    try c.label(rect(r.x, r.y, r.w - meta_w - 8, r.h), name, 12.5, c.palette.text, false);
    try c.labelStyled(rect(r.right() - meta_w, r.y, meta_w, r.h), detail, .{ .px = 12, .align_x = .right, .color = c.palette.text_muted });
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
                if (item.i.params[2] == 6 and item.stops_len == 4 and (item.i.uv[0] == 5 or item.i.uv[0] == 5.5)) count += 1;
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
        .{ .ID = "agy", .Account = .{ .plan = "Ultra" }, .Quota = .{ .buckets = &windows } },
    };
    state.data.quotas = &.{.{ .provider_id = "anthropic", .provider_name = "Anthropic", .plan = "Max", .quota = .{ .buckets = &.{.{ .window_minutes = 10080, .used_percent = 96, .resets_at = weekly }} } }};
    state.data.projects = &.{.{ .ID = "project", .Name = "Akivili" }};
    state.data.usage_stats = .{ .total_tokens = 2880400000, .cache_read_tokens = 2754200000, .input_tokens = 137100000, .output_tokens = 13700000, .threads = 51, .completed_runs = 387, .avg_tok_per_sec = 284.1, .total_duration_ms = (74 * 60 + 34) * 60000, .projects = 4, .by_project = &.{.{ .project_id = "project" }} };
    state.show(.usage);
    a.setView(Fixture.draw, &state);
    try a.frame();
    for (0..30) |_| try a.advance(16);
    // Each nonempty dial paints one track and one fill. The first group has
    // three interleaved windows, the second has one.
    try t.expectEqual(@as(usize, 10), Fixture.arcs(a));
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
