const std = @import("std");
const app = @import("app");
const p = app.protocol;
const g = @import("drawing.zig");
const studio = @import("mod.zig");
const rect = g.rect;
const Rect = g.Rect;
pub const Period = enum { daily, weekly, monthly };
pub const Provider = struct {
    id: []const u8,
    name: []const u8,
    bucket: ?p.QuotaBucket = null,
    unlimited: bool = false,
    note: []const u8 = "",
    settings_tab: u8 = 1,
};
const standard = [_]Provider{
    .{ .id = "codex", .name = "Codex" },   .{ .id = "claude", .name = "Claude" }, .{ .id = "agy", .name = "Agy" },
    .{ .id = "gemini", .name = "Gemini" }, .{ .id = "pi", .name = "Pi" },         .{ .id = "custom", .name = "Custom providers", .settings_tab = 10 },
};
pub const Health = struct { runtime: []const u8, available: bool, latency_ms: ?u32 = null };
pub const State = struct {
    daemon: p.ConnectInfo = .{},
    usage: p.UsageStats = .{},
    estimated_usd: ?f64 = null,
    providers: []const Provider = &standard,
    health: []const Health = &.{},
    unix_seconds: i64 = 0,
    clock_at: f64 = 0,
    period: Period = .daily,
    scroll: f32 = 0,
    chart: Rect = .{},
    hovered_bucket: ?usize = null,

    /// Borrow the latest daemon and usage snapshots through this frame.
    pub fn readStore(h: *State, store: *const app.AppStore) void {
        h.daemon = if (store.daemon) |d| d.value else .{ .ActiveRuns = @intCast(store.active_runs.len) };
        h.usage = if (store.usage) |stats| stats.value else .{};
    }
    /// Synchronize wall time with the UI's monotonic clock when quotas arrive.
    pub fn setClock(h: *State, unix: i64, now: f64) void {
        h.unix_seconds = unix;
        h.clock_at = now;
    }
};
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
    // March-based Gregorian year makes leap-day arithmetic uniform.
    const y = @as(i64, year) - @intFromBool(month <= 2);
    const m = @as(i64, month) + (if (month <= 2) @as(i64, 9) else -3);
    const ordinal = 365 * y + @divFloor(y, 4) - @divFloor(y, 100) + @divFloor(y, 400) + @divFloor(153 * m + 2, 5) + day - 1;
    // 1970-01-01 (ordinal 719468) was Thursday. Weeks begin Monday.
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
fn countdown(c: *g.C, reset: i64, now: i64) ![]const u8 {
    if (reset <= 0 or now <= 0) return "Reset unavailable";
    if (reset <= now) return "Reset due";
    const minutes = @divFloor((reset - now) +| 59, 60);
    if (minutes >= 1440) return std.fmt.allocPrint(c.temp(), "Resets in {d}d {d}h", .{ @divFloor(minutes, 1440), @mod(@divFloor(minutes, 60), 24) });
    return std.fmt.allocPrint(c.temp(), "Resets in {d}h {d}m", .{ @divFloor(minutes, 60), @mod(minutes, 60) });
}
fn quota(c: *g.C, r: Rect, provider: Provider, s: *studio.StudioState) !void {
    try g.panel(c, r);
    try c.runtimeBrand(provider.id, rect(r.x + 12, r.y + 10, 18, 18), null);
    try c.label(rect(r.x + 37, r.y + 5, r.w - 77, 28), provider.name, 15, c.palette.text, false);
    if (try g.iconButton(c, g.itemId(g.id("hud.provider"), provider.id), rect(r.right() - 35, r.y + 5, 26, 25), .external_link, "Provider settings")) s.emit(.{ .hud_open_settings_tab = provider.settings_tab });
    if (provider.bucket) |bucket| {
        const used: u64 = if (std.math.isFinite(bucket.used_percent)) @intFromFloat(@round(std.math.clamp(bucket.used_percent, 0, 100))) else 0;
        try g.w.quotaMeter(c, rect(r.x + 12, r.y + 34, r.w - 24, 27), g.fallback(bucket.label, "Quota used (%)"), used, 100, if (used >= 90) .danger else if (used >= 75) .warning else .success);
        const now = if (s.hud.unix_seconds > 0) s.hud.unix_seconds +| @as(i64, @intFromFloat(@max(0, c.now - s.hud.clock_at))) else 0;
        try c.label(rect(r.x + 12, r.y + 64, r.w - 24, 20), try countdown(c, bucket.resets_at, now), 11, c.palette.text_muted, false);
    } else {
        try c.label(rect(r.x + 12, r.y + 38, r.w - 24, 27), g.fallback(provider.note, if (provider.unlimited) "Unlimited" else "Quota unavailable"), 13, c.palette.text_muted, false);
    }
}
fn usageChart(c: *g.C, r: Rect, s: *studio.StudioState) !void {
    const h = &s.hud;
    try g.panel(c, r);
    try c.label(rect(r.x + 14, r.y + 7, r.w - 254, 28), "Token usage", 17, c.palette.text, false);
    const switcher = try g.w.segmentedControl(c, g.id("hud.period"), rect(r.right() - 237, r.y + 7, 223, 29), &.{ "Daily", "Weekly", "Monthly" }, @backingInt(h.period));
    h.period = @fromBackingInt(@intCast(switcher.index));
    const all = try buckets(c.temp(), h.usage.daily orelse &.{}, h.period);
    const data = all[all.len -| 31..];
    const plot = rect(r.x + 17, r.y + 51, r.w - 34, r.h - 84);
    h.chart = plot;
    h.hovered_bucket = null;
    if (data.len == 0) {
        try c.label(plot, "No usage recorded", 14, c.palette.text_muted, true);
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
    try c.label(rect(plot.x, plot.bottom() + 5, 115, 21), data[0].first, 11, c.palette.text_muted, false);
    try c.label(rect(plot.x + 115, plot.bottom() + 5, plot.w - 230, 21), "3-bucket average", 11, c.palette.warning, true);
    try c.label(rect(plot.right() - 89, plot.bottom() + 5, 89, 21), data[data.len - 1].last, 11, c.palette.text_muted, true);
    if (h.hovered_bucket) |ix| {
        const current = data[ix];
        const range = if (std.mem.eql(u8, current.first, current.last)) current.first else try std.fmt.allocPrint(c.temp(), "{s} – {s}", .{ current.first, current.last });
        const tip_w = @min(260, plot.w);
        const q = rect(std.math.clamp(c.pointer.x + 10, plot.x, plot.right() - tip_w), plot.y + 2, tip_w, 43);
        try c.border(q, 7, c.palette.panel_opaque, c.palette.border_strong, 1);
        try c.label(rect(q.x + 8, q.y + 1, q.w - 16, 20), range, 11, c.palette.text_muted, false);
        try c.label(rect(q.x + 8, q.y + 20, q.w - 16, 20), try std.fmt.allocPrint(c.temp(), "{d} tokens", .{current.tokens}), 13, c.palette.text, false);
    }
}

pub fn paint(c: *g.C, r: Rect, s: *studio.StudioState) !void {
    const h = &s.hud;
    try g.title(c, rect(r.x + 15, r.y + 8, r.w - 270, 35), .gauge, "Telemetry dashboard");
    if (try g.button(c, g.id("hud.settings"), rect(r.right() - 253, r.y + 9, 109, 31), "Usage settings", .subtle)) s.emit(.{ .hud_open_settings_tab = 4 });
    if (try g.button(c, g.id("hud.refresh"), rect(r.right() - 135, r.y + 9, 121, 31), "Refresh quotas", .secondary)) s.emit(.hud_refresh_quotas);
    const viewport = rect(r.x + 12, r.y + 55, r.w - 24, r.h - 62);
    const owner = g.id("hud.scroll");
    const clip = try g.Clip.begin(c, viewport, owner);
    defer clip.end(c);
    try c.region(owner, viewport, false, .default);
    const cols: usize = if (viewport.w >= 760) 3 else if (viewport.w >= 440) 2 else 1;
    const kpi_cols: usize = if (viewport.w >= 550) 4 else 2;
    const kpi_height = 88 * g.num(4 / kpi_cols);
    const quota_height = 97 * g.num((h.providers.len + cols - 1) / cols);
    const health_rows = (@max(1, h.health.len) + cols - 1) / cols;
    const content = kpi_height + 38 + quota_height + 206 + 38 + g.num(health_rows) * 64;
    g.wheelOffset(c, owner, &h.scroll, content, viewport.h);
    const x = viewport.x;
    var y = viewport.y - h.scroll;
    const kpi_w = (viewport.w - g.num(kpi_cols - 1) * 9) / g.num(kpi_cols);
    const counts = [_]i64{ h.daemon.ActiveRuns, h.daemon.ActiveDAGRuns, h.daemon.ActiveTerminals, h.usage.total_tokens };
    const icons = [_]g.w.IconId{ .activity, .workflow_dag, .terminal, .coins };
    for ([_][]const u8{ "Active runs", "Active DAGs", "Active terminals", "Total tokens" }, counts, icons, 0..) |label, n, icon, i| {
        const q = rect(x + g.num(i % kpi_cols) * (kpi_w + 9), y + g.num(i / kpi_cols) * 88, kpi_w, 79);
        try g.panel(c, q);
        try c.icon(icon, rect(q.x + 12, q.y + 10, 16, 16), c.palette.icon_muted);
        try c.label(rect(q.x + 35, q.y + 6, q.w - 44, 24), label, 13, c.palette.text_muted, false);
        try c.label(rect(q.x + 13, q.y + 33, q.w - 24, 34), try compact(c, n), 24, c.palette.text, false);
        if (i == 0 and n > 0 and !q.intersect(viewport).isEmpty()) {
            const phase = s.pulse(c);
            const pt = g.Point{ .x = q.right() - 20, .y = q.y + 51 };
            try g.dot(c, pt, 6 + phase * 3, g.theme.withAlpha(c.palette.run_accent, 0.16 + phase * 0.12));
            try g.dot(c, pt, 3.5, c.palette.run_accent);
        }
        if (i == 3) {
            const cost = if (h.estimated_usd) |usd| try std.fmt.allocPrint(c.temp(), "Est. ${d:.2}", .{usd}) else "Est. cost unavailable";
            try c.label(rect(q.x + 13, q.bottom() - 17, q.w - 22, 16), cost, 10, c.palette.text_muted, false);
        }
    }
    y += kpi_height;
    try c.label(rect(x + 2, y, viewport.w, 31), "Provider quotas", 17, c.palette.text, false);
    y += 38;
    const tile_w = (viewport.w - 9 * g.num(cols - 1)) / g.num(cols);
    for (h.providers, 0..) |provider, i| try quota(c, rect(x + g.num(i % cols) * (tile_w + 9), y + g.num(i / cols) * 97, tile_w, 88), provider, s);
    y += quota_height;
    try usageChart(c, rect(x, y, viewport.w, 196), s);
    y += 206;
    try c.label(rect(x + 2, y, viewport.w, 31), "Runtime health & latency", 17, c.palette.text, false);
    y += 38;
    if (h.health.len == 0) try c.label(rect(x + 12, y, viewport.w - 24, 36), "No runtime samples", 13, c.palette.text_muted, false);
    for (h.health, 0..) |health, i| {
        const q = rect(x + g.num(i % cols) * (tile_w + 9), y + g.num(i / cols) * 64, tile_w, 56);
        try g.panel(c, q);
        try g.dot(c, .{ .x = q.x + 15, .y = q.y + 16 }, 3.5, if (health.available) c.palette.success else c.palette.danger);
        try c.label(rect(q.x + 27, q.y + 3, q.w - 38, 25), health.runtime, 14, c.palette.text, false);
        const latency = if (health.latency_ms) |ms| try std.fmt.allocPrint(c.temp(), "{d} ms", .{ms}) else "No latency sample";
        try c.label(rect(q.x + 13, q.y + 28, q.w - 26, 20), try std.fmt.allocPrint(c.temp(), "{s}  ·  {s}", .{ if (health.available) "Online" else "Offline", latency }), 12, c.palette.text_muted, false);
    }
}
