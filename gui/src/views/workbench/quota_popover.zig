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

pub fn providers(f: *b.Frame) ![]const Provider {
    var rows: std.ArrayList(Provider) = .empty;
    for (f.s.runtimes) |rt| {
        const quota = rt.Quota orelse continue;
        const id = models.runtimeID(rt);
        for (f.s.quotas) |q| {
            if (b.same(id, q.provider_id)) break;
        } else {
            try rows.append(f.c.temp(), .{ .provider_id = id, .provider_name = rt.Name, .plan = if (rt.Account) |account| account.plan else "", .quota = quota });
        }
    }
    if (rows.items.len == 0) return f.s.quotas;
    try rows.appendSlice(f.c.temp(), f.s.quotas);
    return rows.items;
}

fn buckets(q: Provider) []const Bucket {
    return if (q.quota) |v| v.buckets orelse &.{} else &.{};
}

fn remaining(bucket: Bucket) f32 {
    return @floatCast(std.math.clamp(100 - bucket.used_percent, 0, 100));
}

fn tightest(q: Provider) ?f32 {
    const list = buckets(q);
    if (list.len == 0) return null;
    var pct: f32 = 100;
    for (list) |bucket| pct = @min(pct, remaining(bucket));
    return pct;
}

fn summary(f: *b.Frame) ?f32 {
    const model = b.composer.selection(f);
    var overall: ?f32 = null;
    var active: ?f32 = null;
    for (f.quota_providers) |q| {
        const pct = tightest(q) orelse continue;
        overall = @min(overall orelse 100, pct);
        if (b.same(models.canonical(q.provider_id), b.fallback(model.provider, model.runtime))) active = @min(active orelse 100, pct);
    }
    if (overall) |pct| return if (pct <= 20) pct else active orelse pct;
    return null;
}

fn health(c: *b.C, pct: f32) Color {
    return if (pct <= 5) c.palette.danger else if (pct <= 30) c.palette.warning else if (pct <= 60) c.palette.accent else c.palette.success;
}

fn fuel(c: *b.C, r: b.R, pct: f32, ink: Color, track: Color) !void {
    try c.box(r, r.h / 2, track);
    if (pct > 0) try c.box(rect(r.x, r.y, r.w * pct / 100, r.h), r.h / 2, ink);
}

fn percent(c: *b.C, r: b.R, pct: f32, ink: Color) !void {
    const label = try std.fmt.allocPrint(c.temp(), "{d:.0}%", .{@round(pct)});
    var line = try c.text.layoutLines(c.temp(), label, .{ .px = 11.5 * c.scale, .weight = .semibold, .tnum = true }, r.w * c.scale, .none, true);
    defer line.deinit();
    try line.emitGlyphs(c.scene, r.right() * c.scale - line.metrics.width, (r.y + r.h / 2) * c.scale - line.line_height / 2, ink);
}

