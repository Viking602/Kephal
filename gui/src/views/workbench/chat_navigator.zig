//! Right-edge vertical scroll navigator for the chat timeline.
//! Maps user prompts, steering messages, approvals, errors, interruptions, and tool
//! milestones with fisheye hover zoom, drag-to-scrub, preview tooltip popover, and
//! arrival flash highlight.
const std = @import("std");
const b = @import("mod.zig");
const rect = b.rect;
const w = b.w;
const A = std.mem.Allocator;

pub const MarkerKind = enum {
    user,
    steer,
    approval,
    error_item,
    interrupted,
    milestone,

    pub fn label(self: MarkerKind, s: *const b.WorkbenchState) []const u8 {
        return switch (self) {
            .user => s.tr("User message", "用户消息"),
            .steer => s.tr("Steering", "中途插话"),
            .approval => s.tr("Waiting for input", "等待批准或输入"),
            .error_item => s.tr("Error", "错误"),
            .interrupted => s.tr("Interrupted", "已中断"),
            .milestone => s.tr("Tool milestone", "工具里程碑"),
        };
    }

    pub fn color(self: MarkerKind, pal: b.ui.theme.Palette, active: bool) w.Color {
        return switch (self) {
            .error_item => if (active) pal.danger else b.ui.theme.withAlpha(pal.danger, 0.78),
            .interrupted => if (active) pal.warning else b.ui.theme.withAlpha(pal.warning, 0.80),
            .approval => if (active) pal.wait_accent else b.ui.theme.withAlpha(pal.wait_accent, 0.84),
            .steer => if (active) pal.accent else b.ui.theme.withAlpha(pal.accent, 0.65),
            .milestone => if (active) pal.info else b.ui.theme.withAlpha(pal.info, 0.56),
            .user => if (active) pal.text else b.ui.theme.withAlpha(pal.text_muted, if (pal.dark) 0.44 else 0.38),
        };
    }

    pub fn isPriority(self: MarkerKind) bool {
        return self == .error_item or self == .interrupted or self == .approval;
    }
};

pub const Marker = struct {
    list_index: usize,
    segment_key: u64,
    kind: MarkerKind,
    title: []const u8,
    preview: []const u8 = "",
    pending: bool = false,
};

pub const NavState = struct {
    hovered: ?usize = null,
    dragging: bool = false,
    scroll: ?struct { from: f64, to: f64, at: f64 } = null,
    flash_key: ?u64 = null,
    flash_until: f64 = 0,
    markers: std.ArrayList(Marker) = .empty,
    /// Owns marker titles and previews. Markers are rebuilt only when the timeline changes,
    /// so their text must outlive the frame arena that built it.
    text: std.heap.ArenaAllocator.State = .{},

    pub fn deinit(self: *NavState, a: A) void {
        self.markers.deinit(a);
        self.text.promote(a).deinit();
        self.* = .{};
    }

    /// Copies every marker title and preview into the navigator text arena.
    fn ownText(self: *NavState, a: A) !void {
        var arena = self.text.promote(a);
        defer self.text = arena.state;
        _ = arena.reset(.retain_capacity);
        const owned = arena.allocator();
        for (self.markers.items) |*m| {
            m.title = try owned.dupe(u8, m.title);
            m.preview = try owned.dupe(u8, m.preview);
        }
    }

    pub fn triggerFlash(self: *NavState, key: u64, now: f64) void {
        self.flash_key = key;
        self.flash_until = now + 1.2;
    }

    pub fn flashStrength(self: *const NavState, key: u64, now: f64) f32 {
        if (self.flash_key != key or now >= self.flash_until) return 0;
        const remain = self.flash_until - now;
        return std.math.clamp(@as(f32, @floatCast(remain / 1.2)), 0, 1);
    }
};

pub fn fisheyeWidth(distance_px: f32, hovered: bool) f32 {
    if (!hovered) return 6;
    const sigma: f32 = 24;
    const norm = distance_px / sigma;
    const boost = @exp(-0.5 * norm * norm);
    return 6 + 10 * boost;
}

pub fn tickY(rail: b.R, index: usize, total: usize) f32 {
    const pad: f32 = 8;
    const span = @max(1, rail.h - 2 * pad);
    if (total <= 1) return rail.y + pad + span * 0.5;
    return rail.y + pad + span * (b.num(index) / b.num(total - 1));
}

pub fn nearestMarkerIndex(rail: b.R, y: f32, total: usize) usize {
    if (total <= 1) return 0;
    const pad: f32 = 8;
    const span = @max(1, rail.h - 2 * pad);
    const frac = std.math.clamp((y - (rail.y + pad)) / span, 0, 1);
    return @min(total - 1, @as(usize, @intFromFloat(@round(frac * b.num(total - 1)))));
}

