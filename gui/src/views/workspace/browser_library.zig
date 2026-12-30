//! Real-browser Bookmarks, History, and Downloads manager + toolbar popovers.
//! Styled to match Kephal's Atelier Liquid Glass surface hierarchy across all
//! 7 themes (Light/Dark), wide 2-column & compact narrow layouts, and 0 FPS at rest.
const std = @import("std");
const ui = @import("ui");
const core = @import("core");
const rich = @import("rich");
const ws = @import("mod.zig");
const bv = @import("browser_view.zig");
const tr = ws.tr;
const Sink = ws.ActionSink;
const w = ui.widgets;
const C = w.UiContext;
const Rect = w.Rect;
const rect = w.rect;
const shm = rich.browser_shm;
const Record = shm.BrowserTabRecord;
const num = ui.scene.number;

pub const HistoryRange = enum(u8) { all = 0, today = 1, yesterday = 2, week = 3 };
pub const DownloadFilter = enum(u8) { all = 0, active = 1, completed = 2, stopped = 3 };

fn id(comptime name: []const u8) u64 {
    return std.hash.Wyhash.hash(0, "workspace.browser.lib." ++ name);
}

pub const search_id = id("search");
pub const search_clear_id = id("search.clear");
pub const close_id = id("close");
pub const back_to_page_id = id("back.page");
pub const add_current_bookmark_id = id("bm.add.current");
pub const clear_history_trigger_id = id("hist.clear.trigger");
pub const clear_history_confirm_id = id("hist.clear.confirm");
pub const clear_history_cancel_id = id("hist.clear.cancel");
pub const bookmark_title_id = id("bm.pop.title");
pub const bookmark_done_id = id("bm.pop.done");
pub const bookmark_remove_id = id("bm.pop.remove");
pub const dl_pop_open_all_id = id("dl.pop.all");

pub fn isDownloadActive(state: []const u8) bool {
    return std.ascii.eqlIgnoreCase(state, "in_progress") or
        std.ascii.eqlIgnoreCase(state, "downloading") or
        std.ascii.eqlIgnoreCase(state, "pending") or
        std.ascii.eqlIgnoreCase(state, "waiting") or
        std.ascii.eqlIgnoreCase(state, "paused");
}

pub fn isDownloadCompleted(state: []const u8) bool {
    return std.ascii.eqlIgnoreCase(state, "completed") or std.ascii.eqlIgnoreCase(state, "complete");
}

pub fn activeDownloadCount(downloads: []const shm.BrowserDownload) usize {
    var n: usize = 0;
    for (downloads) |dl| {
        if (isDownloadActive(dl.state)) n += 1;
    }
    return n;
}

pub fn downloadStatusLabel(lang: ws.Language, state: []const u8) []const u8 {
    if (std.ascii.eqlIgnoreCase(state, "in_progress") or std.ascii.eqlIgnoreCase(state, "downloading")) {
        return tr(lang, "Downloading", "下载中");
    }
    if (std.ascii.eqlIgnoreCase(state, "pending") or std.ascii.eqlIgnoreCase(state, "waiting")) {
        return tr(lang, "Starting", "等待中");
    }
    if (std.ascii.eqlIgnoreCase(state, "paused")) return tr(lang, "Paused", "已暂停");
    if (std.ascii.eqlIgnoreCase(state, "canceled") or std.ascii.eqlIgnoreCase(state, "cancelled")) {
        return tr(lang, "Canceled", "已取消");
    }
    if (isDownloadCompleted(state)) return tr(lang, "Completed", "已完成");
    if (std.ascii.eqlIgnoreCase(state, "failed") or std.ascii.eqlIgnoreCase(state, "interrupted")) {
        return tr(lang, "Failed", "下载失败");
    }
    return if (state.len > 0) state else tr(lang, "Unknown", "未知");
}

pub fn downloadStatusTone(state: []const u8) w.Tone {
    if (isDownloadCompleted(state)) return .success;
    if (std.ascii.eqlIgnoreCase(state, "paused")) return .warning;
    if (std.ascii.eqlIgnoreCase(state, "failed") or std.ascii.eqlIgnoreCase(state, "interrupted")) return .danger;
    if (std.ascii.eqlIgnoreCase(state, "canceled") or std.ascii.eqlIgnoreCase(state, "cancelled")) return .neutral;
    if (isDownloadActive(state)) return .accent;
    return .neutral;
}

pub fn formatBytes(buf: []u8, bytes: u64) []const u8 {
    if (bytes < 1024) return std.fmt.bufPrint(buf, "{d} B", .{bytes}) catch "";
    const kb = @as(f64, @floatFromInt(bytes)) / 1024.0;
    if (kb < 1024.0) return std.fmt.bufPrint(buf, "{d:.1} KB", .{kb}) catch "";
    const mb = kb / 1024.0;
    if (mb < 1024.0) return std.fmt.bufPrint(buf, "{d:.1} MB", .{mb}) catch "";
    const gb = mb / 1024.0;
    return std.fmt.bufPrint(buf, "{d:.2} GB", .{gb}) catch "";
}

pub fn extractHost(url: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, url, " \t\r\n");
    if (trimmed.len == 0) return "";
    if (std.ascii.startsWithIgnoreCase(trimmed, "file://")) return "local file";
    const after_scheme = if (std.mem.indexOf(u8, trimmed, "://")) |idx| trimmed[idx + 3 ..] else trimmed;
    const end = std.mem.indexOfAny(u8, after_scheme, "/?#") orelse after_scheme.len;
    const authority = after_scheme[0..end];
    const host = if (std.mem.lastIndexOfScalar(u8, authority, '@')) |at| authority[at + 1 ..] else authority;
    if (std.ascii.startsWithIgnoreCase(host, "www.") and host.len > 4) return host[4..];
    return host;
}

fn isLocalHost(host: []const u8) bool {
    return std.ascii.startsWithIgnoreCase(host, "localhost") or
        std.mem.startsWith(u8, host, "127.") or
        std.mem.startsWith(u8, host, "[::1]") or
        std.mem.startsWith(u8, host, "0.0.0.0");
}

pub fn formatDisplayUrl(a: std.mem.Allocator, url: []const u8) ![]const u8 {
    const trimmed = std.mem.trim(u8, url, " \t\r\n");
    if (trimmed.len == 0) return "";
    const body = if (std.ascii.startsWithIgnoreCase(trimmed, "https://"))
        trimmed[8..]
    else if (std.ascii.startsWithIgnoreCase(trimmed, "http://"))
        trimmed[7..]
    else
        trimmed;
    const without_www = if (std.ascii.startsWithIgnoreCase(body, "www.") and body.len > 4) body[4..] else body;
    const clean = std.mem.trimEnd(u8, without_www, "/");
    if (clean.len <= 84) return clean;
    return std.fmt.allocPrint(a, "{s}…", .{clean[0..80]});
}

