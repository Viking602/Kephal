const std = @import("std");
const app = @import("app");
const p = app.protocol;
const g = @import("drawing.zig");
const studio = @import("mod.zig");
const tr = studio.tr;
const rect = g.rect;
const Rect = g.Rect;

pub const Period = enum { daily, weekly, monthly };
pub const TrendWindow = enum { d14, d30 };

pub const Provider = struct {
    id: []const u8,
    name: []const u8,
    bucket: ?p.QuotaBucket = null,
    /// Full multi-bucket quota list; falls back to `bucket` when empty.
    buckets: []const p.QuotaBucket = &.{},
    unlimited: bool = false,
    note: []const u8 = "",
    plan: []const u8 = "",
    balance: []const u8 = "",
    settings_tab: u8 = 1,
    model_provider: bool = false,
};

const standard = [_]Provider{
    .{ .id = "codex", .name = "Codex" },
    .{ .id = "claude", .name = "Claude" },
    .{ .id = "agy", .name = "Agy" },
    .{ .id = "gemini", .name = "Gemini" },
    .{ .id = "pi", .name = "Pi" },
    .{ .id = "custom", .name = "Custom providers", .settings_tab = 10, .model_provider = true },
};

pub const Health = struct { runtime: []const u8, available: bool, latency_ms: ?u32 = null };

pub const State = struct {
    daemon: p.ConnectInfo = .{},
    usage: p.UsageStats = .{},
    active_runs: []const p.Run = &.{},
    estimated_usd: ?f64 = null,
    providers: []const Provider = &standard,
    health: []const Health = &.{},
    unix_seconds: i64 = 0,
    clock_at: f64 = 0,
    period: Period = .daily,
    quota_filter: usize = 0,
    compact_quotas: bool = false,
    reveal_start: ?f64 = null,
    trend_window: TrendWindow = .d30,
    scroll: f32 = 0,
    chart: Rect = .{},
    hovered_bucket: ?usize = null,
    cache_period: ?Period = null,
    cache_src_ptr: usize = 0,
    cache_src_len: usize = 0,
    cached_buckets: []Bucket = &.{},

    pub fn deinit(h: *State, a: std.mem.Allocator) void {
        if (h.cached_buckets.len > 0) a.free(h.cached_buckets);
        h.cached_buckets = &.{};
    }

    /// Borrow the latest daemon, active runs, and usage snapshots through this frame.
    pub fn readStore(h: *State, store: *const app.AppStore) void {
        h.daemon = if (store.daemon) |d| d.value else .{ .ActiveRuns = @intCast(store.active_runs.len) };
        h.usage = if (store.usage) |stats| stats.value else .{};
        h.active_runs = store.active_runs;
        if (h.estimated_usd == null and h.usage.total_tokens > 0) {
            h.estimated_usd = estimateCostUsd(h.usage);
        }
    }

    /// Synchronize wall time with the UI's monotonic clock when quotas arrive.
    pub fn setClock(h: *State, unix: i64, now: f64) void {
        h.unix_seconds = unix;
        h.clock_at = now;
    }

    fn currentUnix(h: *const State, now: f64) i64 {
        if (h.unix_seconds <= 0) return 0;
        return h.unix_seconds +| @as(i64, @intFromFloat(@max(0, now - h.clock_at)));
    }
};

/// Convert provider `used_percent` into remaining quota percentage `[0, 100]`.
pub fn remainingPercent(used_percent: f64) f64 {
    if (!std.math.isFinite(used_percent)) return 0;
    return std.math.clamp(100.0 - std.math.clamp(used_percent, 0.0, 100.0), 0.0, 100.0);
}

/// Share of total prompt input served by a recorded cache read.
pub fn cacheHitRatio(usage: p.UsageStats) ?f64 {
    if (usage.cache_read_tokens <= 0) return null;
    const total = @as(i128, usage.input_tokens) + usage.cache_read_tokens + usage.cache_write_tokens;
    if (total <= 0) return null;
    return @min(100.0, 100.0 * @as(f64, @floatFromInt(usage.cache_read_tokens)) / @as(f64, @floatFromInt(total)));
}

/// Blended cost estimate when provider pricing is absent ($3/M input, $15/M output, $0.3/M cached).
pub fn estimateCostUsd(usage: p.UsageStats) f64 {
    const inp = @as(f64, @floatFromInt(@max(0, usage.input_tokens)));
    const outp = @as(f64, @floatFromInt(@max(0, usage.output_tokens)));
    const cached = @as(f64, @floatFromInt(@max(0, usage.cache_read_tokens)));
    return (inp * 3.0 + outp * 15.0 + cached * 0.3) / 1_000_000.0;
}

pub const Bucket = struct {
    key: i64,
    first: []const u8,
    last: []const u8,
    tokens: i64,
    fn less(_: void, a: Bucket, b: Bucket) bool {
        return a.key < b.key;
    }
};

fn dateKey(date: []const u8, period: Period) ?i64 {
    if (date.len != 10 or date[4] != '-' or date[7] != '-') return null;
    const year = std.fmt.parseInt(u16, date[0..4], 10) catch return null;
    const month = std.fmt.parseInt(u8, date[5..7], 10) catch return null;
    const day = std.fmt.parseInt(u8, date[8..10], 10) catch return null;
    if (month == 0 or month > 12 or day == 0 or day > std.time.epoch.getDaysInMonth(year, @fromBackingInt(@intCast(month)))) return null;
    if (period == .monthly) return @as(i64, year) * 12 + month - 1;
    const y = @as(i64, year) - @intFromBool(month <= 2);
    const m = @as(i64, month) + (if (month <= 2) @as(i64, 9) else -3);
    const ordinal = 365 * y + @divFloor(y, 4) - @divFloor(y, 100) + @divFloor(y, 400) + @divFloor(153 * m + 2, 5) + day - 1;
    return if (period == .weekly) @divFloor(ordinal - 719468 + 3, 7) else ordinal;
}