fn splitHeadline(raw: []const u8, fallback_title: []const u8) Headline {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return .{ .title = fallback_title, .preview = "" };
    if (std.mem.indexOfScalar(u8, trimmed, '\n')) |nl| {
        const first = std.mem.trim(u8, trimmed[0..nl], " \t\r");
        const rest = std.mem.trim(u8, trimmed[nl + 1 ..], " \t\r\n");
        return .{ .title = b.fallback(first, fallback_title), .preview = rest };
    }
    return .{ .title = trimmed, .preview = "" };
}

/// Headline and preview text shown for one navigation marker.
const Headline = struct { title: []const u8, preview: []const u8 = "" };

/// Truncates text to max_runes code points after flattening line breaks and repeated spaces.
fn truncateInline(a: A, raw: []const u8, max_runes: usize) ![]const u8 {
    var flat: std.ArrayList(u8) = .empty;
    var space = false;
    for (std.mem.trim(u8, raw, " \t\r\n")) |ch| {
        const blank = ch == ' ' or ch == '\r' or ch == '\n' or ch == '\t';
        if (blank) {
            if (!space) try flat.append(a, ' ');
            space = true;
        } else {
            try flat.append(a, ch);
            space = false;
        }
    }
    const s = flat.items;
    var it = (std.unicode.Utf8View.init(s) catch return s).iterator();
    var count: usize = 0;
    var cut: usize = 0;
    const keep = @max(1, max_runes -| 1);
    while (it.nextCodepointSlice()) |_| {
        count += 1;
        if (count == keep) cut = it.i;
    }
    if (count <= max_runes) return s;
    return std.mem.concat(a, u8, &.{ std.mem.trimEnd(u8, s[0..cut], " "), "…" });
}

const AskOption = struct { label: []const u8 = "" };
const AskQuestion = struct { header: []const u8 = "", question: []const u8 = "", options: []const AskOption = &.{} };
const AskPayload = struct { questions: []const AskQuestion = &.{} };

/// Parses the question list of an async_user_input event or a requestUserInput approval.
fn askQuestions(a: A, raw: []const u8) []const AskQuestion {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0 or trimmed[0] != '{') return &.{};
    const parsed = std.json.parseFromSliceLeaky(AskPayload, a, trimmed, b.p.parse_options) catch return &.{};
    return parsed.questions;
}

/// Builds the marker text for an agent question: the first question as title, then up to two
/// more questions or up to three option labels as the preview.
fn askHeadline(a: A, raw: []const u8, fallback_title: []const u8) !Headline {
    const qs = askQuestions(a, raw);
    if (qs.len == 0) return splitHeadline(raw, fallback_title);
    var title = try truncateInline(a, qs[0].question, 64);
    if (title.len == 0) title = try truncateInline(a, qs[0].header, 64);
    if (title.len == 0) title = fallback_title;
    var extras: std.ArrayList([]const u8) = .empty;
    if (qs.len > 1) {
        for (qs[1..]) |q| {
            if (std.mem.trim(u8, q.question, " \t\r\n").len > 0) try extras.append(a, try truncateInline(a, q.question, 72));
            if (extras.items.len >= 2) break;
        }
    } else if (qs[0].options.len > 0) {
        var opts: std.ArrayList([]const u8) = .empty;
        for (qs[0].options) |o| {
            const lbl = std.mem.trim(u8, o.label, " \t\r\n");
            if (lbl.len > 0) try opts.append(a, lbl);
            if (opts.items.len >= 3) break;
        }
        if (opts.items.len > 0) try extras.append(a, try std.mem.join(a, " · ", opts.items));
    }
    return .{ .title = title, .preview = try std.mem.join(a, "\n", extras.items) };
}