fn pillColors(p: b.ui.theme.Palette) struct { bg: Color, hov: Color, track: Color, bar: Color } {
    if (p.dark) {
        return .{
            .bg = alpha(b.ui.theme.hex(0xffffff), 0.085),
            .hov = alpha(b.ui.theme.hex(0xffffff), 0.135),
            .track = alpha(b.ui.theme.hex(0xffffff), 0.14),
            .bar = switch (p.preset) {
                .spring_missive => b.ui.theme.hex(0x4ac2b2),
                .nebula => b.ui.theme.hex(0xa78bfa),
                .graphite => alpha(b.ui.theme.hex(0xffffff), 0.80),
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
    };
}

pub fn headerPill(f: *b.Frame, right: f32, y: f32) !b.R {
    const c = f.c;
    const s = f.s;
    const pct = summary(f);
    const label = s.tr("Quota", "配额速览");
    const tw = try b.textWidth(c, label, 11.5, .medium);
    const width = 36 + tw + @as(f32, if (pct != null) 78 else 0);
    const r = rect(right - width, y, width, 28);
    const hit = try c.control(b.id("hud.open"), r, true);
    if (hit.clicked) {
        s.quota_open = !s.quota_open;
        if (s.quota_open) {
            s.quota_list.scrollTo(0);
            if (pct == null and !s.quotas_loading) try f.emit(.refresh_quotas);
        }
    }
    const highlighted = hit.hovered or s.quota_open;
    const cols = pillColors(c.palette);
    const bg = if (highlighted) cols.hov else cols.bg;
    const border_col: Color = if (hit.focused and c.focus_visible)
        c.palette.focus
    else if (highlighted)
        c.palette.border
    else
        .{ 0, 0, 0, 0 };
    try c.border(r, 14, bg, border_col, 1 / c.scale);
    try c.icon(.puzzle, rect(r.x + 9, y + 8, 12, 12), c.palette.text_muted);
    try c.labelWeight(rect(r.x + 26, y, tw + 1, 28), label, 11.5, .medium, c.palette.text, false);
    if (pct) |value| {
        const ink = if (value <= 20) health(c, value) else cols.bar;
        try fuel(c, rect(r.x + 33 + tw, y + 11.75, 36, 4.5), value, ink, cols.track);
        try percent(c, rect(r.right() - 43, y, 34, 28), value, if (value <= 20) ink else c.palette.text);
    }
    return r;
}

fn name(q: Provider) []const u8 {
    const id = models.canonical(q.provider_id);
    if (b.same(id, "codex")) return "Codex";
    if (b.p.canonicalRuntimeId(id).len > 0) return models.runtimeName(id);
    return b.fallback(q.provider_name, q.provider_id);
}

fn window(s: *b.WorkbenchState, bucket: Bucket) []const u8 {
    if (bucket.window_minutes == 300 or b.same(bucket.label, "5h") or b.same(bucket.label, "rolling")) return s.tr("5-hour window", "5 小时窗口");
    if (bucket.window_minutes == 10080 or b.same(bucket.label, "7d") or b.contains(bucket.label, "week")) return s.tr("7-day window", "7 天窗口");
    if (bucket.window_minutes == 1440 or b.same(bucket.label, "1d")) return s.tr("Daily window", "每日窗口");
    if (bucket.window_minutes >= 40320 or b.contains(bucket.label, "month")) return s.tr("Monthly window", "每月窗口");
    return b.fallback(bucket.label, b.fallback(bucket.id, s.tr("Quota window", "配额窗口")));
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

    fn nextDay(start: LocalTime, end: LocalTime) bool {
        return (start.year == end.year and end.yearday == start.yearday + 1) or
            (end.year == start.year + 1 and start.month == 11 and start.day == 31 and end.yearday == 0);
    }
};

fn countdown(f: *b.Frame, stamp: i64) ![]const u8 {
    const reset = if (stamp >= 1_000_000_000_000) @divTrunc(stamp, 1000) else stamp;
    if (reset <= 0 or f.s.now_unix <= 0) return "";
    if (reset <= f.s.now_unix) return f.s.tr("Resets soon", "即将刷新");
    const mins = std.math.divCeil(i64, reset - f.s.now_unix, 60) catch unreachable;
    const hours = @divTrunc(mins, 60);
    // Short waits use elapsed time. For later resets the local clock is easier to scan.
    if (hours >= 3 and hours < 49) {
        if (LocalTime.from(f.s.now_unix)) |now| if (LocalTime.from(reset)) |end| {
            const day = if (end.year == now.year and end.yearday == now.yearday) f.s.tr("Today", "今天") else if (now.nextDay(end)) f.s.tr("Tomorrow", "明天") else "";
            if (day.len > 0) return std.fmt.allocPrint(f.c.temp(), "{s} {d:0>2}:{d:0>2}", .{ day, @as(u8, @intCast(end.hour)), @as(u8, @intCast(end.minute)) });
        };
    }
    const en = f.s.language == .en;
    if (hours >= 24) {
        const args = .{ @divTrunc(hours, 24), @mod(hours, 24) };
        return if (en) std.fmt.allocPrint(f.c.temp(), "Resets in {d}d {d}h", args) else std.fmt.allocPrint(f.c.temp(), "{d} 天 {d} 小时后重置", args);
    }
    const args = .{ hours, @mod(mins, 60) };
    return if (en) std.fmt.allocPrint(f.c.temp(), "Resets in {d}h {d}m", args) else std.fmt.allocPrint(f.c.temp(), "{d} 小时 {d} 分钟后重置", args);
}

fn detail(s: *b.WorkbenchState, q: Provider) []const u8 {
    if (q.@"error".len > 0) return q.@"error";
    if (q.balance.len > 0) return q.balance;
    if (buckets(q).len == 0) return if (q.quota != null and q.quota.?.unlimited) s.tr("Unlimited", "无限制") else s.tr("No quota windows", "暂无配额窗口");
    return "";
}

fn sectionHeight(s: *b.WorkbenchState, q: Provider) f32 {
    return 46 + 40 * b.num(buckets(q).len) + @as(f32, if (detail(s, q).len > 0) 20 else 0);
}

fn section(c: *b.C, index: usize, area: b.R) !void {
    const f = b.Frame.get(c);
    const q = f.quota_providers[index];
    const s = f.s;
    const r = area.inset(.symmetric(8, 0));
    if (index > 0) try c.box(rect(r.x, r.y, r.w, 1), 0, c.palette.border_subtle);
    const pct = tightest(q);
    const gauge = rect(r.right() - 26, r.y + 8, 26, 26);
    const ink = if (q.@"error".len > 0) c.palette.danger else if (pct) |v| health(c, v) else c.palette.text_muted;
    const status = if (q.@"error".len > 0) s.tr("Error", "错误") else if (pct == null) s.tr("No data", "暂无数据") else if (pct.? <= 5) s.tr("Critical", "紧张") else if (pct.? <= 30) s.tr("Low", "偏低") else s.tr("Healthy", "正常");
    const width = 14 + try b.textWidth(c, status, 10, .semibold);
    const badge = rect((if (pct != null) gauge.x - 7 else r.right()) - width, r.y + 12, width, 18);
    try c.agentTile(q.provider_id, rect(r.x, r.y + 9, 24, 24), false);
    const x = r.x + 32;
    try c.labelWeight(rect(x, r.y + (if (q.plan.len > 0) @as(f32, 3) else 10), @max(0, badge.x - 5 - x), 22), name(q), 12.5, .semibold, c.palette.text, false);
    try c.label(rect(x, r.y + 23, @max(0, badge.x - 5 - x), 15), q.plan, 10.5, c.palette.text_muted, false);
    try c.box(badge, 9, alpha(ink, 0.13));
    try c.labelWeight(badge, status, 10, .semibold, ink, true);
    if (pct) |v| try b.ui.kubai_motion.paintArcGauge(c, gauge, 2.5, v, ink, alpha(c.palette.text, 0.14));
    var y = r.y + 42;
    for (buckets(q)) |bucket| {
        if (y + 40 >= c.layer.clip.y and y < c.layer.clip.bottom()) {
            const v = remaining(bucket);
            const color = health(c, v);
            const label = window(s, bucket);
            const eta = try countdown(f, bucket.resets_at);
            const eta_width = @min(r.w * 0.45, try b.textWidth(c, eta, 10, .regular) + 2);
            const row = rect(r.x, y, r.w, 20);
            try c.labelWeight(rect(row.x, y, @max(0, row.w - 48 - eta_width), 20), label, 11.5, .medium, c.palette.text, false);
            try c.labelStyled(rect(row.right() - 43 - eta_width, y, eta_width, 20), eta, .{ .px = 10, .align_x = .right, .color = c.palette.text_muted });
            try percent(c, rect(row.right() - 38, y, 38, 20), v, color);
            try fuel(c, rect(row.x, y + 24, row.w, 4.5), v, color, alpha(color, 0.16));
        }
        y += 40;
    }
    try c.label(rect(r.x, y, r.w, 20), detail(s, q), 11, ink, false);
}

fn paintQueryShimmerBar(c: *b.C, r: b.R, active: bool) !f32 {
    const fold = try c.tween(b.id("quota.shimmer.fold"), if (active) 1.0 else 0.0, 0.16, .softEase);
    const mem = try c.memory(b.id("quota.shimmer"));
    if (active and !mem.flag) {
        mem.flag = true;
        mem.stamp = c.now;
    } else if (!active) {
        mem.flag = false;
    }
    if (fold <= 0.01 or r.w <= 1) return 0;
    const track_r = rect(r.x, r.y, r.w, 3);
    const rad: f32 = 1.5;
    const track_col = alpha(c.palette.accent, (if (c.palette.dark) @as(f32, 0.18) else 0.14) * fold);
    try c.box(track_r, rad, track_col);
    if (c.scheduler.reduce_motion) {
        const bw = track_r.w * 0.44;
        try c.box(rect(track_r.x + (track_r.w - bw) * 0.5, track_r.y, bw, track_r.h), rad, alpha(c.palette.accent, 0.55 * fold));
    } else if (active) {
        const elapsed = @max(0.0, c.now - mem.stamp);
        const u: f32 = @floatCast(@mod(elapsed, 1.2) / 1.2);
        const eased = u * u * (3.0 - 2.0 * u);
        const bar_w = @max(track_r.w * 0.36, 28.0);
        const raw_x = track_r.x - bar_w + (track_r.w + bar_w) * eased;
        const x0 = @max(raw_x, track_r.x);
        const x1 = @min(raw_x + bar_w, track_r.right());
        if (x1 > x0 + 0.5) {
            try c.box(rect(x0, track_r.y, x1 - x0, track_r.h), rad, alpha(c.palette.accent, 0.88 * fold));
        }
        c.scheduleWake(0.033);
    }
    return 7.0 * fold;
}

fn content(c: *b.C, r: b.R) !void {
    const f = b.Frame.get(c);
    const s = f.s;
    const inner = r.inset(.all(12));
    const refresh = rect(inner.right() - 108, inner.y, 108, 26);
    try c.icon(.gauge, rect(inner.x + 2, inner.y + 5, 16, 16), c.palette.accent);
    try c.labelWeight(rect(inner.x + 24, inner.y, @max(0, refresh.x - inner.x - 26), 26), s.tr("Quota snapshot", "配额速览"), 14, .semibold, c.palette.text, false);
    const v = try c.control(b.id("quota.refresh"), refresh, !s.quotas_loading);
    try c.border(refresh, 10, if (v.hovered) c.palette.surface_hover else c.palette.surface, c.palette.border_subtle, 1);
    const mark = rect(refresh.x + 8, refresh.y + 6, 14, 14);
    if (s.quotas_loading) try b.ui.kubai_motion.paintIcon(c, .loader, mark, c.workbench_time, b.ui.kubai_motion.resolveThemeColors(c.palette, .tool_wait), 1, true) else try c.icon(.refresh, mark, c.palette.accent);
    try c.labelWeight(rect(mark.right() + 4, refresh.y, refresh.w - 30, refresh.h), s.tr("Refresh quota", "刷新配额"), 11.5, .medium, c.palette.text, true);
    if (v.clicked) try f.emit(.refresh_quotas);
    const shimmer_h = try paintQueryShimmerBar(c, rect(inner.x, inner.y + 30, inner.w, 3), s.quotas_loading);
    const body = rect(inner.x, inner.y + 34 + shimmer_h, inner.w, @max(0, inner.h - 70 - shimmer_h));
    if (f.quota_providers.len == 0) {
        try c.label(body, s.tr("No synced quota data. Click Refresh quota.", "暂无已同步的配额数据，点击右上角刷新"), 12, c.palette.text_muted, true);
    } else if (!body.isEmpty()) {
        try b.w.virtualListView(c, b.id("quota.list"), body, &s.quota_list, f.quota_providers.len, section);
    }
    const footer = rect(inner.x, inner.bottom() - 29, inner.w, 29);
    if ((try b.w.button(c, b.id("quota.cockpit"), footer, .{ .label = s.tr("Open Quota Cockpit →", "打开完整配额驾驶舱 →"), .variant = .subtle })).clicked) {
        s.quota_open = false;
        try f.emit(.{ .switch_studio_mode = .hud });
    }
}

pub fn paint(f: *b.Frame) !void {
    const s = f.s;
    try s.quota_list.setItemCount(f.quota_providers.len);
    for (f.quota_providers, 0..) |q, i| s.quota_list.updateItemHeight(i, sectionHeight(s, q));
    const height: f32 = @floatCast(s.quota_list.totalHeight());
    const room = @max(s.quota_rect.y - f.c.viewport.y, f.c.viewport.bottom() - s.quota_rect.bottom());
    const h = @min(520, @max(0, room - 8), 94 + @max(48, height));
    _ = try b.w.popover(f.c, b.id("quota.pop"), s.quota_rect, .{ .w = 392, .h = h }, &s.quota_open, content);
}