pub fn buckets(a: std.mem.Allocator, source: []const p.UsageDayBucket, period: Period) ![]Bucket {
    var index: std.AutoHashMapUnmanaged(i64, usize) = .empty;
    defer index.deinit(a);
    var out: std.ArrayList(Bucket) = .empty;
    defer out.deinit(a);
    for (source) |day| {
        const key = dateKey(day.date, period) orelse continue;
        const slot = try index.getOrPut(a, key);
        if (!slot.found_existing) {
            slot.value_ptr.* = out.items.len;
            try out.append(a, .{ .key = key, .first = day.date, .last = day.date, .tokens = 0 });
        }
        const bucket = &out.items[slot.value_ptr.*];
        bucket.tokens +|= @max(0, day.total_tokens);
        if (std.mem.order(u8, day.date, bucket.first) == .lt) bucket.first = day.date;
        if (std.mem.order(u8, day.date, bucket.last) == .gt) bucket.last = day.date;
    }
    std.mem.sortUnstable(Bucket, out.items, {}, Bucket.less);
    return out.toOwnedSlice(a);
}

fn compact(c: *g.C, n: i64) ![]const u8 {
    const unit: i64 = if (n >= 1_000_000) 1_000_000 else if (n >= 1000) 1000 else 1;
    if (unit == 1) return std.fmt.allocPrint(c.temp(), "{d}", .{n});
    return std.fmt.allocPrint(c.temp(), "{d:.1}{s}", .{ @as(f64, @floatFromInt(n)) / @as(f64, @floatFromInt(unit)), if (unit == 1000) "k" else "M" });
}

fn countdown(c: *g.C, lang: studio.Language, reset: i64, now: i64) ![]const u8 {
    if (reset <= 0 or now <= 0) return tr(lang, "Reset unavailable", "重置时间未知");
    if (reset <= now) return tr(lang, "Reset due", "即将重置");
    const minutes: u64 = @intCast(@divFloor((reset - now) +| 59, 60));
    if (minutes >= 1440) {
        const d = minutes / 1440;
        const h = (minutes / 60) % 24;
        return if (lang == .zh_CN)
            std.fmt.allocPrint(c.temp(), "{d}天{d:0>2}小时后重置", .{ d, h })
        else
            std.fmt.allocPrint(c.temp(), "Resets in {d}d {d:0>2}h", .{ d, h });
    }
    const h = minutes / 60;
    const m = minutes % 60;
    return if (lang == .zh_CN)
        std.fmt.allocPrint(c.temp(), "{d}小时{d:0>2}分后重置", .{ h, m })
    else
        std.fmt.allocPrint(c.temp(), "Resets in {d}h {d:0>2}m", .{ h, m });
}

fn providerBucketSlice(provider: *const Provider, single_buf: *[1]p.QuotaBucket) []const p.QuotaBucket {
    if (provider.buckets.len > 0) return provider.buckets;
    if (provider.bucket) |b| {
        single_buf[0] = b;
        return single_buf[0..1];
    }
    return &.{};
}

fn providerCardHeight(provider: Provider) f32 {
    const cnt = if (provider.buckets.len > 0) provider.buckets.len else if (provider.bucket != null) @as(usize, 1) else 0;
    if (cnt <= 1) return 88;
    return 38 + g.num(cnt) * 48;
}