/// A leading JSON object and the text that follows it, as runtime events carry them.
const EventPayload = struct {
    obj: ?std.json.ObjectMap = null,
    trailing: []const u8 = "",

    fn split(a: A, raw: []const u8) EventPayload {
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (trimmed.len == 0 or trimmed[0] != '{') return .{ .trailing = trimmed };
        var depth: usize = 0;
        var in_string = false;
        var escaped = false;
        const end = for (trimmed, 0..) |ch, i| {
            if (in_string) {
                if (escaped) escaped = false else if (ch == '\\') escaped = true else if (ch == '"') in_string = false;
                continue;
            }
            switch (ch) {
                '"' => in_string = true,
                '{', '[' => depth += 1,
                '}', ']' => {
                    depth -|= 1;
                    if (depth == 0) break i + 1;
                },
                else => {},
            }
        } else return .{ .trailing = trimmed };
        const value = std.json.parseFromSliceLeaky(std.json.Value, a, trimmed[0..end], .{}) catch return .{ .trailing = trimmed };
        if (value != .object) return .{ .trailing = trimmed };
        return .{ .obj = value.object, .trailing = std.mem.trim(u8, trimmed[end..], " \t\r\n") };
    }

    /// Looks a key up exactly, then case-insensitively.
    fn field(self: EventPayload, key: []const u8) ?std.json.Value {
        const obj = self.obj orelse return null;
        if (obj.get(key)) |v| return v;
        var it = obj.iterator();
        while (it.next()) |kv| if (std.ascii.eqlIgnoreCase(kv.key_ptr.*, key)) return kv.value_ptr.*;
        return null;
    }

    fn string(self: EventPayload, keys: []const []const u8) []const u8 {
        for (keys) |k| if (self.field(k)) |v| if (v == .string) {
            const t = std.mem.trim(u8, v.string, " \t\r\n");
            if (t.len > 0) return t;
        };
        return "";
    }

    fn int(self: EventPayload, key: []const u8) i64 {
        const v = self.field(key) orelse return 0;
        return switch (v) {
            .integer => |n| n,
            .float => |n| @intFromFloat(n),
            .number_string => |n| std.fmt.parseInt(i64, n, 10) catch 0,
            else => 0,
        };
    }

    fn boolean(self: EventPayload, key: []const u8) bool {
        const v = self.field(key) orelse return false;
        return v == .bool and v.bool;
    }

    /// The human message of a runtime event, or the text that follows its JSON object.
    fn message(self: EventPayload) []const u8 {
        const msg = self.string(&.{ "message", "rationale", "summary", "review", "status", "detail", "error" });
        return if (msg.len > 0) msg else self.trailing;
    }
};

fn titleKey(e: b.p.Entry) []const u8 {
    return std.mem.trim(u8, e.Title, " \t\r\n");
}

fn isAskEvent(e: b.p.Entry) bool {
    return b.same(e.Kind, "event") and std.ascii.eqlIgnoreCase(titleKey(e), "async_user_input");
}

/// IDs of agent questions that still wait for an answer: async_user_input events after the
/// last user, steer or input entry.
fn pendingAskIds(a: A, entries: []const b.p.Entry) !std.StringHashMapUnmanaged(void) {
    var ids: std.StringHashMapUnmanaged(void) = .empty;
    var i = entries.len;
    while (i > 0) {
        i -= 1;
        const e = entries[i];
        if (b.same(e.Kind, "input") or b.same(e.Kind, "user") or b.same(e.Kind, "steer")) break;
        if (isAskEvent(e) and e.ID.len > 0 and askQuestions(a, e.Text).len > 0) try ids.put(a, e.ID, {});
    }
    return ids;
}

/// Marker data for a runtime event, diagnostic, or hook entry.
const EventMarker = struct { kind: MarkerKind, text: Headline, pending: bool = false };