fn matchesQuery(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn dateDaysFromYmd(year: i64, month: i64, day: i64) i64 {
    const y = year - @as(i64, @intFromBool(month <= 2));
    const era = @divFloor(if (y >= 0) y else y - 399, 400);
    const yoe = y - era * 400;
    const doy = @divFloor(153 * (month + (if (month > 2) @as(i64, -3) else 9)) + 2, 5) + day - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

pub fn parseIsoDateDays(raw: []const u8) ?i64 {
    if (raw.len < 10 or raw[4] != '-' or raw[7] != '-') return null;
    const y = std.fmt.parseInt(i64, raw[0..4], 10) catch return null;
    const m = std.fmt.parseInt(i64, raw[5..7], 10) catch return null;
    const d = std.fmt.parseInt(i64, raw[8..10], 10) catch return null;
    if (m < 1 or m > 12 or d < 1 or d > 31) return null;
    return dateDaysFromYmd(y, m, d);
}

pub fn parseIsoHm(raw: []const u8) ?[]const u8 {
    if (raw.len < 16) return null;
    if ((raw[10] != 'T' and raw[10] != 't' and raw[10] != ' ') or raw[13] != ':') return null;
    if (!std.ascii.isDigit(raw[11]) or !std.ascii.isDigit(raw[12]) or !std.ascii.isDigit(raw[14]) or !std.ascii.isDigit(raw[15])) return null;
    return raw[11..16];
}

pub const DateBucket = enum(u8) {
    today = 0,
    yesterday = 1,
    week = 2,
    older = 3,
    recent = 4,

    pub fn label(self: DateBucket, lang: ws.Language) []const u8 {
        return switch (self) {
            .today => tr(lang, "Today", "今天"),
            .yesterday => tr(lang, "Yesterday", "昨天"),
            .week => tr(lang, "Past 7 days", "最近 7 天"),
            .older => tr(lang, "Older", "更早"),
            .recent => tr(lang, "Recently visited", "最近访问"),
        };
    }
};

pub fn historyBucket(visited_at: []const u8, today_days: ?i64) DateBucket {
    const entry_days = parseIsoDateDays(visited_at) orelse return .recent;
    const ref_days = today_days orelse return .today;
    const diff = ref_days - entry_days;
    if (diff <= 0) return .today;
    if (diff == 1) return .yesterday;
    if (diff <= 7) return .week;
    return .older;
}

fn referenceTodayDays(s: *const bv.State) ?i64 {
    if (s.now_unix > 86400) return @divFloor(s.now_unix, 86400);
    var best: ?i64 = null;
    for (s.history) |entry| {
        if (parseIsoDateDays(entry.visited_at)) |d| {
            if (best == null or d > best.?) best = d;
        }
    }
    return best;
}

fn isBookmarked(s: *const bv.State, url: []const u8) bool {
    if (url.len == 0) return false;
    for (s.bookmarks) |bm| if (std.mem.eql(u8, bm.url, url)) return true;
    return false;
}

fn copyWithFeedback(c: *C, s: *bv.State, copy_key: u64, text: []const u8) void {
    if (c.clipboard) |cb| {
        cb.write(cb.context, text) catch {};
    } else if (c.window) |win| {
        win.clipboardWrite(text) catch {};
    }
    s.copied_key = copy_key;
    s.copied_until = c.now + 1.4;
    c.scheduleWake(1.4);
    c.requestFrame();
}

fn paintSiteMedallion(c: *C, r: Rect, url: []const u8) !void {
    const p = c.palette;
    const host = extractHost(url);
    const rad = @min(8.0, r.h * 0.28);
    if (std.ascii.startsWithIgnoreCase(url, "file://")) {
        try c.border(r, rad, p.surface_raised, p.border_subtle, 1 / c.scale);
        try c.icon(.file_text, r.inset(.all(r.h * 0.24)), p.icon_muted);
        return;
    }
    if (isLocalHost(host)) {
        try c.border(r, rad, p.accent_surface, ui.theme.withAlpha(p.accent, 0.26), 1 / c.scale);
        try c.icon(.terminal, r.inset(.all(r.h * 0.24)), p.accent);
        return;
    }
    if (host.len == 0) {
        try c.border(r, rad, p.surface_raised, p.border_subtle, 1 / c.scale);
        try c.icon(.globe, r.inset(.all(r.h * 0.24)), p.icon_muted);
        return;
    }
    const swatches = [_][4]u24{
        .{ 0xe3ebf9, 0x375d97, 0x26344a, 0x9ec0f2 },
        .{ 0xdff0e5, 0x2f6c4c, 0x243a31, 0x92cfa9 },
        .{ 0xede6f6, 0x6b4c96, 0x352c48, 0xc3b0e4 },
        .{ 0xf6e7da, 0x9b4d2e, 0x3f2e26, 0xe5ae90 },
        .{ 0xdfedf4, 0x2e647d, 0x263946, 0x93cadf },
        .{ 0xf4e3ed, 0x90406a, 0x412b39, 0xe2a8c8 },
    };
    const sw = swatches[std.hash.Fnv1a_32.hash(host) % swatches.len];
    const bg = ui.theme.hex(if (p.dark) sw[2] else sw[0]);
    const fg = ui.theme.hex(if (p.dark) sw[3] else sw[1]);
    try c.border(r, rad, ui.theme.withAlpha(bg, if (p.dark) 0.92 else 0.95), ui.theme.withAlpha(fg, 0.20), 1 / c.scale);
    var ch: [1]u8 = .{std.ascii.toUpper(host[0])};
    if (!std.ascii.isAlphanumeric(ch[0])) {
        try c.icon(.globe, r.inset(.all(r.h * 0.24)), fg);
    } else {
        try c.labelWeight(r, &ch, r.h * 0.46, .bold, fg, true);
    }
}

fn paintDownloadFileMedallion(c: *C, r: Rect, dl: shm.BrowserDownload) !void {
    const p = c.palette;
    const rad = @min(10.0, r.h * 0.26);
    const name = dl.name;
    const ext = if (std.mem.lastIndexOfScalar(u8, name, '.')) |dot| name[dot + 1 ..] else "";
    const is_archive = std.ascii.eqlIgnoreCase(ext, "zip") or std.ascii.eqlIgnoreCase(ext, "tar") or
        std.ascii.eqlIgnoreCase(ext, "gz") or std.ascii.eqlIgnoreCase(ext, "7z") or
        std.ascii.eqlIgnoreCase(ext, "rar") or std.ascii.eqlIgnoreCase(ext, "zst");
    const is_image = std.ascii.eqlIgnoreCase(ext, "png") or std.ascii.eqlIgnoreCase(ext, "jpg") or
        std.ascii.eqlIgnoreCase(ext, "jpeg") or std.ascii.eqlIgnoreCase(ext, "webp") or
        std.ascii.eqlIgnoreCase(ext, "svg") or std.ascii.eqlIgnoreCase(ext, "gif");
    const is_pdf = std.ascii.eqlIgnoreCase(ext, "pdf");
    const is_pkg = std.ascii.eqlIgnoreCase(ext, "exe") or std.ascii.eqlIgnoreCase(ext, "msi") or
        std.ascii.eqlIgnoreCase(ext, "dmg") or std.ascii.eqlIgnoreCase(ext, "pkg") or
        std.ascii.eqlIgnoreCase(ext, "deb") or std.ascii.eqlIgnoreCase(ext, "appimage");
    const is_code = std.ascii.eqlIgnoreCase(ext, "json") or std.ascii.eqlIgnoreCase(ext, "zig") or
        std.ascii.eqlIgnoreCase(ext, "ts") or std.ascii.eqlIgnoreCase(ext, "js") or
        std.ascii.eqlIgnoreCase(ext, "py") or std.ascii.eqlIgnoreCase(ext, "go") or
        std.ascii.eqlIgnoreCase(ext, "md") or std.ascii.eqlIgnoreCase(ext, "html") or std.ascii.eqlIgnoreCase(ext, "css");

    const tint = if (is_pdf)
        p.danger
    else if (is_archive)
        p.warning
    else if (is_image or is_code)
        p.info
    else if (is_pkg or isDownloadActive(dl.state))
        p.accent
    else
        p.icon_muted;
    const icon: w.IconId = if (is_pdf)
        .file_text
    else if (is_archive)
        .archive
    else if (is_image)
        .image
    else if (is_code)
        .code
    else if (is_pkg)
        .layers
    else
        .download;

    const bg = if (is_pdf or is_archive or is_image or is_code or is_pkg or isDownloadActive(dl.state))
        ui.theme.withAlpha(tint, if (p.dark) 0.18 else 0.12)
    else
        p.surface_raised;
    try c.border(r, rad, bg, ui.theme.withAlpha(tint, if (p.dark) 0.28 else 0.20), 1 / c.scale);
    try c.icon(icon, r.inset(.all(r.h * 0.25)), tint);
}

fn rowActionIcon(c: *C, key: u64, r: Rect, icon: w.IconId, tooltip: []const u8, danger: bool, active_tint: ?w.Color) !bool {
    const p = c.palette;
    const v = try c.control(key, r, true);
    const rad = r.h * 0.5;
    if (v.hovered or v.pressed) {
        const bg = if (danger) p.danger_surface else ui.glass.glassHoverBg(p);
        try c.box(r, rad, bg);
    }
    if (v.focused and c.focus_visible) try c.border(r, rad, @splat(0), p.focus, 1 / c.scale);
    const ink = if (active_tint) |col| col else if (danger and (v.hovered or v.pressed)) p.danger else if (v.hovered or v.pressed) p.text else p.icon_muted;
    try c.icon(icon, r.inset(.all(5)), ink);
    if (v.hovered) {
        const elapsed = c.now - c.hover_since;
        if (elapsed >= 0.45) try w.tooltip(c, r, tooltip) else c.scheduleWake(0.45 - elapsed);
    }
    return v.clicked;
}

fn rowCopyIcon(c: *C, s: *bv.State, key: u64, r: Rect, tooltip: []const u8, copy_text: []const u8) !void {
    const p = c.palette;
    const v = try c.control(key, r, true);
    const copied = s.copied_key == key and c.now < s.copied_until;
    const rad = r.h * 0.5;
    if (v.hovered or v.pressed) try c.box(r, rad, ui.glass.glassHoverBg(p));
    if (v.focused and c.focus_visible) try c.border(r, rad, @splat(0), p.focus, 1 / c.scale);
    try ui.liquid.iconMorph(c, w.childId(key, 0xc0), r.inset(.all(5)), .copy, .check, copied, if (v.hovered or v.pressed) p.text else p.icon_muted, p.success, 1);
    if (v.hovered) {
        const elapsed = c.now - c.hover_since;
        if (elapsed >= 0.45) try w.tooltip(c, r, if (copied) tr(s.language, "Copied", "已复制") else tooltip) else c.scheduleWake(0.45 - elapsed);
    }
    if (v.clicked) copyWithFeedback(c, s, key, copy_text);
}

fn paintWrappedCentered(c: *C, r: Rect, text: []const u8, px: f32, ink: w.Color) !void {
    if (text.len == 0 or r.isEmpty() or r.intersect(c.layer.clip).isEmpty()) return;
    const q = c.pixels(r);
    var ref = try c.text.layoutLinesReadOnly(c.temp(), text, .{ .px = px * c.scale }, q[2], .word, false);
    defer ref.deinit();
    const l = ref.get();
    try c.scene.pushClip(q, 0);
    defer c.scene.popClip() catch unreachable;
    const line_h = l.line_height / c.scale;
    const total_h = num(l.lines.items.len) * line_h;
    var cur_y = r.y + @max(@as(f32, 0), (r.h - total_h) * 0.5);
    for (l.lines.items) |line| {
        const slice = std.mem.trim(u8, text[line.from..line.to], " \t\r\n");
        if (slice.len > 0) {
            try c.labelStyled(rect(r.x, cur_y, r.w, line_h), slice, .{
                .px = px,
                .color = ink,
                .align_x = .center,
                .ellipsis = false,
            });
        }
        cur_y += line_h;
    }
}

fn paintEmptyState(c: *C, area: Rect, icon: w.IconId, tint: w.Color, title: []const u8, subtitle: []const u8, cta_id: ?u64, cta_label: ?[]const u8, cta_icon: ?w.IconId, cta_primary: bool) !bool {
    const p = c.palette;
    const card_w = @min(@as(f32, 360), @max(0, area.w - 24));
    const has_cta = cta_id != null and cta_label != null;
    const card_h: f32 = if (has_cta) 196 else 156;
    if (card_w < 120 or area.h < 90) {
        try c.label(area, title, 13, p.text_subtle, true);
        return false;
    }
    const card = rect(area.x + (area.w - card_w) * 0.5, area.y + @max(12, (area.h - card_h) * 0.36), card_w, card_h);
    var sh = c.pixels(card);
    sh[1] += 8 * c.scale;
    try c.scene.shadow(sh, 12 * c.scale, ui.theme.withAlpha(p.shadow, if (p.dark) 0.28 else 0.08), 18 * c.scale, c.pixels(card), false);
    try c.border(card, 12, ui.glass.glassCardFill(p), ui.glass.glassCardBorder(p), 1 / c.scale);
    const inner = card.inset(.all(22));
    const med = rect(inner.x + (inner.w - 46) * 0.5, inner.y, 46, 46);
    try c.border(med, 12, ui.theme.withAlpha(tint, if (p.dark) 0.18 else 0.11), ui.theme.withAlpha(tint, 0.28), 1 / c.scale);
    try c.icon(icon, med.inset(.all(11)), tint);
    try c.labelWeight(rect(inner.x, med.bottom() + 12, inner.w, 22), title, 14.5, .semibold, p.text, true);
    try paintWrappedCentered(c, rect(inner.x + 6, med.bottom() + 36, @max(0, inner.w - 12), 38), subtitle, 12, p.text_muted);
    if (has_cta) {
        const bw = @min(inner.w, 164);
        const btn = rect(inner.x + (inner.w - bw) * 0.5, card.bottom() - 50, bw, w.ControlMetrics.regular);
        return (try w.button(c, cta_id.?, btn, .{
            .variant = if (cta_primary) .primary else .secondary,
            .leading = cta_icon,
            .label = cta_label.?,
        })).clicked;
    }
    return false;
}

fn paintFilterPillRow(c: *C, key: u64, r: Rect, label: []const u8, count_opt: ?usize, selected: bool) !bool {
    const p = c.palette;
    const hit = try c.control(key, r, true);
    const rad: f32 = 10;
    if (selected) {
        try c.border(r, rad, ui.theme.withAlpha(p.accent, if (p.dark) 0.16 else 0.10), ui.theme.withAlpha(p.accent, if (p.dark) 0.22 else 0.16), 1 / c.scale);
    } else if (hit.hovered or hit.pressed) {
        try c.box(r, rad, ui.glass.glassHoverBg(p));
    }
    if (hit.focused and c.focus_visible) try c.border(r, rad, @splat(0), p.focus, 1 / c.scale);
    const ink = if (selected) p.accent else if (hit.hovered) p.text else p.text_muted;
    var right_pad: f32 = 10;
    if (count_opt) |cnt| {
        var buf: [16]u8 = undefined;
        const txt = std.fmt.bufPrint(&buf, "{d}", .{cnt}) catch "";
        const cw: f32 = 28;
        try c.labelStyled(rect(r.right() - cw - 8, r.y, cw, r.h), txt, .{
            .px = 11,
            .weight = .medium,
            .color = if (selected) p.accent else p.text_subtle,
            .align_x = .right,
            .tnum = true,
        });
        right_pad = cw + 12;
    }
    try c.labelWeight(rect(r.x + 10, r.y, @max(0, r.w - 10 - right_pad), r.h), label, 12.5, if (selected) .medium else .regular, ink, false);
    return hit.clicked;
}

fn paintLeftRail(c: *C, rail: Rect, s: *bv.State, tab: Record, downloads: []const shm.BrowserDownload, sink: Sink) !void {
    const p = c.palette;
    const lang = s.language;
    const section = s.drawer orelse return;
    const rail_bg = if (p.dark) ui.theme.rgba(255, 255, 255, 0.028) else ui.theme.withAlpha(p.surface, 0.56);
    try c.box(rail, 0, rail_bg);
    try c.divider(rect(rail.right() - 1 / c.scale, rail.y, 1 / c.scale, rail.h));

    const inner = rail.inset(.{ .left = 10, .right = 10, .top = 12, .bottom = 12 });
    if (inner.isEmpty()) return;

    // Header badge + title
    const badge_r = rect(inner.x + 4, inner.y + 2, 24, 24);
    try c.border(badge_r, 7, p.accent_surface, ui.theme.withAlpha(p.accent, 0.25), 1 / c.scale);
    try c.icon(.browser, badge_r.inset(.all(5)), p.accent);
    try c.labelWeight(rect(badge_r.right() + 8, inner.y, @max(0, inner.right() - badge_r.right() - 8), 28), tr(lang, "Browser", "浏览器管理"), 14, .semibold, p.text, false);

    // Primary vertical nav with Liquid Glass press-and-drag scrubbing
    const nav_y = inner.y + 38;
    const nav_h: f32 = 36;
    const nav_gap: f32 = 3;
    const nav_view = rect(inner.x, nav_y, inner.w, 3 * nav_h + 2 * nav_gap);
    const active_dl = activeDownloadCount(downloads);
    const nav_defs = [_]struct {
        drawer: bv.Drawer,
        icon: w.IconId,
        label: []const u8,
        count: usize,
        live_dot: bool = false,
    }{
        .{ .drawer = .bookmarks, .icon = .star, .label = tr(lang, "Bookmarks", "书签"), .count = s.bookmarks.len },
        .{ .drawer = .history, .icon = .history, .label = tr(lang, "History", "历史记录"), .count = s.history.len },
        .{ .drawer = .downloads, .icon = .download, .label = tr(lang, "Downloads", "下载内容"), .count = downloads.len, .live_dot = active_dl > 0 },
    };

    var nav_items: [3]ui.liquid.ScrubItem = undefined;
    var nav_hits: [3]w.Interaction = undefined;
    for (nav_defs, 0..) |_, i| {
        const y = nav_y + num(i) * (nav_h + nav_gap);
        const item_id = w.childId(id("nav.item"), i);
        nav_items[i] = .{
            .id = item_id,
            .key = i,
            .index = i,
            .doc_y = y - nav_view.y,
            .h = nav_h,
        };
        nav_hits[i] = try c.control(item_id, rect(inner.x, y, inner.w, nav_h), true);
    }

    const nav_scrub = try ui.liquid.scrubList(c, id("nav.scrub"), &nav_items, .{
        .viewport = nav_view,
        .active_index = @backingInt(section),
        .allow_edge_scroll = false,
        .pad_x = 36,
        .pad_y = 32,
    });
    if (nav_scrub.commit_index) |ci| {
        if (ci < 3) {
            const next: bv.Drawer = @fromBackingInt(@intCast(ci));
            if (next != section) {
                s.drawer = next;
                s.library_offset = 0;
                s.clear_history_confirm = false;
                c.requestFrame();
            }
        }
    } else if (!nav_scrub.consumed_click) {
        for (nav_defs, 0..) |def, i| {
            if (nav_hits[i].clicked and def.drawer != section) {
                s.drawer = def.drawer;
                s.library_offset = 0;
                s.clear_history_confirm = false;
                c.requestFrame();
            }
        }
    }

    const cur_section = s.drawer orelse section;
    const cur_idx: usize = @backingInt(cur_section);
    var pill_bounds: Rect = .{};
    var pill_lens_start: ?usize = null;
    {
        const target = if (nav_scrub.dragging)
            rect(0, nav_scrub.drag_doc_y.?, nav_view.w, nav_h)
        else
            rect(0, nav_items[cur_idx].doc_y, nav_view.w, nav_h);
        const target_key: u64 = if (nav_scrub.dragging) (nav_scrub.preview_index orelse cur_idx) else cur_idx;
        var pose = try ui.liquid.travel(c, id("nav.pill"), target_key, target, .{
            .horizontal = false,
            .squeeze = 0.05,
            .keyboard = c.focus_visible,
            .held = nav_scrub.held,
            .dragging = nav_scrub.dragging,
            .list_pill = true,
        });
        pose.rest_alpha = nav_scrub.rest_alpha;
        if (nav_scrub.bud_amount > 0.01 and nav_scrub.bud_index != null and !nav_scrub.dragging) {
            pose.bud_bounds = rect(nav_view.x, nav_view.y + nav_scrub.bud_doc_y, nav_view.w, nav_scrub.bud_h);
            pose.bud_amount = nav_scrub.bud_amount;
        }
        pill_bounds = rect(nav_view.x + pose.bounds.x, nav_view.y + pose.bounds.y, pose.bounds.w, pose.bounds.h);
        try pose.paint(c, pill_bounds, 8, 1);
        pill_lens_start = c.scene.items.items.len;
    }

    for (nav_defs, 0..) |def, i| {
        const row = rect(inner.x, nav_y + num(i) * (nav_h + nav_gap), inner.w, nav_h);
        const active = cur_section == def.drawer;
        const ov = pill_bounds.intersect(row);
        const cov: f32 = if (row.h > 0) std.math.clamp(ov.h / row.h, 0, 1) else 0;
        if (!active and !nav_scrub.active() and nav_hits[i].hovered) {
            try c.box(row, 8, ui.glass.glassHoverBg(p));
        }
        try c.focusRing(nav_hits[i].focused, row, 8);
        const icon_ink = ui.theme.mix(if (nav_hits[i].hovered) p.text else p.icon_muted, p.accent, cov);
        const icon_id: w.IconId = if (def.drawer == .bookmarks and cov > 0.5) .star_filled else def.icon;
        try c.icon(icon_id, rect(row.x + 10, row.y + (row.h - 15) * 0.5, 15, 15), icon_ink);
        var cbuf: [16]u8 = undefined;
        const cnt_txt = std.fmt.bufPrint(&cbuf, "{d}", .{def.count}) catch "";
        const cnt_w: f32 = 30;
        const label_ink = ui.theme.mix(p.text_muted, p.text, @max(cov, if (nav_hits[i].hovered) @as(f32, 0.7) else 0));
        try c.labelWeight(rect(row.x + 33, row.y, @max(0, row.w - 33 - cnt_w - 10), row.h), def.label, 13, if (cov > 0.5) .semibold else .medium, label_ink, false);
        if (def.live_dot) {
            try c.box(rect(row.right() - cnt_w - 14, row.y + (row.h - 6) * 0.5, 6, 6), 3, p.accent);
        }
        try c.labelStyled(rect(row.right() - cnt_w - 8, row.y, cnt_w, row.h), cnt_txt, .{
            .px = 11,
            .weight = .medium,
            .color = if (cov > 0.5) p.accent else p.text_subtle,
            .align_x = .right,
            .tnum = true,
        });
    }
    if (pill_lens_start) |ls| _ = c.refraction.markInk(c.scene, ls);

    // Contextual sub-filters section
    var fy = nav_view.bottom() + 14;
    const footer_h: f32 = if (cur_section == .history and s.history.len > 0) 76 else if (cur_section == .bookmarks and !bv.isNewTabUrl(tab.snapshot.url)) 76 else 38;
    const filter_max_y = inner.bottom() - footer_h - 8;
    if (fy + 40 < filter_max_y) {
        try c.divider(rect(inner.x + 6, fy, @max(0, inner.w - 12), 1 / c.scale));
        fy += 12;
        switch (cur_section) {
            .history => {
                try c.labelWeight(rect(inner.x + 10, fy, inner.w - 20, 18), tr(lang, "Time range", "按时间筛选"), 11, .medium, p.text_subtle, false);
                fy += 22;
                const today_days = referenceTodayDays(s);
                var counts: [4]usize = .{ s.history.len, 0, 0, 0 };
                for (s.history) |entry| {
                    switch (historyBucket(entry.visited_at, today_days)) {
                        .today => {
                            counts[1] += 1;
                            counts[3] += 1;
                        },
                        .yesterday => {
                            counts[2] += 1;
                            counts[3] += 1;
                        },
                        .week => counts[3] += 1,
                        else => {},
                    }
                }
                const range_labels = [_][]const u8{
                    tr(lang, "All time", "全部时间"),
                    tr(lang, "Today", "今天"),
                    tr(lang, "Yesterday", "昨天"),
                    tr(lang, "Past 7 days", "最近 7 天"),
                };
                for (range_labels, 0..) |lbl, i| {
                    if (fy + 30 > filter_max_y) break;
                    const range: HistoryRange = @fromBackingInt(@intCast(i));
                    if (try paintFilterPillRow(c, w.childId(id("hist.range"), i), rect(inner.x, fy, inner.w, 30), lbl, counts[i], s.history_range == range)) {
                        s.history_range = range;
                        s.library_offset = 0;
                        c.requestFrame();
                    }
                    fy += 32;
                }
            },
            .downloads => {
                try c.labelWeight(rect(inner.x + 10, fy, inner.w - 20, 18), tr(lang, "Status", "按状态筛选"), 11, .medium, p.text_subtle, false);
                fy += 22;
                var counts: [4]usize = .{ downloads.len, 0, 0, 0 };
                for (downloads) |dl| {
                    if (isDownloadActive(dl.state)) counts[1] += 1 else if (isDownloadCompleted(dl.state)) counts[2] += 1 else counts[3] += 1;
                }
                const dl_labels = [_][]const u8{
                    tr(lang, "All files", "全部文件"),
                    tr(lang, "In progress", "下载中"),
                    tr(lang, "Completed", "已完成"),
                    tr(lang, "Interrupted", "已取消 / 失败"),
                };
                for (dl_labels, 0..) |lbl, i| {
                    if (fy + 30 > filter_max_y) break;
                    const filt: DownloadFilter = @fromBackingInt(@intCast(i));
                    if (try paintFilterPillRow(c, w.childId(id("dl.filter"), i), rect(inner.x, fy, inner.w, 30), lbl, counts[i], s.download_filter == filt)) {
                        s.download_filter = filt;
                        s.library_offset = 0;
                        c.requestFrame();
                    }
                    fy += 32;
                }
            },
            .bookmarks => {
                try c.labelWeight(rect(inner.x + 10, fy, inner.w - 20, 18), tr(lang, "Sites", "按站点筛选"), 11, .medium, p.text_subtle, false);
                fy += 22;
                if (fy + 30 <= filter_max_y) {
                    if (try paintFilterPillRow(c, id("bm.site.all"), rect(inner.x, fy, inner.w, 30), tr(lang, "All bookmarks", "全部站点"), s.bookmarks.len, s.bookmark_host_filter == 0)) {
                        s.bookmark_host_filter = 0;
                        s.library_offset = 0;
                        c.requestFrame();
                    }
                    fy += 32;
                }
                // Collect top distinct bookmarked hosts
                const HostSlot = struct { host: []const u8, hash: u64, count: usize };
                var hosts: [6]HostSlot = undefined;
                var host_n: usize = 0;
                for (s.bookmarks) |bm| {
                    const h = extractHost(bm.url);
                    if (h.len == 0) continue;
                    const hh = std.hash.Wyhash.hash(0x424d, h);
                    var found = false;
                    for (hosts[0..host_n]) |*slot| {
                        if (slot.hash == hh) {
                            slot.count += 1;
                            found = true;
                            break;
                        }
                    }
                    if (!found and host_n < hosts.len) {
                        hosts[host_n] = .{ .host = h, .hash = hh, .count = 1 };
                        host_n += 1;
                    }
                }
                for (hosts[0..host_n], 0..) |slot, i| {
                    if (fy + 30 > filter_max_y) break;
                    if (try paintFilterPillRow(c, w.childId(id("bm.site"), i), rect(inner.x, fy, inner.w, 30), slot.host, slot.count, s.bookmark_host_filter == slot.hash)) {
                        s.bookmark_host_filter = if (s.bookmark_host_filter == slot.hash) 0 else slot.hash;
                        s.library_offset = 0;
                        c.requestFrame();
                    }
                    fy += 32;
                }
            },
        }
    }

    // Rail footer actions
    var foot_y = inner.bottom() - 32;
    if ((try w.button(c, back_to_page_id, rect(inner.x, foot_y, inner.w, 30), .{
        .variant = .subtle,
        .leading = .arrow_left,
        .label = tr(lang, "Back to page", "返回网页"),
    })).clicked) {
        s.drawer = null;
        s.clear_history_confirm = false;
        c.requestFrame();
        return;
    }
    if (cur_section == .history and s.history.len > 0) {
        foot_y -= 36;
        if ((try w.button(c, clear_history_trigger_id, rect(inner.x, foot_y, inner.w, 30), .{
            .variant = .secondary,
            .leading = .trash_2,
            .label = tr(lang, "Clear history…", "清除浏览记录…"),
        })).clicked) {
            s.clear_history_confirm = !s.clear_history_confirm;
            c.requestFrame();
        }
    } else if (cur_section == .bookmarks and !bv.isNewTabUrl(tab.snapshot.url)) {
        foot_y -= 36;
        const already = isBookmarked(s, tab.snapshot.url);
        if ((try w.button(c, add_current_bookmark_id, rect(inner.x, foot_y, inner.w, 30), .{
            .variant = if (already) .subtle else .secondary,
            .leading = if (already) .check else .plus,
            .label = if (already) tr(lang, "Current page saved", "当前页已收藏") else tr(lang, "Bookmark current", "收藏当前页面"),
            .disabled = already,
        })).clicked and !already) {
            sink.emit(.{ .browser_command = .{ .tab_id = tab.snapshot.tab_id, .command = .save_bookmark, .url = tab.snapshot.url, .extra = tab.snapshot.title } });
            c.requestFrame();
        }
    }
}

fn paintCompactHeader(c: *C, area: Rect, s: *bv.State, tab: Record, downloads: []const shm.BrowserDownload, sink: Sink) !f32 {
    const lang = s.language;
    const section = s.drawer orelse return 0;
    const pad: f32 = 10;
    const close_r = rect(area.right() - pad - 28, area.y + 9, 28, 28);
    const tabs_r = rect(area.x + pad, area.y + 8, @max(120, close_r.x - area.x - pad - 8), 30);
    const labels = [_]w.Tab{
        .{ .icon = .star, .label = tr(lang, "Bookmarks", "书签") },
        .{ .icon = .history, .label = tr(lang, "History", "历史") },
        .{ .icon = .download, .label = tr(lang, "Downloads", "下载") },
    };
    const pick = try w.tabs(c, id("compact.tabs"), tabs_r, &labels, @backingInt(section), .horizontal);
    if (pick.changed) {
        s.drawer = @fromBackingInt(@intCast(pick.index));
        s.library_offset = 0;
        s.clear_history_confirm = false;
        c.requestFrame();
    }
    if ((try w.iconButton(c, close_id, close_r, .x, .{ .tooltip = tr(lang, "Back to page (Esc)", "返回网页 (Esc)") })).clicked) {
        s.drawer = null;
        s.clear_history_confirm = false;
        c.requestFrame();
        return 0;
    }

    const cur = s.drawer orelse section;
    const row2_y = area.y + 44;
    const act_w: f32 = if (cur == .history and s.history.len > 0) 82 else if (cur == .bookmarks and !bv.isNewTabUrl(tab.snapshot.url) and !isBookmarked(s, tab.snapshot.url)) 82 else 0;
    const search_r = rect(area.x + pad, row2_y, @max(80, area.w - 2 * pad - (if (act_w > 0) act_w + 8 else 0)), 30);
    try paintSearchPillField(c, search_r, s, cur);
    if (act_w > 0) {
        const act_r = rect(search_r.right() + 8, row2_y, act_w, 30);
        if (cur == .history) {
            if ((try w.button(c, clear_history_trigger_id, act_r, .{ .variant = .secondary, .label = tr(lang, "Clear", "清除") })).clicked) {
                s.clear_history_confirm = !s.clear_history_confirm;
                c.requestFrame();
            }
        } else if (cur == .bookmarks) {
            if ((try w.button(c, add_current_bookmark_id, act_r, .{ .variant = .secondary, .leading = .plus, .label = tr(lang, "Save", "收藏") })).clicked) {
                sink.emit(.{ .browser_command = .{ .tab_id = tab.snapshot.tab_id, .command = .save_bookmark, .url = tab.snapshot.url, .extra = tab.snapshot.title } });
                c.requestFrame();
            }
        }
    }
    _ = downloads;
    try c.divider(rect(area.x, area.y + 82, area.w, 1 / c.scale));
    return 83;
}

fn paintSearchPillField(c: *C, r: Rect, s: *bv.State, section: bv.Drawer) !void {
    const p = c.palette;
    const lang = s.language;
    const focused = c.layout.focused == search_id;
    const hovered = r.contains(c.pointer) and c.layout.focus_trap == null;
    try ui.glass.paintSearchPill(c, r, hovered, focused);
    try c.icon(.search, rect(r.x + 11, r.y + (r.h - 13.5) * 0.5, 13.5, 13.5), if (focused) p.accent else p.icon_muted);
    const has_q = s.library_search.textLen() > 0;
    const placeholder = switch (section) {
        .bookmarks => tr(lang, "Search bookmarks…", "搜索书签标题或网址…"),
        .history => tr(lang, "Search history…", "搜索历史标题或域名…"),
        .downloads => tr(lang, "Search downloads…", "搜索文件名或来源…"),
    };
    const res = try w.textInput(c, search_id, r.inset(.{ .left = 26, .right = if (has_q) @as(f32, 26) else 10 }), &s.library_search, .{
        .placeholder = placeholder,
        .font = .{ .px = 12.5 },
        .borderless = true,
    });
    if (res.changed) {
        s.library_offset = 0;
        c.requestFrame();
    }
    if (has_q) {
        const clr = rect(r.right() - 24, r.y + (r.h - 20) * 0.5, 20, 20);
        if (try rowActionIcon(c, search_clear_id, clr, .x, tr(lang, "Clear search", "清除搜索"), false, null)) {
            try s.library_search.setText("");
            s.library_offset = 0;
            c.requestFrame();
        }
    }
}

const ClearHistoryEnv = struct { state: *bv.State, sink: Sink };

fn paintClearHistoryModalBody(c: *C, r: Rect) !void {
    const env: *ClearHistoryEnv = @ptrCast(@alignCast(c.user_data.?));
    const s = env.state;
    const p = c.palette;
    const lang = s.language;
    const body = r.inset(.all(20));
    const badge = rect(body.x, body.y, 28, 28);
    try c.border(badge, 8, ui.theme.withAlpha(p.danger, if (p.dark) 0.18 else 0.12), ui.theme.withAlpha(p.danger, 0.34), 1 / c.scale);
    try c.icon(.alert_triangle, rect(badge.x + 6.5, badge.y + 6.5, 15, 15), p.danger);
    try c.labelWeight(rect(badge.right() + 10, body.y, @max(0, body.right() - badge.right() - 10), 28), tr(lang, "Clear browsing history?", "清空浏览记录？"), 15, w.numericWeight(640), p.text, false);

    const msg = if (lang == .zh_CN)
        try std.fmt.allocPrint(c.temp(), "确定要清空全部 {d} 条浏览记录吗？此操作无法撤销。", .{s.history.len})
    else
        try std.fmt.allocPrint(c.temp(), "Clear all {d} browsing history entries? This cannot be undone.", .{s.history.len});
    var layout = try c.text.layoutLines(c.temp(), msg, .{ .px = 12.5 * c.scale, .tnum = true }, @max(1, body.w * c.scale), .word, false);
    defer layout.deinit();
    const desc_y = body.y + 38;
    const max_desc_h = @max(0, body.bottom() - w.ControlMetrics.regular - 14 - desc_y);
    const clip_r = rect(body.x, desc_y, body.w, max_desc_h);
    try c.scene.pushClip(c.pixels(clip_r), 0);
    try layout.emitGlyphs(c.scene, body.x * c.scale, desc_y * c.scale, p.text_muted);
    c.scene.popClip() catch unreachable;

    const btn_h: f32 = w.ControlMetrics.regular;
    const gap: f32 = w.ControlMetrics.glass_gap;
    const btn_w = @max(0, (body.w - gap) * 0.5);
    const act_y = body.bottom() - btn_h;
    const cancel_r = rect(body.x, act_y, btn_w, btn_h);
    const confirm_r = rect(cancel_r.right() + gap, act_y, btn_w, btn_h);
    if ((try w.button(c, clear_history_cancel_id, cancel_r, .{ .variant = .secondary, .label = tr(lang, "Cancel", "取消") })).clicked) {
        s.clear_history_confirm = false;
        c.requestFrame();
    }
    if ((try w.button(c, clear_history_confirm_id, confirm_r, .{ .variant = .danger, .leading = .trash, .label = tr(lang, "Clear all", "清空记录") })).clicked) {
        s.clear_history_confirm = false;
        s.library_offset = 0;
        env.sink.emit(.{ .browser_command = .{ .tab_id = s.active_tab, .command = .clear_history } });
        c.requestFrame();
    }
}

fn paintClearHistoryConfirm(c: *C, _: Rect, s: *bv.State, sink: Sink) !f32 {
    if (s.drawer != .history or s.history.len == 0) {
        s.clear_history_confirm = false;
        return 0;
    }
    const mw = @min(@as(f32, 420), @max(240, c.viewport.w - 24));
    const mh: f32 = 172;
    const modal_r = rect(c.viewport.x + (c.viewport.w - mw) * 0.5, c.viewport.y + (c.viewport.h - mh) * 0.5, mw, mh);
    var env = ClearHistoryEnv{ .state = s, .sink = sink };
    const saved = c.user_data;
    c.user_data = &env;
    defer c.user_data = saved;
    _ = try w.glassModal(c, c.viewport, modal_r, .{
        .id = id("clear.history.modal"),
        .open = &s.clear_history_confirm,
        .radius = 14,
        .dialog_material = true,
        .content = paintClearHistoryModalBody,
    });
    return 0;
}

const HistoryVisualRow = union(enum) {
    header: struct { bucket: DateBucket, count: usize, first_in_group: bool },
    item: struct { entry_idx: usize, is_first: bool, is_last: bool },
};

fn paintHistoryContent(c: *C, body: Rect, col_x: f32, col_w: f32, s: *bv.State, query: []const u8, sink: Sink) !void {
    const p = c.palette;
    const lang = s.language;
    const today_days = referenceTodayDays(s);

    var filtered: std.ArrayList(usize) = .empty;
    for (s.history, 0..) |entry, idx| {
        const bkt = historyBucket(entry.visited_at, today_days);
        const in_range = switch (s.history_range) {
            .all => true,
            .today => bkt == .today,
            .yesterday => bkt == .yesterday,
            .week => bkt == .today or bkt == .yesterday or bkt == .week,
        };
        if (!in_range) continue;
        if (query.len > 0 and !matchesQuery(entry.title, query) and !matchesQuery(entry.url, query)) continue;
        try filtered.append(c.temp(), idx);
    }

    if (filtered.items.len == 0) {
        const has_filter = query.len > 0 or s.history_range != .all;
        const reset = try paintEmptyState(
            c,
            rect(col_x, body.y, col_w, body.h),
            if (has_filter) .search else .history,
            if (has_filter) p.icon_muted else p.accent,
            if (has_filter) tr(lang, "No matching history", "未找到匹配的浏览记录") else tr(lang, "No browsing history", "暂无浏览记录"),
            if (has_filter) tr(lang, "Try another keyword or switch back to All time.", "尝试更换搜索关键词，或切回「全部时间」查看。") else tr(lang, "Pages you visit will be organized chronologically here.", "你访问过的网页会按时间分组整理在这里，方便随时回溯。"),
            if (has_filter) id("hist.reset.filter") else null,
            if (has_filter) tr(lang, "Reset filters", "重置筛选") else null,
            if (has_filter) .rotate_ccw else null,
            false,
        );
        if (reset) {
            try s.library_search.setText("");
            s.history_range = .all;
            s.library_offset = 0;
            c.requestFrame();
        }
        return;
    }

    // Group filtered entries by date bucket while preserving visit order.
    var rows: std.ArrayList(HistoryVisualRow) = .empty;
    var bucket_counts: [5]usize = @splat(0);
    for (filtered.items) |idx| bucket_counts[@backingInt(historyBucket(s.history[idx].visited_at, today_days))] += 1;

    const bucket_order = [_]DateBucket{ .today, .yesterday, .week, .older, .recent };
    var first_group = true;
    for (bucket_order) |bkt| {
        const cnt = bucket_counts[@backingInt(bkt)];
        if (cnt == 0) continue;
        try rows.append(c.temp(), .{ .header = .{ .bucket = bkt, .count = cnt, .first_in_group = first_group } });
        first_group = false;
        var seen_in_bucket: usize = 0;
        for (filtered.items) |idx| {
            if (historyBucket(s.history[idx].visited_at, today_days) != bkt) continue;
            try rows.append(c.temp(), .{ .item = .{
                .entry_idx = idx,
                .is_first = seen_in_bucket == 0,
                .is_last = seen_in_bucket + 1 == cnt,
            } });
            seen_in_bucket += 1;
        }
    }

    const row_h_item: f32 = 52;
    const row_h_hdr: f32 = 34;
    var total_h: f32 = 8;
    for (rows.items) |vr| {
        total_h += switch (vr) {
            .header => |h| if (h.first_in_group) row_h_hdr else row_h_hdr + 10,
            .item => |it| if (it.is_last) row_h_item + 6 else row_h_item,
        };
    }

    const owner = id("hist.scroll");
    const old_wheel = c.layer.wheel;
    const old_clip = c.layer.clip;
    c.layer.wheel = owner;
    c.layer.clip = old_clip.intersect(body);
    defer {
        c.layer.clip = old_clip;
        c.layer.wheel = old_wheel;
    }
    try c.region(owner, body, false, .default);
    const lres = try c.smoothScroll(owner, &s.library_offset, @max(0, total_h - body.h), .{});
    const snapped = lres.snapped;
    try c.scene.pushClip(c.pixels(body), 0);
    defer c.scene.popClip() catch unreachable;

    var cur_y: f32 = body.y - snapped;
    var i: usize = 0;
    while (i < rows.items.len) {
        switch (rows.items[i]) {
            .header => |hdr| {
                if (!hdr.first_in_group) cur_y += 10;
                const hr = rect(col_x, cur_y, col_w, row_h_hdr);
                if (hr.bottom() >= body.y and hr.y <= body.bottom()) {
                    try c.labelWeight(rect(hr.x + 4, hr.y + 6, @max(0, hr.w - 72), 22), hdr.bucket.label(lang), 12.5, .semibold, p.text_muted, false);
                    var cbuf: [24]u8 = undefined;
                    const badge_txt = if (lang == .zh_CN)
                        (std.fmt.bufPrint(&cbuf, "{d} 条", .{hdr.count}) catch "")
                    else
                        (std.fmt.bufPrint(&cbuf, "{d}", .{hdr.count}) catch "");
                    try c.labelStyled(rect(hr.right() - 64, hr.y + 6, 60, 22), badge_txt, .{
                        .px = 11,
                        .color = p.text_subtle,
                        .align_x = .right,
                        .tnum = true,
                    });
                }
                cur_y += row_h_hdr;
                i += 1;

                // Measure contiguous group of items to wrap them in one unified Liquid Glass card!
                const group_start = i;
                while (i < rows.items.len and rows.items[i] == .item) : (i += 1) {}
                const group_len = i - group_start;
                if (group_len == 0) continue;
                const card_h = num(group_len) * row_h_item + 6;
                const card_r = rect(col_x, cur_y, col_w, card_h);
                if (card_r.bottom() >= body.y - 8 and card_r.y <= body.bottom() + 8) {
                    try c.border(card_r, 12, ui.glass.glassCardFill(p), ui.glass.glassCardBorder(p), 1 / c.scale);
                    for (rows.items[group_start..i], 0..) |item_row, gi| {
                        const it = item_row.item;
                        const row_r = rect(card_r.x + 4, card_r.y + 3 + num(gi) * row_h_item, @max(0, card_r.w - 8), row_h_item);
                        if (row_r.bottom() < body.y - 4 or row_r.y > body.bottom() + 4) continue;
                        const entry = s.history[it.entry_idx];
                        const row_key = w.childId(id("hist.row"), it.entry_idx);
                        const hit = try c.control(row_key, row_r, entry.url.len > 0);
                        const row_hot = row_r.contains(c.pointer) and c.layout.focus_trap == null;
                        if (hit.hovered or row_hot) try c.box(row_r.inset(.symmetric(2, 2)), 8, ui.glass.glassHoverBg(p));
                        if (hit.focused and c.focus_visible) try c.border(row_r.inset(.symmetric(2, 2)), 8, @splat(0), p.focus, 1 / c.scale);
                        if (!it.is_last) {
                            try c.divider(rect(row_r.x + 12, row_r.bottom() - 1 / c.scale, @max(0, row_r.w - 24), 1 / c.scale));
                        }

                        var x = row_r.x + 10;
                        const show_time = row_r.w >= 380;
                        if (show_time) {
                            const hm = parseIsoHm(entry.visited_at) orelse "—";
                            try c.labelStyled(rect(x, row_r.y, 38, row_r.h), hm, .{
                                .px = 11.5,
                                .color = p.text_subtle,
                                .tnum = true,
                            });
                            x += 42;
                        }
                        const med = rect(x, row_r.y + (row_r.h - 28) * 0.5, 28, 28);
                        try paintSiteMedallion(c, med, entry.url);
                        x = med.right() + 10;

                        const show_actions = row_hot or hit.focused;
                        const actions_w: f32 = if (show_actions) 120 else 12;
                        var text_w = @max(0, row_r.right() - actions_w - x);
                        const host = extractHost(entry.url);
                        const clean_url = try formatDisplayUrl(c.temp(), entry.url);
                        const display_title = if (entry.title.len > 0) entry.title else if (host.len > 0) host else clean_url;

                        if (entry.visits > 1 and text_w > 110) {
                            var vbuf: [20]u8 = undefined;
                            const vtxt = if (lang == .zh_CN)
                                (std.fmt.bufPrint(&vbuf, "{d}次", .{entry.visits}) catch "")
                            else
                                (std.fmt.bufPrint(&vbuf, "{d}×", .{entry.visits}) catch "");
                            const vw: f32 = 34;
                            const pill = rect(x + text_w - vw, row_r.y + (row_r.h - 19) * 0.5, vw, 19);
                            try c.box(pill, 9.5, if (show_actions) ui.theme.surfaceFor(p, .keycap) else p.surface_raised);
                            try c.labelStyled(pill, vtxt, .{ .px = 10, .weight = .medium, .color = p.text_subtle, .align_x = .center, .tnum = true });
                            text_w = @max(0, text_w - vw - 8);
                        }
                        try c.labelWeight(rect(x, row_r.y + 6, text_w, 20), display_title, 13, .medium, p.text, false);
                        try c.labelStyled(rect(x, row_r.y + 27, text_w, 17), clean_url, .{
                            .px = 11.5,
                            .color = p.text_muted,
                            .ellipsis = true,
                        });

                        var consumed_action = false;
                        if (show_actions) {
                            const by = row_r.y + (row_r.h - 24) * 0.5;
                            const del_r = rect(row_r.right() - 30, by, 24, 24);
                            const cp_r = rect(del_r.x - 28, by, 24, 24);
                            const star_r = rect(cp_r.x - 28, by, 24, 24);
                            const nt_r = rect(star_r.x - 28, by, 24, 24);

                            if (try rowActionIcon(c, w.childId(row_key, 1), nt_r, .external_link, tr(lang, "Open in new tab", "在新标签页打开"), false, null)) {
                                consumed_action = true;
                                sink.emit(.{ .browser_command = .{ .tab_id = s.active_tab, .command = .open_link_new_tab, .url = entry.url } });
                                s.drawer = null;
                                c.requestFrame();
                            }
                            const bm_saved = isBookmarked(s, entry.url);
                            if (try rowActionIcon(c, w.childId(row_key, 2), star_r, if (bm_saved) .star_filled else .star, if (bm_saved) tr(lang, "Remove bookmark", "取消收藏") else tr(lang, "Add bookmark", "收藏书签"), false, if (bm_saved) p.warning else null)) {
                                consumed_action = true;
                                sink.emit(.{ .browser_command = .{
                                    .tab_id = s.active_tab,
                                    .command = if (bm_saved) .delete_bookmark else .save_bookmark,
                                    .url = entry.url,
                                    .extra = display_title,
                                } });
                                c.requestFrame();
                            }
                            try rowCopyIcon(c, s, w.childId(row_key, 3), cp_r, tr(lang, "Copy link", "复制链接"), entry.url);
                            if (try rowActionIcon(c, w.childId(row_key, 4), del_r, .trash_2, tr(lang, "Delete from history", "删除此记录"), true, null)) {
                                consumed_action = true;
                                sink.emit(.{ .browser_command = .{ .tab_id = s.active_tab, .command = .remove_history_item, .url = entry.url } });
                                c.requestFrame();
                            }
                        }

                        if (hit.clicked and !consumed_action and entry.url.len > 0) {
                            bv.navigateFromLibrary(sink, s.active_tab, entry.url);
                            s.drawer = null;
                            c.requestFrame();
                        }
                    }
                }
                cur_y += card_h;
            },
            .item => i += 1,
        }
    }
}

fn paintBookmarksContent(c: *C, body: Rect, col_x: f32, col_w: f32, s: *bv.State, tab: Record, query: []const u8, sink: Sink) !void {
    const p = c.palette;
    const lang = s.language;

    var filtered: std.ArrayList(usize) = .empty;
    for (s.bookmarks, 0..) |bm, idx| {
        if (s.bookmark_host_filter != 0) {
            const hh = std.hash.Wyhash.hash(0x424d, extractHost(bm.url));
            if (hh != s.bookmark_host_filter) continue;
        }
        if (query.len > 0 and !matchesQuery(bm.title, query) and !matchesQuery(bm.url, query)) continue;
        try filtered.append(c.temp(), idx);
    }

    if (filtered.items.len == 0) {
        const has_filter = query.len > 0 or s.bookmark_host_filter != 0;
        const can_save_cur = !has_filter and !bv.isNewTabUrl(tab.snapshot.url) and !isBookmarked(s, tab.snapshot.url);
        const clicked = try paintEmptyState(
            c,
            rect(col_x, body.y, col_w, body.h),
            if (has_filter) .search else .star_filled,
            if (has_filter) p.icon_muted else p.warning,
            if (has_filter) tr(lang, "No matching bookmarks", "未找到匹配的书签") else tr(lang, "No bookmarks yet", "暂无书签"),
            if (has_filter) tr(lang, "Try another keyword or clear the site filter.", "尝试更换搜索词或清除站点筛选。") else tr(lang, "Save documentation, dashboards, and local dev ports for one-click access.", "收藏常用文档、工作台或本地开发端口，随时一键直达。"),
            if (has_filter) id("bm.reset.filter") else if (can_save_cur) id("bm.empty.save") else null,
            if (has_filter) tr(lang, "Reset filters", "重置筛选") else if (can_save_cur) tr(lang, "Bookmark current page", "收藏当前页面") else null,
            if (has_filter) .rotate_ccw else if (can_save_cur) .star else null,
            can_save_cur,
        );
        if (clicked) {
            if (has_filter) {
                try s.library_search.setText("");
                s.bookmark_host_filter = 0;
                s.library_offset = 0;
            } else if (can_save_cur) {
                sink.emit(.{ .browser_command = .{ .tab_id = tab.snapshot.tab_id, .command = .save_bookmark, .url = tab.snapshot.url, .extra = tab.snapshot.title } });
            }
            c.requestFrame();
        }
        return;
    }

    const row_h: f32 = 54;
    const card_h = num(filtered.items.len) * row_h + 6;
    const owner = id("bm.scroll");
    const old_wheel = c.layer.wheel;
    const old_clip = c.layer.clip;
    c.layer.wheel = owner;
    c.layer.clip = old_clip.intersect(body);
    defer {
        c.layer.clip = old_clip;
        c.layer.wheel = old_wheel;
    }
    try c.region(owner, body, false, .default);
    const lres = try c.smoothScroll(owner, &s.library_offset, @max(0, card_h + 12 - body.h), .{});
    const snapped = lres.snapped;
    try c.scene.pushClip(c.pixels(body), 0);
    defer c.scene.popClip() catch unreachable;

    const card_r = rect(col_x, body.y - snapped, col_w, card_h);
    try c.border(card_r, 12, ui.glass.glassCardFill(p), ui.glass.glassCardBorder(p), 1 / c.scale);

    for (filtered.items, 0..) |bm_idx, i| {
        const row_r = rect(card_r.x + 4, card_r.y + 3 + num(i) * row_h, @max(0, card_r.w - 8), row_h);
        if (row_r.bottom() < body.y - 4 or row_r.y > body.bottom() + 4) continue;
        const bm = s.bookmarks[bm_idx];
        const row_key = w.childId(id("bm.row"), bm_idx);
        const hit = try c.control(row_key, row_r, bm.url.len > 0);
        const row_hot = row_r.contains(c.pointer) and c.layout.focus_trap == null;
        if (hit.hovered or row_hot) try c.box(row_r.inset(.symmetric(2, 2)), 8, ui.glass.glassHoverBg(p));
        if (hit.focused and c.focus_visible) try c.border(row_r.inset(.symmetric(2, 2)), 8, @splat(0), p.focus, 1 / c.scale);
        if (i + 1 < filtered.items.len) {
            try c.divider(rect(row_r.x + 12, row_r.bottom() - 1 / c.scale, @max(0, row_r.w - 24), 1 / c.scale));
        }

        const med = rect(row_r.x + 10, row_r.y + (row_r.h - 30) * 0.5, 30, 30);
        try paintSiteMedallion(c, med, bm.url);
        const x = med.right() + 11;
        const show_actions = row_hot or hit.focused;
        const actions_w: f32 = if (show_actions) 92 else 12;
        const text_w = @max(0, row_r.right() - actions_w - x);
        const host = extractHost(bm.url);
        const clean_url = try formatDisplayUrl(c.temp(), bm.url);
        const title = if (bm.title.len > 0) bm.title else if (host.len > 0) host else clean_url;

        try c.labelWeight(rect(x, row_r.y + 7, text_w, 20), title, 13.5, .medium, p.text, false);
        try c.labelStyled(rect(x, row_r.y + 28, text_w, 17), clean_url, .{
            .px = 11.5,
            .color = p.text_muted,
            .ellipsis = true,
        });

        var consumed = false;
        if (show_actions) {
            const by = row_r.y + (row_r.h - 24) * 0.5;
            const del_r = rect(row_r.right() - 30, by, 24, 24);
            const cp_r = rect(del_r.x - 28, by, 24, 24);
            const nt_r = rect(cp_r.x - 28, by, 24, 24);
            if (try rowActionIcon(c, w.childId(row_key, 1), nt_r, .external_link, tr(lang, "Open in new tab", "在新标签页打开"), false, null)) {
                consumed = true;
                sink.emit(.{ .browser_command = .{ .tab_id = s.active_tab, .command = .open_link_new_tab, .url = bm.url } });
                s.drawer = null;
                c.requestFrame();
            }
            try rowCopyIcon(c, s, w.childId(row_key, 2), cp_r, tr(lang, "Copy link", "复制链接"), bm.url);
            if (try rowActionIcon(c, w.childId(row_key, 3), del_r, .trash_2, tr(lang, "Remove bookmark", "移除书签"), true, null)) {
                consumed = true;
                sink.emit(.{ .browser_command = .{ .tab_id = s.active_tab, .command = .delete_bookmark, .url = bm.url } });
                c.requestFrame();
            }
        }
        if (hit.clicked and !consumed and bm.url.len > 0) {
            bv.navigateFromLibrary(sink, s.active_tab, bm.url);
            s.drawer = null;
            c.requestFrame();
        }
    }
}

fn paintDownloadsContent(c: *C, body: Rect, col_x: f32, col_w: f32, s: *bv.State, tab: Record, downloads: []const shm.BrowserDownload, query: []const u8, sink: Sink) !void {
    const p = c.palette;
    const lang = s.language;

    var filtered: std.ArrayList(usize) = .empty;
    for (downloads, 0..) |dl, idx| {
        const match_state = switch (s.download_filter) {
            .all => true,
            .active => isDownloadActive(dl.state),
            .completed => isDownloadCompleted(dl.state),
            .stopped => !isDownloadActive(dl.state) and !isDownloadCompleted(dl.state),
        };
        if (!match_state) continue;
        if (query.len > 0 and !matchesQuery(dl.name, query) and !matchesQuery(dl.source_url, query) and !matchesQuery(dl.path, query)) continue;
        try filtered.append(c.temp(), idx);
    }

    if (filtered.items.len == 0) {
        const has_filter = query.len > 0 or s.download_filter != .all;
        const reset = try paintEmptyState(
            c,
            rect(col_x, body.y, col_w, body.h),
            if (has_filter) .search else .download,
            if (has_filter) p.icon_muted else p.accent,
            if (has_filter) tr(lang, "No matching downloads", "未找到匹配的下载文件") else tr(lang, "No downloads yet", "暂无下载记录"),
            if (has_filter) tr(lang, "Try another keyword or show all download statuses.", "尝试更换搜索词或切换回「全部文件」。") else tr(lang, "Files you download in the browser appear here with progress, open, and folder actions.", "在浏览器中下载的文件会显示在这里，支持进度查看、打开文件与定位所在文件夹。"),
            if (has_filter) id("dl.reset.filter") else null,
            if (has_filter) tr(lang, "Show all files", "显示全部文件") else null,
            if (has_filter) .rotate_ccw else null,
            false,
        );
        if (reset) {
            try s.library_search.setText("");
            s.download_filter = .all;
            s.library_offset = 0;
            c.requestFrame();
        }
        return;
    }

    const card_h: f32 = 76;
    const card_gap: f32 = 8;
    const total_h = num(filtered.items.len) * (card_h + card_gap) + 8;
    const owner = id("dl.scroll");
    const old_wheel = c.layer.wheel;
    const old_clip = c.layer.clip;
    c.layer.wheel = owner;
    c.layer.clip = old_clip.intersect(body);
    defer {
        c.layer.clip = old_clip;
        c.layer.wheel = old_wheel;
    }
    try c.region(owner, body, false, .default);
    const lres = try c.smoothScroll(owner, &s.library_offset, @max(0, total_h - body.h), .{});
    const snapped = lres.snapped;
    try c.scene.pushClip(c.pixels(body), 0);
    defer c.scene.popClip() catch unreachable;

    for (filtered.items, 0..) |dl_idx, i| {
        const card = rect(col_x, body.y + num(i) * (card_h + card_gap) - snapped, col_w, card_h);
        if (card.bottom() < body.y - 4 or card.y > body.bottom() + 4) continue;
        const dl = downloads[dl_idx];
        const card_key = w.childId(id("dl.card"), dl_idx);
        const active = isDownloadActive(dl.state);
        const completed = isDownloadCompleted(dl.state);
        const stopped = !active and !completed;

        const hot = card.contains(c.pointer) and c.layout.focus_trap == null;
        const bg = if (hot) ui.theme.mixSurface(ui.glass.glassCardFill(p), p.surface_hover, 0.45) else ui.glass.glassCardFill(p);
        try c.border(card, 12, bg, ui.glass.glassCardBorder(p), 1 / c.scale);

        const med = rect(card.x + 14, card.y + (card.h - 40) * 0.5, 40, 40);
        try paintDownloadFileMedallion(c, med, dl);

        // Compute right action strip width cleanly
        const compact_card = card.w < 430;
        const has_src = dl.source_url.len > 0;
        var right_x = card.right() - 12;
        const btn_y = card.y + (card.h - 28) * 0.5;
        if (active) {
            const cancel_w: f32 = if (compact_card) 28 else 66;
            const cancel_r = rect(right_x - cancel_w, btn_y, cancel_w, 28);
            const clicked = if (compact_card)
                try rowActionIcon(c, w.childId(card_key, 1), cancel_r, .x, tr(lang, "Cancel download", "取消下载"), true, null)
            else
                (try w.button(c, w.childId(card_key, 1), cancel_r, .{ .variant = .secondary, .label = tr(lang, "Cancel", "取消") })).clicked;
            if (clicked) {
                sink.emit(.{ .browser_command = .{ .tab_id = tab.snapshot.tab_id, .command = .cancel_download, .extra = dl.id } });
                c.requestFrame();
            }
            right_x = cancel_r.x - 6;
        } else if (completed) {
            const open_w: f32 = if (compact_card) 28 else 66;
            const open_r = rect(right_x - open_w, btn_y, open_w, 28);
            const clicked = if (compact_card)
                try rowActionIcon(c, w.childId(card_key, 3), open_r, .external_link, tr(lang, "Open file", "打开文件"), false, null)
            else
                (try w.button(c, w.childId(card_key, 3), open_r, .{ .variant = .secondary, .label = tr(lang, "Open", "打开") })).clicked;
            if (clicked) {
                sink.emit(.{ .browser_command = .{ .tab_id = tab.snapshot.tab_id, .command = .open_download, .extra = dl.id } });
                c.requestFrame();
            }
            right_x = open_r.x - 6;
            const reveal_r = rect(right_x - 26, card.y + (card.h - 24) * 0.5, 24, 24);
            if (try rowActionIcon(c, w.childId(card_key, 2), reveal_r, .folder_open, tr(lang, "Show in folder", "在文件夹中显示"), false, null)) {
                sink.emit(.{ .browser_command = .{ .tab_id = tab.snapshot.tab_id, .command = .reveal_download, .extra = dl.id } });
                c.requestFrame();
            }
            right_x = reveal_r.x - 4;
        }
        if (has_src) {
            const cp_r = rect(right_x - 26, card.y + (card.h - 24) * 0.5, 24, 24);
            try rowCopyIcon(c, s, w.childId(card_key, 4), cp_r, tr(lang, "Copy download URL", "复制下载链接"), dl.source_url);
            right_x = cp_r.x - 8;
        }

        const tx = med.right() + 12;
        const tw = @max(0, right_x - tx);
        const name = if (dl.name.len > 0) dl.name else dl.id;
        const status_txt = downloadStatusLabel(lang, dl.state);
        const status_w: f32 = @min(76, 16 + (try c.text.measure(status_txt, .{ .px = 10.5 * c.scale, .weight = .medium }, 0)).width / c.scale);
        const name_w = @max(0, tw - status_w - 8);
        const top_y = if (active) card.y + 11 else card.y + 16;
        try c.labelWeight(rect(tx, top_y, name_w, 20), name, 13.5, .semibold, if (stopped) p.text_muted else p.text, false);
        if (tw > status_w + 30) {
            const measured_name = @min(name_w, (try c.text.measure(name, .{ .px = 13.5 * c.scale, .weight = .semibold }, 0)).width / c.scale + 2);
            try w.badge(c, rect(tx + measured_name + 8, top_y + 1, status_w, 18), status_txt, downloadStatusTone(dl.state));
        }

        // Metadata line: formatted bytes + source host or error
        var b1: [24]u8 = undefined;
        var b2: [24]u8 = undefined;
        const host = extractHost(dl.source_url);
        const meta = if (dl.@"error".len > 0)
            dl.@"error"
        else if (active and dl.total > 0) blk: {
            const pct: f64 = std.math.clamp(@as(f64, @floatFromInt(dl.bytes)) * 100.0 / @as(f64, @floatFromInt(dl.total)), 0, 100);
            break :blk try std.fmt.allocPrint(c.temp(), "{s} / {s} · {d:.0}%{s}{s}", .{
                formatBytes(&b1, dl.bytes),
                formatBytes(&b2, dl.total),
                pct,
                if (host.len > 0) " · " else "",
                host,
            });
        } else if (stopped and dl.bytes > 0 and dl.total > dl.bytes) blk: {
            break :blk try std.fmt.allocPrint(c.temp(), "{s} / {s}{s}{s}", .{
                formatBytes(&b1, dl.bytes),
                formatBytes(&b2, dl.total),
                if (host.len > 0) " · " else "",
                host,
            });
        } else if (dl.total > 0 or dl.bytes > 0) blk: {
            const sz = formatBytes(&b1, if (dl.total > 0) dl.total else dl.bytes);
            break :blk if (host.len > 0)
                try std.fmt.allocPrint(c.temp(), "{s} · {s}", .{ sz, host })
            else
                try c.temp().dupe(u8, sz);
        } else if (host.len > 0)
            host
        else
            status_txt;
        try c.labelStyled(rect(tx, top_y + 22, tw, 17), meta, .{
            .px = 11.5,
            .color = if (dl.@"error".len > 0) p.danger else p.text_muted,
            .tnum = true,
            .ellipsis = true,
        });

        if (active) {
            const frac: f32 = if (dl.total > 0)
                @floatCast(std.math.clamp(@as(f64, @floatFromInt(dl.bytes)) / @as(f64, @floatFromInt(dl.total)), 0, 1))
            else
                0.28;
            try w.progressBar(c, rect(tx, card.bottom() - 14, tw, 4), frac, if (std.ascii.eqlIgnoreCase(dl.state, "paused")) .warning else .accent);
        }
    }
}

/// Full redesigned Real-Browser Library Manager (Bookmarks, History, Downloads).
pub fn paintLibrary(c: *C, r: Rect, s: *bv.State, tab: Record, sink: Sink) !void {
    const section = s.drawer orelse return;
    const p = c.palette;
    const lang = s.language;
    const downloads = if (s.downloads.len > 0) s.downloads else tab.downloads orelse &.{};

    // Esc clears non-empty search first, otherwise closes Library back to webpage.
    for (c.events.items) |ev| {
        if (ev.input == .key and ev.input.key.code == .escape and c.layout.focus_trap == null) {
            if (s.clear_history_confirm) {
                s.clear_history_confirm = false;
                c.requestFrame();
            } else if (s.library_search.textLen() > 0) {
                try s.library_search.setText("");
                s.library_offset = 0;
                c.requestFrame();
            } else {
                s.drawer = null;
                c.requestFrame();
                return;
            }
        }
    }

    const wide = r.w >= 640;
    var main = r;
    if (wide) {
        const rail_w: f32 = @min(216, r.w * 0.28);
        try paintLeftRail(c, rect(r.x, r.y, rail_w, r.h), s, tab, downloads, sink);
        if (s.drawer == null) return;
        main = rect(r.x + rail_w, r.y, @max(0, r.w - rail_w), r.h);
    } else {
        const hdr_h = try paintCompactHeader(c, r, s, tab, downloads, sink);
        if (s.drawer == null) return;
        main = rect(r.x, r.y + hdr_h, r.w, @max(0, r.h - hdr_h));
    }

    const cur = s.drawer orelse section;
    const pad_x: f32 = if (wide) 24 else 12;
    const col_w = @min(@as(f32, 780), @max(0, main.w - 2 * pad_x));
    const col_x = main.x + (main.w - col_w) * 0.5;
    var content_top = main.y + (if (wide) @as(f32, 16) else 10);

    if (wide) {
        // Wide mode sticky header bar: section title + count subtitle + capsule search pill + close button
        const hdr_h: f32 = 42;
        const close_r = rect(col_x + col_w - 28, content_top + 7, 28, 28);
        const search_w = std.math.clamp(col_w * 0.42, 180, 280);
        const search_r = rect(close_r.x - search_w - 8, content_top + 5, search_w, 32);
        const title_w = @max(0, search_r.x - col_x - 12);
        const heading = switch (cur) {
            .bookmarks => tr(lang, "Bookmarks", "书签"),
            .history => tr(lang, "History", "历史记录"),
            .downloads => tr(lang, "Downloads", "下载内容"),
        };
        const total_count = switch (cur) {
            .bookmarks => s.bookmarks.len,
            .history => s.history.len,
            .downloads => downloads.len,
        };
        try c.labelWeight(rect(col_x, content_top + 2, title_w, 22), heading, 17, .semibold, p.text, false);
        var sbuf: [48]u8 = undefined;
        const sub = switch (cur) {
            .bookmarks => if (lang == .zh_CN)
                (std.fmt.bufPrint(&sbuf, "共 {d} 个已收藏书签", .{total_count}) catch "")
            else
                (std.fmt.bufPrint(&sbuf, "{d} saved bookmarks", .{total_count}) catch ""),
            .history => if (lang == .zh_CN)
                (std.fmt.bufPrint(&sbuf, "共 {d} 条访问记录", .{total_count}) catch "")
            else
                (std.fmt.bufPrint(&sbuf, "{d} visited pages", .{total_count}) catch ""),
            .downloads => if (lang == .zh_CN)
                (std.fmt.bufPrint(&sbuf, "共 {d} 个下载文件", .{total_count}) catch "")
            else
                (std.fmt.bufPrint(&sbuf, "{d} downloaded files", .{total_count}) catch ""),
        };
        try c.labelStyled(rect(col_x, content_top + 24, title_w, 16), sub, .{ .px = 11.5, .color = p.text_subtle, .tnum = true });

        try paintSearchPillField(c, search_r, s, cur);
        if ((try w.iconButton(c, close_id, close_r, .x, .{ .tooltip = tr(lang, "Back to page (Esc)", "返回网页 (Esc)") })).clicked) {
            s.drawer = null;
            s.clear_history_confirm = false;
            c.requestFrame();
            return;
        }
        content_top += hdr_h + 10;
        try c.divider(rect(col_x, content_top - 4, col_w, 1 / c.scale));
        content_top += 8;
    }

    content_top += try paintClearHistoryConfirm(c, rect(col_x, content_top, col_w, 80), s, sink);

    const body = rect(main.x, content_top, main.w, @max(0, main.bottom() - content_top - 6));
    if (body.isEmpty() or col_w <= 20) return;

    const query = std.mem.trim(u8, s.library_search.text(), " \t\r\n");
    switch (cur) {
        .history => try paintHistoryContent(c, body, col_x, col_w, s, query, sink),
        .bookmarks => try paintBookmarksContent(c, body, col_x, col_w, s, tab, query, sink),
        .downloads => try paintDownloadsContent(c, body, col_x, col_w, s, tab, downloads, query, sink),
    }
}

/// Real-browser Toolbar Downloads Popover (anchored directly under the ↓ toolbar button).
pub fn paintDownloadsPopover(c: *C, r: Rect, s: *bv.State, tab: Record, sink: Sink) !void {
    const p = c.palette;
    const lang = s.language;
    const downloads = if (s.downloads.len > 0) s.downloads else tab.downloads orelse &.{};
    const inner = r.inset(.all(12));
    if (inner.isEmpty()) return;

    const active_n = activeDownloadCount(downloads);
    const all_btn_w: f32 = 88;
    const all_btn_r = rect(inner.right() - all_btn_w, inner.y, all_btn_w, 26);
    try c.icon(.download, rect(inner.x, inner.y + 5, 15, 15), p.accent);
    try c.labelWeight(rect(inner.x + 21, inner.y + 2, @max(0, all_btn_r.x - inner.x - 28), 22), tr(lang, "Recent downloads", "最近下载"), 13.5, .semibold, p.text, false);
    if ((try w.button(c, dl_pop_open_all_id, all_btn_r, .{
        .variant = .subtle,
        .label = tr(lang, "Show all", "全部下载"),
    })).clicked) {
        s.downloads_popover_open = false;
        s.drawer = .downloads;
        s.library_offset = 0;
        c.requestFrame();
        return;
    }

    const div_y = inner.y + 32;
    try c.divider(rect(inner.x, div_y, inner.w, 1 / c.scale));

    if (downloads.len == 0) {
        const empty = rect(inner.x, div_y + 8, inner.w, @max(0, inner.bottom() - div_y - 8));
        const med = rect(empty.x + (empty.w - 38) * 0.5, empty.y + 14, 38, 38);
        try c.border(med, 12, ui.theme.withAlpha(p.accent, if (p.dark) 0.16 else 0.10), ui.theme.withAlpha(p.accent, 0.24), 1 / c.scale);
        try c.icon(.download, med.inset(.all(9.5)), p.accent);
        try c.labelWeight(rect(empty.x, med.bottom() + 10, empty.w, 20), tr(lang, "No downloads yet", "暂无下载记录"), 13, .semibold, p.text, true);
        try paintWrappedCentered(c, rect(empty.x + 12, med.bottom() + 30, @max(0, empty.w - 24), 34), tr(lang, "Downloaded files will appear here for quick access.", "下载的文件会显示在这里，方便随时打开或定位。"), 11.5, p.text_muted);
        return;
    }

    _ = active_n;
    const max_rows = @min(downloads.len, 5);
    var y = div_y + 8;
    const row_h: f32 = 56;
    for (downloads[0..max_rows], 0..) |dl, i| {
        if (y + row_h > inner.bottom() + 2) break;
        const row = rect(inner.x, y, inner.w, row_h - 4);
        const row_key = w.childId(id("dl.pop.row"), i);
        const active = isDownloadActive(dl.state);
        const completed = isDownloadCompleted(dl.state);
        const hot = row.contains(c.pointer);
        if (hot) try c.box(row, 9, ui.glass.glassHoverBg(p));

        const med = rect(row.x + 6, row.y + (row.h - 32) * 0.5, 32, 32);
        try paintDownloadFileMedallion(c, med, dl);

        var rx = row.right() - 6;
        const by = row.y + (row.h - 24) * 0.5;
        if (active) {
            const cr = rect(rx - 24, by, 24, 24);
            if (try rowActionIcon(c, w.childId(row_key, 1), cr, .x, tr(lang, "Cancel download", "取消下载"), true, null)) {
                sink.emit(.{ .browser_command = .{ .tab_id = tab.snapshot.tab_id, .command = .cancel_download, .extra = dl.id } });
                c.requestFrame();
            }
            rx = cr.x - 4;
        } else if (completed) {
            const rr = rect(rx - 24, by, 24, 24);
            if (try rowActionIcon(c, w.childId(row_key, 2), rr, .folder_open, tr(lang, "Show in folder", "在文件夹中显示"), false, null)) {
                sink.emit(.{ .browser_command = .{ .tab_id = tab.snapshot.tab_id, .command = .reveal_download, .extra = dl.id } });
                s.downloads_popover_open = false;
                c.requestFrame();
            }
            rx = rr.x - 2;
            const or_r = rect(rx - 24, by, 24, 24);
            if (try rowActionIcon(c, w.childId(row_key, 3), or_r, .external_link, tr(lang, "Open file", "打开文件"), false, null)) {
                sink.emit(.{ .browser_command = .{ .tab_id = tab.snapshot.tab_id, .command = .open_download, .extra = dl.id } });
                s.downloads_popover_open = false;
                c.requestFrame();
            }
            rx = or_r.x - 4;
        }

        const tx = med.right() + 9;
        const tw = @max(0, rx - tx);
        const name = if (dl.name.len > 0) dl.name else dl.id;
        try c.labelWeight(rect(tx, row.y + 6, tw, 18), name, 12.5, .medium, p.text, false);
        var b1: [24]u8 = undefined;
        var b2: [24]u8 = undefined;
        const status = downloadStatusLabel(lang, dl.state);
        const sub = if (active and dl.total > 0)
            try std.fmt.allocPrint(c.temp(), "{s} / {s}", .{ formatBytes(&b1, dl.bytes), formatBytes(&b2, dl.total) })
        else if (dl.total > 0 or dl.bytes > 0)
            try std.fmt.allocPrint(c.temp(), "{s} · {s}", .{ formatBytes(&b1, if (dl.total > 0) dl.total else dl.bytes), status })
        else
            status;
        try c.labelStyled(rect(tx, row.y + 24, tw, 15), sub, .{ .px = 11, .color = p.text_muted, .tnum = true, .ellipsis = true });
        if (active) {
            const frac: f32 = if (dl.total > 0)
                @floatCast(std.math.clamp(@as(f64, @floatFromInt(dl.bytes)) / @as(f64, @floatFromInt(dl.total)), 0, 1))
            else
                0.28;
            try w.progressBar(c, rect(tx, row.bottom() - 6, tw, 3), frac, .accent);
        }
        y += row_h;
    }
}

pub fn downloadsPopoverHeight(s: *const bv.State, tab: Record) f32 {
    const downloads = if (s.downloads.len > 0) s.downloads else tab.downloads orelse &.{};
    if (downloads.len == 0) return 188;
    const rows = @min(downloads.len, 5);
    return 64 + num(rows) * 56;
}

/// Real-browser Toolbar Bookmark Editor Popover (anchored under the ★ star button).
pub fn paintBookmarkPopover(c: *C, r: Rect, s: *bv.State, tab: Record, sink: Sink) !void {
    const p = c.palette;
    const lang = s.language;
    const t = tab.snapshot;
    const inner = r.inset(.all(14));
    if (inner.isEmpty()) return;

    try c.icon(.star_filled, rect(inner.x, inner.y + 3, 16, 16), p.warning);
    const heading = if (s.bookmark_newly_added) tr(lang, "Bookmark added", "已添加到书签") else tr(lang, "Edit bookmark", "编辑书签");
    try c.labelWeight(rect(inner.x + 22, inner.y, @max(0, inner.w - 48), 22), heading, 13.5, .semibold, p.text, false);
    if (try rowActionIcon(c, id("bm.pop.close"), rect(inner.right() - 24, inner.y - 1, 24, 24), .x, tr(lang, "Close", "关闭"), false, null)) {
        s.bookmark_popover_open = false;
        c.requestFrame();
        return;
    }

    try c.labelWeight(rect(inner.x, inner.y + 30, inner.w, 16), tr(lang, "Name", "名称"), 11.5, .medium, p.text_muted, false);
    const inp_r = rect(inner.x, inner.y + 49, inner.w, 32);
    const res = try w.textInput(c, bookmark_title_id, inp_r, &s.bookmark_title, .{
        .placeholder = tr(lang, "Bookmark name", "书签名称"),
        .font = .{ .px = 12.5 },
    });
    const clean = try formatDisplayUrl(c.temp(), t.url);
    try c.icon(.globe, rect(inner.x + 2, inp_r.bottom() + 10, 12, 12), p.text_subtle);
    try c.labelStyled(rect(inner.x + 19, inp_r.bottom() + 8, @max(0, inner.w - 21), 16), clean, .{
        .px = 11.5,
        .color = p.text_muted,
        .ellipsis = true,
    });

    const foot_y = inner.bottom() - 30;
    const rm_r = rect(inner.x, foot_y, 82, 30);
    const done_r = rect(inner.right() - 82, foot_y, 82, 30);
    if ((try w.button(c, bookmark_remove_id, rm_r, .{
        .variant = .secondary,
        .leading = .trash_2,
        .label = tr(lang, "Remove", "移除"),
    })).clicked) {
        sink.emit(.{ .browser_command = .{ .tab_id = t.tab_id, .command = .delete_bookmark, .url = t.url } });
        s.bookmark_popover_open = false;
        c.requestFrame();
        return;
    }
    const done_clicked = (try w.button(c, bookmark_done_id, done_r, .{
        .variant = .primary,
        .label = tr(lang, "Done", "完成"),
    })).clicked;
    if (done_clicked or res.submitted) {
        const chosen_title = std.mem.trim(u8, s.bookmark_title.text(), " \t\r\n");
        sink.emit(.{ .browser_command = .{
            .tab_id = t.tab_id,
            .command = .save_bookmark,
            .url = t.url,
            .extra = if (chosen_title.len > 0) chosen_title else t.title,
        } });
        s.bookmark_popover_open = false;
        c.requestFrame();
    }
}

test "browser library helpers format bytes, extract hosts, and group RFC3339 history dates accurately" {
    const t = std.testing;
    var buf: [32]u8 = undefined;
    try t.expectEqualStrings("512 B", formatBytes(&buf, 512));
    try t.expectEqualStrings("2.0 KB", formatBytes(&buf, 2048));
    try t.expectEqualStrings("12.5 MB", formatBytes(&buf, 12 * 1024 * 1024 + 512 * 1024));
    try t.expectEqualStrings("1.50 GB", formatBytes(&buf, 1610612736));

    try t.expectEqualStrings("google.com", extractHost("https://www.google.com/search?q=test"));
    try t.expectEqualStrings("github.com", extractHost("https://github.com/login"));
    try t.expectEqualStrings("127.0.0.1:49329", extractHost("http://127.0.0.1:49329/"));
    try t.expect(isLocalHost(extractHost("http://127.0.0.1:49329/")));
    try t.expect(!isLocalHost(extractHost("https://github.com/")));

    const today = parseIsoDateDays("2026-12-27T09:30:00Z").?;
    try t.expectEqual(DateBucket.today, historyBucket("2026-12-27T08:15:00Z", today));
    try t.expectEqual(DateBucket.yesterday, historyBucket("2026-12-26T22:10:00Z", today));
    try t.expectEqual(DateBucket.week, historyBucket("2026-12-22T14:00:00Z", today));
    try t.expectEqual(DateBucket.older, historyBucket("2026-12-10T10:00:00Z", today));
    try t.expectEqual(DateBucket.recent, historyBucket("", today));
    try t.expectEqualStrings("08:15", parseIsoHm("2026-12-27T08:15:00Z").?);
}