fn quota(c: *g.C, r: Rect, provider: Provider, index: usize, s: *studio.StudioState) !void {
    const lang = s.language;
    try g.panel(c, r);
    try c.runtimeBrand(provider.id, rect(r.x + 12, r.y + 10, 18, 18), null);
    const name = if (std.mem.eql(u8, provider.id, "custom") and lang == .zh_CN) "自定义提供方" else provider.name;
    const plan_w: f32 = if (provider.plan.len > 0) @min(76, 12 + (try c.text.measure(provider.plan, .{ .px = 10 * c.scale, .weight = .medium }, 0)).width / c.scale) else 0;
    const name_max_w = @max(0, r.w - 82 - (if (plan_w > 0) plan_w + 6 else 0));
    const name_w = @min(name_max_w, (try c.text.measure(name, .{ .px = 13.5 * c.scale, .weight = .semibold }, 0)).width / c.scale + 2);
    try c.labelWeight(rect(r.x + 37, r.y + 5, name_w, 26), name, 13.5, .semibold, c.palette.text, false);
    if (plan_w > 0 and name_w + plan_w + 6 <= r.w - 78) {
        try g.pill(c, rect(r.x + 37 + name_w + 6, r.y + 9, plan_w, 18), provider.plan, c.palette.text_muted, 10);
    }
    if (try g.iconButton(c, g.itemId(g.id("hud.provider"), provider.id), rect(r.right() - 36, r.y + 5, 28, 28), .external_link, tr(lang, "Provider settings", "提供方设置"))) {
        s.emit(.{ .hud_open_settings_tab = provider.settings_tab });
    }
    var single: [1]p.QuotaBucket = undefined;
    const list = providerBucketSlice(&provider, &single);
    if (list.len == 0) {
        const msg = if (provider.balance.len > 0)
            provider.balance
        else if (provider.note.len > 0)
            provider.note
        else if (provider.unlimited)
            tr(lang, "Unlimited", "无限制")
        else
            tr(lang, "Quota unavailable", "暂无配额数据");
        try c.label(rect(r.x + 12, r.y + 38, r.w - 24, 27), msg, 13, c.palette.text_muted, false);
        return;
    }
    const now = s.hud.currentUnix(c.now);
    const elapsed = c.now - s.hud.reveal_start.? - @as(f64, @floatFromInt(index)) * 0.045;
    const t: f32 = if (c.paused() or c.instant_transition) 1 else @floatCast(std.math.clamp(elapsed / 0.420, 0, 1));
    const growth = 1 - (1 - t) * (1 - t) * (1 - t);
    if (t < 1 and !r.intersect(c.layer.clip).isEmpty()) {
        if (elapsed < 0) c.scheduleWake(-elapsed) else c.animate();
    }
    var by = r.y + 34;
    for (list) |bucket| {
        const rem = remainingPercent(bucket.used_percent);
        const rem_int: u64 = @intFromFloat(@round(rem));
        const tone: g.w.Tone = if (rem <= 5) .danger else if (rem <= 30) .warning else if (rem <= 60) .info else .success;
        const pct_str = if (lang == .zh_CN)
            try std.fmt.allocPrint(c.temp(), "剩余 {d}%", .{rem_int})
        else
            try std.fmt.allocPrint(c.temp(), "{d}% left", .{rem_int});
        const pct_w = @min(r.w - 24, g.num(pct_str.len) * 6.5 + 10);
        try c.labelWeight(rect(r.x + 12, by, @max(0, r.w - 24 - pct_w), 18), g.fallback(bucket.label, tr(lang, "Remaining", "剩余额度")), 12.5, .semibold, c.palette.text, false);
        const ink = switch (tone) {
            .danger => c.palette.danger,
            .warning => c.palette.warning,
            else => c.palette.success,
        };
        try c.labelStyled(rect(r.right() - 12 - pct_w, by, pct_w, 18), pct_str, .{ .px = 12, .weight = .semibold, .align_x = .right, .color = ink, .tnum = true });
        const bar = rect(r.x + 12, by + 20, r.w - 24, if (s.hud.compact_quotas) 3 else 6);
        const fraction = @as(f32, @floatCast(rem / 100)) * growth;
        try g.w.progressBar(c, bar, fraction, tone);
        const fill_w = bar.w * fraction;
        if (t > 0 and t < 1 and fill_w > 2 * bar.h) {
            const glint = @min(fill_w * 0.35, 44);
            const q = c.pixels(rect(bar.x + fill_w - glint, bar.y, glint, bar.h));
            const white = g.theme.rgba(255, 255, 255, 0.48 * @sin(std.math.pi * t));
            try c.scene.gradient(q, bar.h / 2 * c.scale, false, .{ q[0], 0, q[0] + q[2], 0 }, &.{
                .{ .at = 0, .color = .{ 1, 1, 1, 0 } }, .{ .at = 0.72, .color = white }, .{ .at = 1, .color = .{ 1, 1, 1, 0 } },
            });
        }
        if (s.hud.compact_quotas) {
            by += 30;
            continue;
        }
        try c.labelStyled(rect(r.x + 12, by + 29, r.w - 24, 17), try countdown(c, lang, bucket.resets_at, now), .{ .px = 11, .color = c.palette.text_muted, .tnum = true, .ellipsis = true });
        by += 48;
    }
}

fn usageChart(c: *g.C, r: Rect, s: *studio.StudioState) !void {
    const h = &s.hud;
    const lang = s.language;
    try g.panel(c, r);
    const win_w: f32 = 88;
    const period_w: f32 = if (lang == .zh_CN) 188 else 210;
    try c.labelWeight(rect(r.x + 14, r.y + 7, @max(40, r.w - period_w - win_w - 34), 28), tr(lang, "Token usage", "词元用量趋势"), 13.5, .semibold, c.palette.text, false);
    if (h.period == .daily) {
        const w_sel = try g.w.segmentedControl(c, g.id("hud.window"), rect(r.right() - period_w - win_w - 16, r.y + 7, win_w, 29), &.{ "14d", "30d" }, @backingInt(h.trend_window));
        if (w_sel.changed) h.trend_window = @fromBackingInt(@intCast(w_sel.index));
    }
    const switcher = try g.w.segmentedControl(c, g.id("hud.period"), rect(r.right() - period_w - 10, r.y + 7, period_w, 29), &.{
        tr(lang, "Daily", "按日"),
        tr(lang, "Weekly", "按周"),
        tr(lang, "Monthly", "按月"),
    }, @backingInt(h.period));
    h.period = @fromBackingInt(@intCast(switcher.index));
    const source = h.usage.daily orelse &.{};
    const src_ptr = @intFromPtr(source.ptr);
    if (h.cache_period != h.period or h.cache_src_ptr != src_ptr or h.cache_src_len != source.len) {
        if (h.cached_buckets.len > 0) c.a.free(h.cached_buckets);
        h.cached_buckets = try buckets(c.a, source, h.period);
        h.cache_period = h.period;
        h.cache_src_ptr = src_ptr;
        h.cache_src_len = source.len;
    }
    const all = h.cached_buckets;
    const max_bars: usize = if (h.period == .daily and h.trend_window == .d14) 14 else 31;
    const data = all[all.len -| max_bars..];
    const plot = rect(r.x + 17, r.y + 49, r.w - 34, r.h - 80);
    h.chart = plot;
    h.hovered_bucket = null;
    if (data.len == 0) {
        try c.label(plot, tr(lang, "No usage recorded", "暂无用量记录"), 12, c.palette.text_muted, true);
        return;
    }
    const owner = g.id("hud.plot");
    try c.region(owner, plot, false, .crosshair);
    if (c.hovered == owner and plot.contains(c.pointer)) h.hovered_bucket = @min(data.len - 1, @as(usize, @intFromFloat((c.pointer.x - plot.x) * g.num(data.len) / plot.w)));
    var max: i64 = 1;
    for (data) |b| max = @max(max, b.tokens);
    for (0..4) |row| try c.box(rect(plot.x, plot.y + plot.h * g.num(row) / 3, plot.w, 1), 0, c.palette.border_subtle);
    const step = plot.w / g.num(data.len);
    var previous: ?g.Point = null;
    for (data, 0..) |b, i| {
        const height = g.num(b.tokens) / g.num(max) * plot.h;
        const x = plot.x + (g.num(i) + 0.5) * step;
        try c.box(rect(x - step * 0.31, plot.bottom() - height, step * 0.62, height), 3, if (h.hovered_bucket == i) c.palette.accent else g.theme.mix(c.palette.panel_opaque, c.palette.accent, 0.60));
    }
    for (data, 0..) |_, i| {
        const window = data[i -| 2 .. i + 1];
        var mean: f64 = 0;
        for (window) |sample| mean += @as(f64, @floatFromInt(sample.tokens)) / @as(f64, @floatFromInt(window.len));
        const next = g.Point{ .x = plot.x + (g.num(i) + 0.5) * step, .y = plot.bottom() - @as(f32, @floatCast(mean)) / g.num(max) * plot.h };
        if (previous) |pt| try g.line(c, pt, next, 2, c.palette.warning);
        try g.dot(c, next, 2.3, c.palette.warning);
        previous = next;
    }
    try c.label(rect(plot.x, plot.bottom() + 4, 115, 20), data[0].first, 11, c.palette.text_muted, false);
    try c.label(rect(plot.x + 115, plot.bottom() + 4, @max(0, plot.w - 230), 20), tr(lang, "3-bucket average", "3 周期均值"), 11, c.palette.warning, true);
    try c.labelStyled(rect(plot.right() - 89, plot.bottom() + 4, 89, 20), data[data.len - 1].last, .{ .px = 11, .align_x = .right, .color = c.palette.text_muted });
    if (h.hovered_bucket) |ix| {
        const current = data[ix];
        const range = if (std.mem.eql(u8, current.first, current.last)) current.first else try std.fmt.allocPrint(c.temp(), "{s} – {s}", .{ current.first, current.last });
        const tip_w = @min(260, plot.w);
        const q = rect(std.math.clamp(c.pointer.x + 10, plot.x, plot.right() - tip_w), plot.y + 2, tip_w, 43);
        try c.border(q, 8, c.palette.panel_opaque, c.palette.border_strong, 1);
        try c.labelStyled(rect(q.x + 8, q.y + 1, q.w - 16, 20), range, .{ .px = 11, .color = c.palette.text_muted, .tnum = true, .ellipsis = true });
        try c.labelStyled(rect(q.x + 8, q.y + 20, q.w - 16, 20), try std.fmt.allocPrint(c.temp(), "{d} {s}", .{ current.tokens, tr(lang, "tokens", "词元") }), .{ .px = 13, .color = c.palette.text, .tnum = true, .ellipsis = true });
    }
}