/// Maps agent questions, failed hooks, interrupts, exhausted rate limits, and runtime errors to
/// navigator markers. Other entries return null. A question ID gets one marker only.
fn eventMarker(f: *b.Frame, e: b.p.Entry, pending: *const std.StringHashMapUnmanaged(void), seen: *std.StringHashMapUnmanaged(void)) !?EventMarker {
    const a = f.c.temp();
    if (b.same(e.Kind, "hook")) {
        const failed = b.contains(e.Status, "fail") or b.contains(e.Status, "block") or b.contains(e.Status, "err") or (e.ExitCode orelse 0) != 0;
        if (!failed) return null;
        const detail = std.mem.trim(u8, b.fallback(e.OutputTail, b.fallback(e.OutputHead, e.Text)), " \t\r\n");
        return .{ .kind = .error_item, .text = .{
            .title = b.fallback(titleKey(e), f.s.tr("Hook failed", "钩子执行失败")),
            .preview = splitHeadline(detail, "").title,
        } };
    }
    if (!b.same(e.Kind, "event") and !b.same(e.Kind, "diagnostic")) return null;
    const key = titleKey(e);
    if (std.ascii.eqlIgnoreCase(key, "async_user_input")) {
        if (e.ID.len > 0) {
            if (seen.contains(e.ID)) return null;
            try seen.put(a, e.ID, {});
        }
        return .{
            .kind = .approval,
            .text = try askHeadline(a, e.Text, f.s.tr("Waiting for input", "等待输入")),
            .pending = e.ID.len > 0 and pending.contains(e.ID),
        };
    }
    const payload = EventPayload.split(a, e.Text);
    if (std.ascii.eqlIgnoreCase(key, "hook")) {
        const st = payload.string(&.{"status"});
        const failed = b.contains(e.Status, "block") or b.contains(e.Status, "fail") or b.contains(e.Status, "error") or
            std.ascii.eqlIgnoreCase(st, "blocked") or std.ascii.eqlIgnoreCase(st, "failed") or std.ascii.eqlIgnoreCase(st, "error");
        if (failed) {
            const raw = std.mem.trim(u8, e.Text, " \t\r\n");
            return .{ .kind = .error_item, .text = splitHeadline(b.fallback(raw, key), f.s.tr("Hook failed", "钩子执行失败")) };
        }
    }
    if (std.ascii.eqlIgnoreCase(key, "interrupt")) {
        return .{ .kind = .interrupted, .text = splitHeadline(payload.message(), f.s.tr("Interrupt", "中断")) };
    }
    if (std.ascii.eqlIgnoreCase(key, "ratelimit")) {
        if (!std.ascii.eqlIgnoreCase(e.Status, "failed") and payload.int("usedPercent") < 100 and !payload.boolean("depleted")) return null;
        return .{ .kind = .error_item, .text = splitHeadline(payload.message(), f.s.tr("Rate limit reached", "已达速率上限")) };
    }
    if (std.ascii.eqlIgnoreCase(key, "error") or (std.ascii.eqlIgnoreCase(e.Status, "failed") and !std.ascii.eqlIgnoreCase(key, "retry"))) {
        return .{ .kind = .error_item, .text = splitHeadline(payload.message(), f.s.tr("Runtime error", "运行时错误")) };
    }
    return null;
}

/// Scans timeline segments and pending approvals to extract chronological navigation markers.
/// A collapsed turn receipt also lists the key events folded inside it (agent questions, failed
/// hooks, interrupts, exhausted rate limits, runtime errors), so a user can jump to that turn.
pub fn extractMarkers(f: *b.Frame) !void {
    const s = &f.s.timeline;
    const nav = &s.navigator;
    nav.markers.clearRetainingCapacity();
    const a = f.s.allocator;
    const entries = f.store.timeline;
    const history_offset: usize = @intFromBool(s.history_slot);
    const tmp = f.c.temp();
    const pending = try pendingAskIds(tmp, entries);
    var seen_asks: std.StringHashMapUnmanaged(void) = .empty;
    // Entries that own a visible row. The rest of a turn range is folded into its receipt.
    const visible = try tmp.alloc(bool, entries.len);
    @memset(visible, false);
    for (s.segments.items) |seg| if (seg.kind != .turn) {
        for (seg.start..@min(seg.end, entries.len)) |i| visible[i] = true;
    };

    for (s.segments.items, 0..) |seg, si| {
        const list_idx = si + history_offset;
        if (seg.kind == .turn) {
            if (seg.calls >= 3) {
                const title = try std.fmt.allocPrint(f.c.temp(), "{d} {s}", .{ seg.calls, f.s.tr("tool calls", "次工具调用") });
                try nav.markers.append(a, .{
                    .list_index = list_idx,
                    .segment_key = seg.key,
                    .kind = .milestone,
                    .title = title,
                });
            }
            for (seg.start..@min(seg.end, entries.len)) |i| {
                if (visible[i] or b.chat.hiddenEntry(entries[i])) continue;
                const m = (try eventMarker(f, entries[i], &pending, &seen_asks)) orelse continue;
                try nav.markers.append(a, .{
                    .list_index = list_idx,
                    .segment_key = seg.key,
                    .kind = m.kind,
                    .title = m.text.title,
                    .preview = m.text.preview,
                    .pending = m.pending,
                });
            }
            continue;
        }
        if (seg.start >= entries.len) continue;
        const e = entries[seg.start];
        if (b.same(e.Kind, "input") or b.same(e.Kind, "user")) {
            const sp = splitHeadline(e.Text, f.s.tr("User message", "用户消息"));
            try nav.markers.append(a, .{
                .list_index = list_idx,
                .segment_key = seg.key,
                .kind = .user,
                .title = sp.title,
                .preview = sp.preview,
            });
        } else if (b.same(e.Kind, "steer")) {
            const sp = splitHeadline(e.Text, f.s.tr("Steering message", "中途插话"));
            try nav.markers.append(a, .{
                .list_index = list_idx,
                .segment_key = seg.key,
                .kind = .steer,
                .title = sp.title,
                .preview = sp.preview,
            });
        } else if (b.same(e.Kind, "result") and (b.contains(e.Status, "fail") or b.contains(e.Status, "err"))) {
            const sp = splitHeadline(e.Text, f.s.tr("Turn failed", "本轮失败"));
            try nav.markers.append(a, .{
                .list_index = list_idx,
                .segment_key = seg.key,
                .kind = .error_item,
                .title = sp.title,
                .preview = sp.preview,
            });
        } else if (b.same(e.Kind, "result") and (b.contains(e.Status, "interrupt") or b.contains(e.Status, "cancel"))) {
            const sp = splitHeadline(e.Text, f.s.tr("Turn interrupted", "本轮已中断"));
            try nav.markers.append(a, .{
                .list_index = list_idx,
                .segment_key = seg.key,
                .kind = .interrupted,
                .title = sp.title,
                .preview = sp.preview,
            });
        } else if (try eventMarker(f, e, &pending, &seen_asks)) |m| {
            try nav.markers.append(a, .{
                .list_index = list_idx,
                .segment_key = seg.key,
                .kind = m.kind,
                .title = m.text.title,
                .preview = m.text.preview,
                .pending = m.pending,
            });
        } else if (seg.kind == .tools and seg.calls >= 2) {
            const title = try std.fmt.allocPrint(f.c.temp(), "{d} {s}", .{ seg.calls, f.s.tr("tool steps", "个工具步骤") });
            try nav.markers.append(a, .{
                .list_index = list_idx,
                .segment_key = seg.key,
                .kind = .milestone,
                .title = title,
            });
        }
    }

    const base_approval = s.segments.items.len + history_offset;
    const approvals = f.snap.Approvals orelse &.{};
    for (s.approvals.items, 0..) |ai, idx| {
        if (ai >= approvals.len) continue;
        const appr = approvals[ai];
        const sp = if (b.same(appr.Method, "item/tool/requestUserInput") and askQuestions(tmp, appr.Summary).len > 0)
            try askHeadline(tmp, appr.Summary, f.s.tr("Waiting for input", "等待输入"))
        else
            splitHeadline(b.fallback(std.mem.trim(u8, appr.Summary, " \t\r\n"), appr.Method), f.s.tr("Waiting for approval", "等待批准"));
        try nav.markers.append(a, .{
            .list_index = base_approval + idx,
            .segment_key = b.keyId(b.id("ask"), appr.ID),
            .kind = .approval,
            .title = sp.title,
            .preview = sp.preview,
            .pending = true,
        });
    }
    try nav.ownText(a);
}

pub fn jumpTo(f: *b.Frame, marker: Marker) void {
    const s = &f.s.timeline;
    s.list.following_bottom = false;
    const target_offset = s.list.rowOffset(marker.list_index);
    if (f.c.scheduler.reduce_motion or f.c.instant_transition) {
        s.list.scrollTo(target_offset);
        s.navigator.scroll = null;
    } else s.navigator.scroll = .{ .from = s.list.scroll_y, .to = target_offset, .at = f.c.workbench_time };
    s.navigator.triggerFlash(marker.segment_key, f.c.workbench_time);
    f.c.requestFrame();
}

pub fn advance(f: *b.Frame) void {
    const s = &f.s.timeline;
    const scroll = s.navigator.scroll orelse return;
    for (f.c.events.items) |ev| if (ev.input == .scroll or (ev.input == .down and ev.target != b.id("chat.nav.rail"))) {
        s.navigator.scroll = null;
        return;
    };
    const u: f64 = if (f.c.instant_transition or f.c.scheduler.reduce_motion) 1 else std.math.clamp((f.c.workbench_time - scroll.at) / 0.22, 0, 1);
    s.list.scrollTo(std.math.lerp(scroll.from, scroll.to, b.core.motion.Easing.sample(.easeOutCubic, u)));
    if (u >= 1) s.navigator.scroll = null else if (!f.c.paused()) f.c.animate();
}

fn railRect(r: b.R, top: f32, n: usize, max_scroll: f64) ?b.R {
    const available = r.h - top - 24;
    if (r.w < 260 or available < 96 or (n < 2 and max_scroll <= 60) or (n == 0 and max_scroll <= 120)) return null;
    const budget = @min(available, @max(120, available * 0.68));
    const h = if (n < 2) @min(budget, std.math.clamp(available * 0.36, 72, 148)) else @min(budget, b.num(n - 1) * 8.5 + 16);
    const narrow = r.w < 840;
    return rect(r.x + @as(f32, if (narrow) 4 else 10), r.y + top + 10 + (available - h) / 2, if (narrow) 18 else 24, h);
}