fn paintResetTimeline(c: *g.C, r: Rect, s: *studio.StudioState) !void {
    const lang = s.language;
    const p_pal = c.palette;
    try g.panel(c, r);
    const now = s.hud.currentUnix(c.now);
    const seven_days: f64 = 7.0 * 86400.0;
    try c.labelWeight(rect(r.x + 14, r.y + 7, r.w - 28, 22), tr(lang, "7-Day Quota Reset Timeline", "7 天配额重置时间线"), 13.5, .semibold, p_pal.text, false);

    const track = rect(r.x + 16, r.y + 38, r.w - 32, 8);
    try c.box(track, 4, p_pal.surface_raised);
    // Day ticks (Now .. +7d)
    for (0..8) |day| {
        const tx = track.x + track.w * (g.num(day) / 7.0);
        try c.box(rect(tx, track.y - 2, 1, 12), 0, p_pal.border_strong);
        var dbuf: [12]u8 = undefined;
        const lbl = if (day == 0) tr(lang, "Now", "现在") else try std.fmt.bufPrint(&dbuf, "+{d}d", .{day});
        if (day == 7) {
            try c.labelStyled(rect(tx - 32, track.bottom() + 4, 34, 16), lbl, .{ .px = 10, .align_x = .right, .color = p_pal.text_muted });
        } else if (day == 0) {
            try c.labelStyled(rect(tx, track.bottom() + 4, 36, 16), lbl, .{ .px = 10, .align_x = .left, .color = p_pal.text_muted });
        } else {
            try c.label(rect(tx - 17, track.bottom() + 4, 34, 16), lbl, 10, p_pal.text_muted, true);
        }
    }
    if (now <= 0) return;

    // Plot reset markers across ALL buckets of ALL providers (minute-quantized to keep idle scene stable)
    var marker_idx: usize = 0;
    for (s.hud.providers) |provider| {
        var single: [1]p.QuotaBucket = undefined;
        for (providerBucketSlice(&provider, &single)) |b| {
            if (b.resets_at <= now) continue;
            const mins = @divFloor((b.resets_at - now) +| 59, 60);
            const dt = @as(f64, @floatFromInt(mins * 60));
            if (dt > seven_days) continue;
            const frac: f32 = @floatCast(std.math.clamp(dt / seven_days, 0.0, 1.0));
            const mx = @round(track.x + track.w * frac);
            const rem = remainingPercent(b.used_percent);
            const col = if (rem <= 10) p_pal.danger else if (rem <= 25) p_pal.warning else p_pal.accent;
            try g.dot(c, .{ .x = mx, .y = track.y + 4 }, 5.5, col);
            marker_idx += 1;
        }
    }
    if (marker_idx == 0) {
        try c.label(rect(r.right() - 180, r.y + 7, 166, 22), tr(lang, "No resets in next 7d", "未来 7 天无重置计划"), 11.5, p_pal.text_subtle, true);
    }
}