fn sampledMarkers(a: A, markers: []const Marker, slots: usize, active: usize) ![]const Marker {
    if (markers.len <= slots) return markers;
    const picked = try a.alloc(bool, markers.len);
    @memset(picked, false);
    picked[0] = true;
    picked[markers.len - 1] = true;
    const clamped_active = @min(active, markers.len - 1);
    picked[clamped_active] = true;
    var count: usize = if (clamped_active == 0 or clamped_active == markers.len - 1) 2 else 3;
    for (markers, 0..) |m, i| {
        if (count >= slots) break;
        if (!picked[i] and m.kind.isPriority()) {
            picked[i] = true;
            count += 1;
        }
    }
    for (1..slots + 1) |k| {
        if (count >= slots) break;
        const i: usize = @intFromFloat(@round(b.num(k) * b.num(markers.len - 1) / b.num(slots + 1)));
        if (!picked[i]) {
            picked[i] = true;
            count += 1;
        }
    }
    for (picked) |*keep| {
        if (count >= slots) break;
        if (!keep.*) {
            keep.* = true;
            count += 1;
        }
    }
    var result: std.ArrayList(Marker) = .empty;
    for (markers, picked) |m, keep| if (keep) {
        try result.append(a, m);
    };
    return result.items;
}

/// Reports whether a timeline row paints its arrival highlight on its own message bubble.
/// User prompts and steering messages do. Folded receipts, errors, interruptions and other
/// full-width rows use the row-wide highlight of paintArrivalHighlight.
pub fn isSelfHighlightedRow(kind: anytype, e: b.p.Entry) bool {
    return kind == .entry and (b.same(e.Kind, "input") or b.same(e.Kind, "user") or b.same(e.Kind, "steer"));
}

/// Paints the arrival highlight strictly inside a message bubble contour: a translucent accent
/// fill, an inner glow, and a 2 px accent ring inset by 1 px. The corner radii follow the bubble,
/// including its smaller bottom-right tail corner, so no edge escapes the bubble and the
/// layout does not move.
pub fn paintBubbleHighlight(f: *b.Frame, key: u64, bubble: b.R, radius: f32, tail: f32) !void {
    const strength = f.s.timeline.navigator.flashStrength(key, f.c.workbench_time);
    if (strength <= 0.01 or bubble.w <= 2 or bubble.h <= 2) return;
    const c = f.c;
    if (!c.scheduler.reduce_motion and !c.paused()) c.animate();
    const p = c.palette;
    const hl = if (p.preset == .graphite) p.text else p.accent;
    const fill_alpha: f32 = if (p.dark) 0.16 else 0.11;
    const glow_alpha: f32 = if (p.dark) 0.34 else 0.24;
    const ring_alpha: f32 = if (p.dark) 0.94 else 0.90;
    const q = c.pixels(bubble);
    const rad = @min(radius, bubble.w / 2, bubble.h / 2) * c.scale;
    const tail_px = @min(tail, bubble.w / 2, bubble.h / 2) * c.scale;
    const first = c.scene.items.items.len;
    try c.scene.box(q, rad, b.ui.theme.withAlpha(hl, fill_alpha * strength));
    try c.scene.shadow(q, rad, b.ui.theme.withAlpha(hl, glow_alpha * strength), 12 * c.scale, q, true);
    for (c.scene.items.items[first..]) |*item| item.i.radii[2] = tail_px;
    const ring = rect(bubble.x + 1, bubble.y + 1, @max(0, bubble.w - 2), @max(0, bubble.h - 2));
    const ring_first = c.scene.items.items.len;
    try c.scene.border(c.pixels(ring), @max(0, rad - c.scale), @splat(0), b.ui.theme.withAlpha(hl, ring_alpha * strength), @splat(2 * c.scale), false);
    for (c.scene.items.items[ring_first..]) |*item| {
        item.i.radii[2] = @max(0, tail_px - c.scale);
        item.i.inner[2] = @max(0, tail_px - 3 * c.scale);
    }
}

pub fn paintArrivalHighlight(f: *b.Frame, key: u64, row_rect: b.R) !void {
    const strength = f.s.timeline.navigator.flashStrength(key, f.c.workbench_time);
    if (strength <= 0.01 or row_rect.w <= 4 or row_rect.h <= 4) return;
    const c = f.c;
    if (!c.scheduler.reduce_motion and !c.paused()) c.animate();
    const hl = c.palette.accent;
    try c.border(row_rect, 10, b.ui.theme.withAlpha(c.palette.accent_surface, 0.55 * strength), b.ui.theme.withAlpha(hl, 0.65 * strength), 1.25);
    if (row_rect.h >= 12) {
        try c.box(rect(row_rect.x + 2, row_rect.y + 4, 3, row_rect.h - 8), 1.5, b.ui.theme.withAlpha(hl, 0.90 * strength));
    }
}