fn paintActivityRhythm(c: *g.C, r: Rect, s: *studio.StudioState) !void {
    const lang = s.language;
    const p_pal = c.palette;
    try g.panel(c, r);
    try c.labelWeight(rect(r.x + 14, r.y + 8, r.w - 28, 22), tr(lang, "24h Activity Rhythm", "24 小时活跃节律"), 13.5, .semibold, p_pal.text, false);
    const hours = s.hud.usage.hourly_turns orelse &.{};
    const plot = rect(r.x + 16, r.y + 38, r.w - 32, r.h - 62);
    if (hours.len == 0) {
        try c.label(plot, tr(lang, "No hourly activity yet", "暂无每小时活跃数据"), 12.5, p_pal.text_muted, true);
        return;
    }
    const count = @min(hours.len, 24);
    var max_v: i64 = 1;
    var peak_i: usize = 0;
    for (hours[0..count], 0..) |v, i| {
        if (v > max_v) {
            max_v = v;
            peak_i = i;
        }
    }
    const step = plot.w / g.num(count);
    for (hours[0..count], 0..) |v, i| {
        const frac: f32 = if (v > 0) @max(0.08, g.num(@max(0, v)) / g.num(max_v)) else 0.04;
        const bh = frac * plot.h;
        const bx = plot.x + g.num(i) * step + step * 0.16;
        const col = if (i == peak_i and v > 0) p_pal.accent else if (v > 0) g.theme.mix(p_pal.panel_opaque, p_pal.accent2, 0.65) else p_pal.surface_raised;
        try c.box(rect(bx, plot.bottom() - bh, @max(2, step * 0.68), bh), 2, col);
    }
    for ([_]usize{ 0, 6, 12, 18, 23 }) |hr| {
        if (hr >= count) continue;
        var hbuf: [8]u8 = undefined;
        const lbl = try std.fmt.bufPrint(&hbuf, "{d:0>2}h", .{hr});
        const lx = plot.x + (g.num(hr) + 0.5) * step;
        try c.label(rect(std.math.clamp(lx - 14, plot.x, plot.right() - 28), plot.bottom() + 4, 28, 16), lbl, 10, p_pal.text_muted, true);
    }
}

fn paintBreakdownCards(c: *g.C, r: Rect, s: *studio.StudioState) !void {
    const lang = s.language;
    const p_pal = c.palette;
    const two_col = r.w >= 620;
    const gap: f32 = 10;
    const col_w = if (two_col) (r.w - gap) * 0.5 else r.w;
    const card_h = if (two_col) r.h else (r.h - gap) * 0.5;
    const models_r = rect(r.x, r.y, col_w, card_h);
    const projects_r = if (two_col) rect(r.x + col_w + gap, r.y, col_w, card_h) else rect(r.x, r.y + card_h + gap, col_w, card_h);

    // Top Models
    try g.panel(c, models_r);
    try c.labelWeight(rect(models_r.x + 14, models_r.y + 8, models_r.w - 28, 22), tr(lang, "Top Models", "热门模型用量"), 13.5, .semibold, p_pal.text, false);
    const models = s.hud.usage.by_model orelse &.{};
    if (models.len == 0) {
        try c.label(rect(models_r.x + 14, models_r.y + 38, models_r.w - 28, 24), tr(lang, "No model usage data", "暂无模型用量数据"), 12, p_pal.text_muted, false);
    } else {
        var max_tok: i64 = 1;
        for (models) |m| max_tok = @max(max_tok, m.total_tokens);
        var my = models_r.y + 36;
        for (models[0..@min(models.len, 5)]) |m| {
            if (m.runtime.len > 0) try c.runtimeBrand(m.runtime, rect(models_r.x + 12, my + 2, 14, 14), null);
            const tok_s = try compact(c, m.total_tokens);
            const meta = if (m.avg_tok_per_sec > 0)
                try std.fmt.allocPrint(c.temp(), "{s} · {d:.0}/s", .{ tok_s, m.avg_tok_per_sec })
            else
                tok_s;
            try c.labelWeight(rect(models_r.x + 32, my, @max(0, models_r.w - 138), 17), g.fallback(m.model, m.runtime), 12.5, .semibold, p_pal.text, false);
            try c.labelStyled(rect(models_r.right() - 102, my, 90, 17), meta, .{ .px = 11, .mono = true, .align_x = .right, .color = p_pal.text_muted });
            try g.w.progressBar(c, rect(models_r.x + 32, my + 19, models_r.w - 44, 4), @floatCast(@as(f64, @floatFromInt(@max(0, m.total_tokens))) / @as(f64, @floatFromInt(max_tok))), .accent);
            my += 28;
        }
    }

    // Top Projects
    try g.panel(c, projects_r);
    try c.labelWeight(rect(projects_r.x + 14, projects_r.y + 8, projects_r.w - 28, 22), tr(lang, "Top Projects", "活跃项目用量"), 13.5, .semibold, p_pal.text, false);
    const projects = s.hud.usage.by_project orelse &.{};
    if (projects.len == 0) {
        try c.label(rect(projects_r.x + 14, projects_r.y + 38, projects_r.w - 28, 24), tr(lang, "No project usage data", "暂无项目用量数据"), 12, p_pal.text_muted, false);
    } else {
        var max_tok: i64 = 1;
        for (projects) |pr| max_tok = @max(max_tok, pr.total_tokens);
        var py = projects_r.y + 36;
        for (projects[0..@min(projects.len, 5)]) |pr| {
            const tok_s = try compact(c, pr.total_tokens);
            const meta = try std.fmt.allocPrint(c.temp(), "{s} · {d}t", .{ tok_s, pr.turns });
            try c.icon(.folder, rect(projects_r.x + 12, py + 2, 14, 14), p_pal.icon_muted);
            try c.labelWeight(rect(projects_r.x + 32, py, @max(0, projects_r.w - 134), 17), g.fallback(pr.project_id, "workspace"), 12.5, .semibold, p_pal.text, false);
            try c.labelStyled(rect(projects_r.right() - 98, py, 86, 17), meta, .{ .px = 11, .mono = true, .align_x = .right, .color = p_pal.text_muted });
            try g.w.progressBar(c, rect(projects_r.x + 32, py + 19, projects_r.w - 44, 4), @floatCast(@as(f64, @floatFromInt(@max(0, pr.total_tokens))) / @as(f64, @floatFromInt(max_tok))), .info);
            py += 28;
        }
    }
}

pub fn paint(c: *g.C, r: Rect, s: *studio.StudioState) !void {
    const h = &s.hud;
    const lang = s.language;
    const settings_w: f32 = if (lang == .zh_CN) 96 else 109;
    const refresh_w: f32 = if (lang == .zh_CN) 96 else 121;
    const refresh_r = rect(r.right() - refresh_w - 14, r.y + 10, refresh_w, 28);
    const settings_r = rect(refresh_r.x - 8 - settings_w, r.y + 10, settings_w, 28);
    const heading = rect(r.x + 15, r.y + 10, @max(60, settings_r.x - (r.x + 15) - 12), 28);
    try c.icon(.gauge, rect(heading.x, heading.y + (heading.h - 18) / 2, 18, 18), c.palette.accent);
    try c.labelWeight(heading.inset(.{ .left = 25 }), tr(lang, "Quota cockpit", "配额仪表盘"), 13.5, .semibold, c.palette.text, false);
    if ((try g.w.button(c, g.id("hud.settings"), settings_r, .{ .label = tr(lang, "Usage settings", "用量设置"), .variant = .subtle })).clicked) s.emit(.{ .hud_open_settings_tab = 4 });
    if ((try g.w.button(c, g.id("hud.refresh"), refresh_r, .{ .leading = .refresh, .label = tr(lang, "Refresh quotas", "刷新配额"), .variant = .secondary })).clicked) s.emit(.hud_refresh_quotas);

    const viewport = rect(r.x + 12, r.y + 52, r.w - 24, @max(0, r.h - 58));
    const owner = g.id("hud.scroll");
    const clip = try g.Clip.begin(c, viewport, owner);
    defer clip.end(c);
    try c.region(owner, viewport, false, .default);

    const source = h.providers;
    var subscriptions: usize = 0;
    for (source) |provider| if (!provider.model_provider and provider.settings_tab != 10) {
        subscriptions += 1;
    };
    const mixed = subscriptions != 0 and subscriptions != source.len;
    if (!mixed) h.quota_filter = 0;
    const wrap = mixed and viewport.w < 432;
    const controls_h: f32 = if (wrap) 72 else 40;
    var filtered: std.ArrayList(Provider) = .empty;
    for (source) |provider| {
        const model = provider.model_provider or provider.settings_tab == 10;
        if ((h.quota_filter == 1 and model) or (h.quota_filter == 2 and !model)) continue;
        try filtered.append(c.temp(), provider);
    }
    const providers = filtered.items;
    if (h.reveal_start == null) h.reveal_start = c.now;
    const max_cols: usize = if (viewport.w >= 760 and providers.len != 4) 3 else if (viewport.w >= 440) 2 else 1;
    const cols: usize = if (providers.len == 0) 1 else @min(providers.len, max_cols);
    const kpi_cols: usize = if (viewport.w >= 550) 4 else 2;
    const kpi_height = 84 * g.num(4 / kpi_cols);

    // Compute dynamic provider quota grid height per row
    const quota_rows = if (providers.len == 0) 0 else (providers.len + cols - 1) / cols;
    var quota_height: f32 = if (providers.len == 0) 96 else 0;
    for (0..quota_rows) |row_i| {
        var row_h: f32 = if (h.compact_quotas) 64 else 88;
        for (0..cols) |ci| {
            const idx = row_i * cols + ci;
            if (idx < providers.len) row_h = @max(row_h, if (h.compact_quotas) 38 + 30 * g.num(@max(1, providers[idx].buckets.len)) else providerCardHeight(providers[idx]));
        }
        quota_height += row_h + 9;
    }

    const perf_height = 78 * g.num(4 / kpi_cols);
    const breakdown_h: f32 = if (viewport.w >= 620) 182 else 360;
    const active_runs_rows = if (h.active_runs.len > 0) (h.active_runs.len + cols - 1) / cols else 0;
    const active_runs_h: f32 = if (active_runs_rows > 0) 34 + g.num(active_runs_rows) * 68 else 0;
    const health_rows = (@max(1, h.health.len) + cols - 1) / cols;
    const content = controls_h + kpi_height + 32 + quota_height + 198 + perf_height + 86 + 132 + breakdown_h + 12 + active_runs_h + 34 + g.num(health_rows) * 64 + 16;
    g.wheelOffset(c, owner, &h.scroll, content, viewport.h);

    const controls_y = viewport.y + 2 - h.scroll;
    if (mixed) {
        const filter = try g.w.segmentedControl(c, g.id("hud.filter"), rect(viewport.x, controls_y, @min(272, viewport.w), 30), &.{ tr(lang, "All", "全部"), tr(lang, "Subscriptions", "订阅"), tr(lang, "Model providers", "模型提供方") }, h.quota_filter);
        if (filter.changed) {
            h.quota_filter = filter.index;
            h.reveal_start = c.now;
            c.requestFrame();
        }
    }
    const view = try g.w.segmentedControl(c, g.id("hud.layout"), rect(viewport.x + if (mixed and !wrap) @as(f32, 280) else 0, controls_y + if (wrap) @as(f32, 36) else 0, @min(148, viewport.w), 30), &.{ tr(lang, "Gauges", "仪表"), tr(lang, "Compact", "紧凑") }, @intFromBool(h.compact_quotas));
    if (view.changed) {
        h.compact_quotas = view.index == 1;
        c.requestFrame();
    }
    const x = viewport.x;
    var y = viewport.y - h.scroll + controls_h;
    const kpi_w = (viewport.w - g.num(kpi_cols - 1) * 9) / g.num(kpi_cols);

    const tile_w = (viewport.w - 9 * g.num(cols - 1)) / g.num(cols);
    if (providers.len == 0) {
        const empty_card = rect(x, y, viewport.w, 86);
        try g.panel(c, empty_card);
        try c.icon(.gauge, rect(empty_card.x + 16, empty_card.y + 31, 22, 22), c.palette.icon_muted);
        try c.labelWeight(rect(empty_card.x + 48, empty_card.y + 18, @max(0, empty_card.w - 190), 22), tr(lang, "No provider quota synced yet", "尚未同步提供方配额数据"), 13, .semibold, c.palette.text, false);
        try c.label(rect(empty_card.x + 48, empty_card.y + 42, @max(0, empty_card.w - 190), 20), tr(lang, "Connect a subscription agent or custom model provider, then refresh.", "连接订阅智能体或自定义模型提供方后点击刷新。"), 11.5, c.palette.text_muted, false);
        if ((try g.w.button(c, g.id("hud.empty.refresh"), rect(empty_card.right() - 128, empty_card.y + 29, 114, 28), .{ .variant = .secondary, .leading = .refresh, .label = tr(lang, "Refresh quota", "刷新配额") })).clicked) {
            s.emit(.hud_refresh_quotas);
        }
        y += 96;
    }
    for (0..quota_rows) |row_i| {
        var row_h: f32 = if (h.compact_quotas) 64 else 88;
        for (0..cols) |ci| {
            const idx = row_i * cols + ci;
            if (idx < providers.len) row_h = @max(row_h, if (h.compact_quotas) 38 + 30 * g.num(@max(1, providers[idx].buckets.len)) else providerCardHeight(providers[idx]));
        }
        for (0..cols) |ci| {
            const idx = row_i * cols + ci;
            if (idx >= providers.len) break;
            try quota(c, rect(x + g.num(ci) * (tile_w + 9), y, tile_w, row_h), providers[idx], idx, s);
        }
        y += row_h + 9;
    }

    try c.labelWeight(rect(x + 2, y, viewport.w, 26), tr(lang, "Telemetry", "遥测"), 13.5, .semibold, c.palette.text, false);
    y += 32;
    // 1. Top KPI row
    const counts = [_]i64{ h.daemon.ActiveRuns, h.daemon.ActiveDAGRuns, h.daemon.ActiveTerminals, h.usage.total_tokens };
    const icons = [_]g.w.IconId{ .activity, .workflow_dag, .terminal, .coins };
    const kpi_labels = [_][]const u8{
        tr(lang, "Active runs", "活跃运行"),
        tr(lang, "Active DAGs", "活跃工作流"),
        tr(lang, "Active terminals", "活跃终端"),
        tr(lang, "Total tokens", "总词元数"),
    };
    const est_usd = h.estimated_usd orelse if (h.usage.total_tokens > 0) estimateCostUsd(h.usage) else null;
    for (kpi_labels, counts, icons, 0..) |label, n, icon, i| {
        const q = rect(x + g.num(i % kpi_cols) * (kpi_w + 9), y + g.num(i / kpi_cols) * 84, kpi_w, 76);
        try g.panel(c, q);
        try c.icon(icon, rect(q.x + 12, q.y + 10, 16, 16), c.palette.icon_muted);
        try c.labelWeight(rect(q.x + 35, q.y + 6, q.w - 44, 22), label, 12.5, .medium, c.palette.text_muted, false);
        try c.labelStyled(rect(q.x + 13, q.y + 30, q.w - 24, 30), try compact(c, n), .{ .px = 23, .color = c.palette.text, .tnum = true, .ellipsis = true });
        if (i == 0 and n > 0 and !q.intersect(viewport).isEmpty()) {
            const phase: f32 = 0.5;
            const pt = g.Point{ .x = q.right() - 20, .y = q.y + 48 };
            try g.dot(c, pt, 6 + phase * 3, g.theme.withAlpha(c.palette.run_accent, 0.16 + phase * 0.12));
            try g.dot(c, pt, 3.5, c.palette.run_accent);
        }
        if (i == 3) {
            const cost = if (est_usd) |usd|
                try std.fmt.allocPrint(c.temp(), "{s} ${d:.2}", .{ tr(lang, "Est.", "预估"), usd })
            else
                tr(lang, "Est. cost unavailable", "暂无费用预估");
            try c.labelStyled(rect(q.x + 13, q.bottom() - 16, q.w - 22, 15), cost, .{ .px = 10.5, .color = c.palette.text_muted, .tnum = true, .ellipsis = true });
        }
    }
    y += kpi_height;

    // 3. 14/30d Token Usage Trend Chart
    try usageChart(c, rect(x, y, viewport.w, 188), s);
    y += 198;

    // 4. Telemetry Performance Strip (Throughput, Latency, Cache Hit Ratio, Est. Cost / Runs)
    const avg_turn_ms: ?i64 = if (h.usage.total_duration_ms > 0 and h.usage.completed_runs > 0)
        @divFloor(h.usage.total_duration_ms, h.usage.completed_runs)
    else blk: {
        var sum: u64 = 0;
        var cnt: u64 = 0;
        for (h.health) |hl| if (hl.latency_ms) |ms| {
            sum += ms;
            cnt += 1;
        };
        break :blk if (cnt > 0) @intCast(sum / cnt) else null;
    };
    const cache_ratio = cacheHitRatio(h.usage);
    const perf_cards = [_]struct { title: []const u8, val: []const u8, sub: []const u8, icon: g.w.IconId, bar: ?f32 }{
        .{
            .title = tr(lang, "Throughput", "输出速率"),
            .val = if (h.usage.avg_tok_per_sec > 0) try std.fmt.allocPrint(c.temp(), "{d:.1} tok/s", .{h.usage.avg_tok_per_sec}) else "—",
            .sub = tr(lang, "Average decode speed", "平均生成速度"),
            .icon = .zap,
            .bar = null,
        },
        .{
            .title = tr(lang, "Avg Turn Latency", "平均回合耗时"),
            .val = if (avg_turn_ms) |ms|
                (if (ms >= 1000) try std.fmt.allocPrint(c.temp(), "{d}s", .{@divTrunc(ms, 1000)}) else try std.fmt.allocPrint(c.temp(), "{d} ms", .{ms}))
            else
                "—",
            .sub = tr(lang, "End-to-end turn time", "端到端响应延迟"),
            .icon = .clock,
            .bar = null,
        },
        .{
            .title = tr(lang, "Cache Hit Ratio", "缓存命中率"),
            .val = if (cache_ratio) |cr| try std.fmt.allocPrint(c.temp(), "{d:.1}%", .{cr}) else "—",
            .sub = try std.fmt.allocPrint(c.temp(), "{s} {s}", .{ try compact(c, h.usage.cache_read_tokens), tr(lang, "cached", "缓存词元") }),
            .icon = .database,
            .bar = if (cache_ratio) |cr| @as(f32, @floatCast(cr / 100.0)) else null,
        },
        .{
            .title = tr(lang, "Estimated Spend", "预估费用"),
            .val = if (est_usd) |usd| try std.fmt.allocPrint(c.temp(), "${d:.2}", .{usd}) else "$0.00",
            .sub = try std.fmt.allocPrint(c.temp(), "{d} {s} · {d} {s}", .{ h.usage.completed_runs, tr(lang, "ok", "成功"), h.usage.failed_runs, tr(lang, "err", "失败") }),
            .icon = .coins,
            .bar = null,
        },
    };
    for (perf_cards, 0..) |pc, i| {
        const q = rect(x + g.num(i % kpi_cols) * (kpi_w + 9), y + g.num(i / kpi_cols) * 78, kpi_w, 70);
        try g.panel(c, q);
        try c.icon(pc.icon, rect(q.x + 12, q.y + 9, 15, 15), c.palette.accent);
        try c.labelWeight(rect(q.x + 32, q.y + 6, q.w - 40, 20), pc.title, 12.5, .medium, c.palette.text_muted, false);
        try c.labelStyled(rect(q.x + 12, q.y + 26, q.w - 24, 24), pc.val, .{ .px = 18, .weight = .semibold, .color = c.palette.text, .tnum = true, .ellipsis = true });
        if (pc.bar) |frac| {
            try c.labelStyled(rect(q.x + 12, q.bottom() - 22, q.w - 24, 13), pc.sub, .{ .px = 10, .color = c.palette.text_muted, .tnum = true, .ellipsis = true });
            try g.w.progressBar(c, rect(q.x + 12, q.bottom() - 8, q.w - 24, 4), frac, .success);
        } else {
            try c.labelStyled(rect(q.x + 12, q.bottom() - 18, q.w - 24, 15), pc.sub, .{ .px = 10.5, .color = c.palette.text_muted, .tnum = true, .ellipsis = true });
        }
    }
    y += perf_height;

    // 5. 7-Day Quota Reset Timeline
    try paintResetTimeline(c, rect(x, y, viewport.w, 76), s);
    y += 86;

    // 6. 24h Activity Rhythm Sparkbars
    try paintActivityRhythm(c, rect(x, y, viewport.w, 122), s);
    y += 132;

    // 7. Top Models & Top Projects Breakdown
    try paintBreakdownCards(c, rect(x, y, viewport.w, breakdown_h), s);
    y += breakdown_h + 12;

    // 8. Live Active Runs Telemetry Cards
    if (h.active_runs.len > 0) {
        try c.labelWeight(rect(x + 2, y, viewport.w, 26), tr(lang, "Live Active Runs", "实时运行中的智能体"), 13.5, .semibold, c.palette.text, false);
        y += 34;
        for (h.active_runs, 0..) |run, i| {
            const q = rect(x + g.num(i % cols) * (tile_w + 9), y + g.num(i / cols) * 68, tile_w, 60);
            try g.panel(c, q);
            const ph: f32 = 0.5;
            try g.dot(c, .{ .x = q.x + 15, .y = q.y + 18 }, 4 + ph * 1.5, c.palette.run_accent);
            try c.labelWeight(rect(q.x + 28, q.y + 6, q.w - 100, 22), g.fallback(run.Kind, run.ID), 13, .semibold, c.palette.text, false);
            try g.pill(c, rect(q.right() - 70, q.y + 8, 60, 19), g.fallback(run.State, "running"), c.palette.run_accent, 10.5);
            try c.label(rect(q.x + 14, q.y + 32, q.w - 28, 20), g.fallback(run.Detail, g.fallback(run.Input, run.ThreadID)), 11.5, c.palette.text_muted, false);
        }
        y += g.num(active_runs_rows) * 68;
    }

    // 9. Runtime Health & Latency
    try c.labelWeight(rect(x + 2, y, viewport.w, 28), tr(lang, "Runtime health & latency", "运行时健康度与延迟"), 13.5, .semibold, c.palette.text, false);
    y += 34;
    if (h.health.len == 0) try c.label(rect(x + 12, y, viewport.w - 24, 36), tr(lang, "No runtime samples", "暂无运行时采样"), 13, c.palette.text_muted, false);
    for (h.health, 0..) |health, i| {
        const q = rect(x + g.num(i % cols) * (tile_w + 9), y + g.num(i / cols) * 64, tile_w, 56);
        try g.panel(c, q);
        try g.dot(c, .{ .x = q.x + 15, .y = q.y + 16 }, 3.5, if (health.available) c.palette.success else c.palette.danger);
        try c.labelWeight(rect(q.x + 27, q.y + 3, q.w - 38, 25), health.runtime, 12.5, .semibold, c.palette.text, false);
        const latency = if (health.latency_ms) |ms|
            try std.fmt.allocPrint(c.temp(), "{d} ms", .{ms})
        else
            tr(lang, "No latency sample", "无延迟采样");
        const status = if (health.available) tr(lang, "Online", "在线") else tr(lang, "Offline", "离线");
        try c.labelStyled(rect(q.x + 13, q.y + 28, q.w - 26, 20), try std.fmt.allocPrint(c.temp(), "{s}  ·  {s}", .{ status, latency }), .{ .px = 12, .color = c.palette.text_muted, .tnum = true, .ellipsis = true });
    }
}