pub fn paint(f: *b.Frame, timeline_rect: b.R) !void {
    const c = f.c;
    const s = &f.s.timeline;
    const nav = &s.navigator;
    const rail = railRect(timeline_rect, s.top_pad, nav.markers.items.len, s.list.maxScroll()) orelse {
        nav.hovered = null;
        nav.dragging = false;
        return;
    };
    const range = s.list.visibleRange(s.list.viewport_h, 0);
    const mid = (range.first + range.last) / 2;
    var active: usize = 0;
    var best: usize = std.math.maxInt(usize);
    for (nav.markers.items, 0..) |m, i| {
        const distance = if (m.list_index > mid) m.list_index - mid else mid - m.list_index;
        if (distance < best) {
            active = i;
            best = distance;
        }
    }
    const max_slots: usize = @max(3, 1 + @as(usize, @intFromFloat(@max(@as(f32, 0), (rail.h - 16) / 8.5))));
    const markers = try sampledMarkers(c.temp(), nav.markers.items, max_slots, active);
    const rail_id = b.id("chat.nav.rail");
    try c.region(rail_id, rail, true, .pointer);

    const rail_hovered = rail.contains(c.pointer) and c.layout.focus_trap == null;
    if (markers.len == 0) {
        const track = rect(rail.x + 2, rail.y + 8, 2, rail.h - 16);
        try c.box(track, 1, b.ui.theme.withAlpha(c.palette.text_subtle, if (rail_hovered) 0.36 else 0.2));
        const fraction: f32 = @floatCast(s.list.scroll_y / @max(1, s.list.maxScroll()));
        const ratio: f32 = @floatCast(s.list.viewport_h / @max(1, s.list.maxScroll() + s.list.viewport_h));
        const thumb_h = @max(10, track.h * std.math.clamp(ratio, 0.12, 1));
        try c.box(rect(track.x, track.y + (track.h - thumb_h) * fraction, 2, thumb_h), 1, if (nav.dragging) c.palette.accent else b.ui.theme.withAlpha(if (rail_hovered) c.palette.text else c.palette.text_muted, if (rail_hovered) 0.78 else 0.55));
    }
    for (c.events.items) |ev| {
        if (ev.input == .key and ev.input.key.mods.primary() and ev.input.key.mods.alt and markers.len > 0) {
            if (ev.input.key.code == .up or ev.input.key.code == .down) {
                const target_i: usize = if (ev.input.key.code == .up) (active -| 1) else @min(nav.markers.items.len - 1, active + 1);
                jumpTo(f, nav.markers.items[target_i]);
                continue;
            }
        }
        if (ev.target != rail_id) continue;
        if (ev.input == .key and markers.len > 0) {
            switch (ev.input.key.code) {
                .up => jumpTo(f, nav.markers.items[active -| 1]),
                .down => jumpTo(f, nav.markers.items[@min(nav.markers.items.len - 1, active + 1)]),
                .home => jumpTo(f, nav.markers.items[0]),
                .end => {
                    jumpTo(f, nav.markers.items[nav.markers.items.len - 1]);
                    s.list.following_bottom = true;
                },
                else => {},
            }
            continue;
        }
        if (ev.input == .up or ev.input == .blur) nav.dragging = false;
        if (ev.input != .down and ev.input != .move) continue;
        if (ev.input == .down) nav.dragging = true;
        const y = if (ev.input == .down) ev.input.down.y else ev.input.move.y;
        if (!nav.dragging and !ev.dragging) continue;
        const frac = std.math.clamp((y - rail.y - 8) / @max(1, rail.h - 16), 0, 1);
        if (ev.input == .move and nav.dragging) {
            // Direct scrub during drag instead of restarting 220ms tween per pixel.
            s.list.scrollTo(frac * s.list.maxScroll());
            s.list.following_bottom = frac >= 0.995;
            c.requestFrame();
        } else if (markers.len == 0) {
            s.list.scrollTo(frac * s.list.maxScroll());
            s.list.following_bottom = frac >= 0.995;
        } else {
            const chosen = markers[nearestMarkerIndex(rail, y, markers.len)];
            jumpTo(f, chosen);
            if (chosen.list_index + 1 >= s.list.itemCount()) s.list.following_bottom = true;
        }
    }
    nav.hovered = if ((rail_hovered or nav.dragging) and markers.len > 0) nearestMarkerIndex(rail, c.pointer.y, markers.len) else null;
    const active_idx = for (markers, 0..) |m, i| {
        if (m.list_index == nav.markers.items[active].list_index) break i;
    } else 0;

    const hovered = rail_hovered or nav.dragging;
    const narrow = rail.w == 18;
    const base_w: f32 = if (narrow) 4 else 4.5;
    const active_w: f32 = if (narrow) 11 else 14;
    const peak: f32 = if (hovered) (if (narrow) @as(f32, 15) else 19) else active_w;
    const fraction: f32 = @floatCast(s.list.scroll_y / @max(1, s.list.maxScroll()));
    const focus_y = if (hovered) c.pointer.y else if (s.list.maxScroll() > 24 and markers.len >= 2) rail.y + 8 + (rail.h - 16) * fraction else tickY(rail, active_idx, markers.len);
    for (markers, 0..) |m, i| {
        const ty = tickY(rail, i, markers.len);
        const focused = if (nav.hovered) |idx| idx == i else i == active_idx;
        const active_tick = i == active_idx;
        const sigma: f32 = if (hovered) 2 else 1.6;
        const d = (ty - focus_y) / (8.5 * sigma);
        var width = base_w + (peak - base_w) * @exp(-0.5 * d * d);
        if (focused) width = peak else if (active_tick and !hovered) width = active_w;
        if (m.kind.isPriority()) width = @max(width, base_w + 2);
        const height: f32 = if (focused) 1.9 else if (active_tick) 1.7 else if (m.kind.isPriority()) 1.5 else 1.25;
        const ink = if (hovered and !focused and !active_tick and !m.kind.isPriority()) b.ui.theme.withAlpha(c.palette.text_muted, if (c.palette.dark) 0.52 else 0.46) else m.kind.color(c.palette, active_tick or focused);
        try c.box(rect(rail.x + 2, ty - height / 2, width, height), height / 2, ink);
    }

    if (nav.hovered) |hi| {
        const m = markers[hi];
        const ty = tickY(rail, hi, markers.len);
        const pop_w: f32 = 248;
        const pop_h: f32 = if (m.preview.len > 0) 76 else 54;
        const pop_y = std.math.clamp(ty - pop_h / 2, timeline_rect.y + 8, @max(timeline_rect.y + 8, timeline_rect.bottom() - pop_h - 8));
        const pop = rect(@min(rail.right() + 8, timeline_rect.right() - pop_w), pop_y, pop_w, pop_h);
        try c.pushOverlay(null, false);
        defer c.popOverlay();
        try b.ui.glass.paintOverlayGlass(c, pop, 12, .popover);
        const chronological = for (nav.markers.items, 0..) |original, i| {
            if (original.segment_key == m.segment_key) break i;
        } else hi;
        const pos_lbl = try std.fmt.allocPrint(c.temp(), "{d} / {d}", .{ chronological + 1, nav.markers.items.len });
        const pos_w = try b.textWidth(c, pos_lbl, 10.5, .medium) + 4;
        const dot_col = m.kind.color(c.palette, true);
        try c.box(rect(pop.x + 11, pop.y + 13, 6, 6), 3, dot_col);
        try c.labelWeight(rect(pop.x + 22, pop.y + 7, pop.w - 34 - pos_w, 18), m.kind.label(f.s), 11, .medium, if (m.kind.isPriority()) dot_col else c.palette.text_muted, false);
        try c.labelStyled(rect(pop.right() - pos_w - 10, pop.y + 7, pos_w, 18), pos_lbl, .{ .px = 10.5, .align_x = .right, .color = c.palette.text_subtle });
        try c.labelWeight(rect(pop.x + 11, pop.y + 27, pop.w - 22, 20), m.title, 12.5, .medium, c.palette.text, false);
        if (m.preview.len > 0) {
            try c.label(rect(pop.x + 11, pop.y + 48, pop.w - 22, 20), m.preview, 11.5, c.palette.text_muted, false);
        }
    }
}

test "navigator left rail, sparse thresholds and slot pitch" {
    try std.testing.expect(railRect(rect(0, 0, 259, 300), 0, 4, 200) == null);
    try std.testing.expect(railRect(rect(0, 0, 840, 300), 0, 0, 120) == null);
    try std.testing.expectEqual(@as(f32, 24), railRect(rect(0, 0, 840, 300), 0, 0, 121).?.w);
    try std.testing.expectEqual(@as(f32, 4), railRect(rect(0, 0, 839, 300), 0, 1, 61).?.x);
    try std.testing.expectEqual(@as(f32, 33), railRect(rect(0, 0, 840, 300), 0, 3, 0).?.h);
}
