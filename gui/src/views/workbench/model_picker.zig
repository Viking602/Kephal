const std = @import("std");
const b = @import("mod.zig");
const models = @import("model_catalog.zig");
const composer = @import("composer.zig");
const w = b.w;
const rect = b.rect;
const placement = @import("kit_popover");
const effort = b.ui.effort_slider;
const Str = []const u8;

const Item = union(enum) {
    header: struct { group: *const models.Group, count: usize },
    model: struct { row: models.Row, group_name: Str = "", show_provider: bool = false },
    custom: b.Model,
};

pub const State = struct {
    filter: u64 = b.id("rail.all"),
    model_only: bool = false,
    recent: [12]u64 = undefined,
    recent_len: usize = 0,
    rail: b.core.virtual_list.VirtualList,
    row_effort: ?u64 = null,
    config_model: ?u64 = null,
    config_effort: ?u64 = null,
    card_scroll: b.core.virtual_list.VirtualList,
    reveal_selected: bool = false,
    // Catalog entries and row geometry belong to this paint only.
    catalog: ?models.Catalog = null,
    items: []const Item = &.{},
    effort_anchor: ?b.R = null,
    hovered_row_key: ?u64 = null,
    focused_index: ?usize = null,

    pub fn init(a: std.mem.Allocator) State {
        var rail = b.core.virtual_list.VirtualList.init(a);
        rail.setEstimatedHeight(36);
        return .{ .rail = rail, .card_scroll = .init(a) };
    }

    pub fn remember(s: *State, key: u64) void {
        const index = std.mem.indexOfScalar(u64, s.recent[0..s.recent_len], key) orelse @min(s.recent_len, s.recent.len - 1);
        @memmove(s.recent[1..][0..index], s.recent[0..index]);
        s.recent[0] = key;
        s.recent_len = @max(index + 1, s.recent_len);
    }
};

fn groupBadge(c: *b.C, group: *const models.Group, mark: b.R, selected: bool) !void {
    if (!group.custom) return c.agentTile(group.provider_id, mark, selected);
    const p = &c.palette;
    try c.border(mark, 7, if (selected) p.accent_surface else p.surface, if (selected) b.ui.theme.withAlpha(p.accent, 0.30) else p.border, 1);
    try c.runtimeBrand(group.provider_id, mark.inset(.all(mark.w * 0.22)), null);
}

fn filterButton(f: *b.Frame, key: u64, r: b.R, icon: ?w.IconId, label: []const u8, group: ?*const models.Group) !void {
    const c = f.c;
    const s = &f.s.compose;
    const v = try c.control(key, r, true);
    if (v.clicked) {
        s.picker.filter = key;
        s.picker.row_effort = null;
        s.model_list.scrollTo(0);
        c.requestFrame();
    }
    const selected = s.picker.filter == key;
    const ht = try c.tweenInteractive(w.childId(key, 777), if (!selected and v.hovered) 1.0 else 0.0, 0.14, .softEase);
    if (!selected and ht > 0.005) try b.ui.glass.paintGlassRowHighlight(c, r, 8, 0, ht);
    if (v.focused and c.focus_visible) try c.border(r, 8, @splat(0), c.palette.focus, 1);
    const side: f32 = if (group != null) 19 else if (icon == .star_filled) 14 else if (icon != null) 15 else 11;
    const mark = rect(r.x + (r.w - side) / 2, r.y + (r.h - side) / 2, side, side);
    if (group) |g| {
        try groupBadge(c, g, mark, selected);
    } else if (icon) |glyph| {
        const active_ink = if (glyph == .star_filled) c.palette.warning else b.ui.glass.buttonInk(c.palette, .subtle, false);
        try c.icon(glyph, mark, if (selected) active_ink else c.palette.icon_muted);
    } else {
        // Four 4.5x4.5 filled squares (2px gap = 11x11) matching the Go/MyGo All-models rail icon.
        const ink = if (selected) c.palette.accent else c.palette.icon_muted;
        for (0..4) |i| try c.box(rect(mark.x + 6.5 * b.num(i % 2), mark.y + 6.5 * b.num(i / 2), 4.5, 4.5), 1.2, ink);
    }
    if (v.hovered) {
        const elapsed = c.now - c.hover_since;
        if (elapsed >= 0.5) try w.tooltip(c, r, label) else c.scheduleWake(0.5 - elapsed);
    }
}

fn providerIcon(c: *b.C, index: usize, r: b.R) !void {
    const f = b.Frame.get(c);
    const g = &f.s.compose.picker.catalog.?.groups.items[index];
    try filterButton(f, g.key, rect(r.x + 5, r.y + 2, 32, 32), null, g.name, g);
}

fn providerRail(f: *b.Frame, r: b.R) !void {
    const c = f.c;
    const s = &f.s.compose;
    // Subtle left rail tint + crisp hairline divider matching the Go/MyGo popover chrome.
    try c.box(rect(r.x + 1, r.y + 1, @max(0, r.w - 2), @max(0, r.h - 2)), 13, b.ui.theme.surfaceFor(c.palette, .inset));
    try c.divider(rect(r.right() - 1, r.y + 1, 1, @max(0, r.h - 2)));
    const labels = [_][]const u8{ f.s.tr("All models", "全部模型"), f.s.tr("Recent", "最近使用"), f.s.tr("Favorites", "收藏") };
    const keys = [_]u64{ b.id("rail.all"), b.id("rail.recent"), b.id("rail.favorites") };
    const icons = [_]?w.IconId{ null, .history, .star_filled };
    const step = @min(36, @max(24, (r.h - 54) / 5));
    const btn_h = @min(32, step - 4);
    const footer_y = r.bottom() - 38;
    const add = rect(r.x + 7, footer_y + 5, 28, 28);
    const rail_first_item = c.scene.items.items.len;
    const orig_filter = s.picker.filter;
    var static_rects: [3]b.R = undefined;
    for (labels, keys, icons, 0..) |label, key, icon, i| {
        static_rects[i] = rect(r.x + 5, r.y + 6 + step * b.num(i), 32, btn_h);
        try filterButton(f, key, static_rects[i], icon, label, null);
    }
    const line = static_rects[2].bottom() + 4;
    if (s.picker.catalog.?.groups.items.len > 0) {
        try c.divider(rect(r.x + 10, line, 22, 1));
    }
    const list_r = rect(r.x, line + 4, r.w - 1, @max(0, footer_y - (line + 4)));
    try w.virtualListView(c, b.id("rail.list"), list_r, &s.picker.rail, s.picker.catalog.?.groups.items.len, providerIcon);

    const pill_clip = rect(r.x, r.y + 2, @max(0, r.w - 1), @max(0, footer_y - (r.y + 2)));
    var rail_items: std.ArrayList(w.liquid.ScrubItem) = .empty;
    var active_scrub_idx: ?usize = null;
    for (keys, static_rects, 0..) |key, sr, i| {
        try rail_items.append(c.temp(), .{
            .id = key,
            .key = key,
            .index = i,
            .doc_y = sr.y - pill_clip.y,
            .h = sr.h,
        });
        if (s.picker.filter == key) active_scrub_idx = i;
    }
    for (s.picker.catalog.?.groups.items, 0..) |g, idx| {
        const row_screen_y: f32 = list_r.y + @as(f32, @floatCast(s.picker.rail.rowOffset(idx) - s.picker.rail.scroll_y)) + 2;
        if (row_screen_y + 32 < list_r.y - 2 or row_screen_y > list_r.bottom() + 2) continue;
        const item_idx = 3 + idx;
        try rail_items.append(c.temp(), .{
            .id = g.key,
            .key = g.key,
            .index = item_idx,
            .doc_y = row_screen_y - pill_clip.y,
            .h = 32,
        });
        if (s.picker.filter == g.key) active_scrub_idx = item_idx;
    }
    const rail_scrub = try w.liquid.scrubList(c, b.id("model.rail.scrub"), rail_items.items, .{
        .viewport = pill_clip,
        .active_index = active_scrub_idx,
        .allow_edge_scroll = false,
        .pad_x = 32,
        .pad_y = 32,
    });
    if (rail_scrub.commit_index) |ci| {
        const chosen_key: ?u64 = if (ci < 3)
            keys[ci]
        else if (ci - 3 < s.picker.catalog.?.groups.items.len)
            s.picker.catalog.?.groups.items[ci - 3].key
        else
            null;
        if (chosen_key) |ck| {
            s.picker.filter = ck;
            s.picker.row_effort = null;
            s.model_list.scrollTo(0);
            c.requestFrame();
        }
    } else if (rail_scrub.consumed_click and s.picker.filter != orig_filter) {
        s.picker.filter = orig_filter;
    }

    // Paint the sliding liquid active pill behind all rail items (seamlessly gliding/scrubbing across the divider).
    var active_rel: ?b.R = null;
    for (keys, static_rects) |key, sr| {
        if (s.picker.filter == key) {
            active_rel = rect(sr.x - r.x, sr.y - r.y, sr.w, sr.h);
            break;
        }
    }
    if (active_rel == null) {
        for (s.picker.catalog.?.groups.items, 0..) |g, idx| {
            if (g.key == s.picker.filter) {
                const row_y: f32 = (list_r.y - r.y) + @as(f32, @floatCast(s.picker.rail.rowOffset(idx) - s.picker.rail.scroll_y)) + 2;
                active_rel = rect(5, row_y, 32, 32);
                break;
            }
        }
    }
    const rail_has_bud = rail_scrub.bud_amount > 0.01 and rail_scrub.bud_index != null and !rail_scrub.dragging;
    if (rail_scrub.dragging) {
        const drag_key: u64 = if (rail_scrub.preview_index) |pi| blk: {
            for (rail_items.items) |it| if (it.index == pi) break :blk it.key;
            break :blk s.picker.filter;
        } else s.picker.filter;
        const rel = rect(5, (pill_clip.y - r.y) + rail_scrub.drag_doc_y.?, 32, @max(10, rail_scrub.drag_h));
        var pill_motion = try w.liquid.travel(c, b.id("model.rail.pill"), drag_key, rel, .{
            .horizontal = false,
            .squeeze = 0.08,
            .held = true,
            .dragging = true,
            .list_pill = true,
        });
        pill_motion.rest_alpha = rail_scrub.rest_alpha;
        var pill = pill_motion.bounds;
        pill.x += r.x;
        pill.y += r.y;
        if (!pill.intersect(pill_clip).isEmpty()) {
            const before_pill = c.scene.items.items.len;
            try c.scene.pushClip(c.pixels(pill_clip), 0);
            defer c.scene.popClip() catch unreachable;
            try pill_motion.paint(c, pill, 8, 1);
            const slice = c.scene.items.items[rail_first_item..];
            std.mem.rotate(@TypeOf(slice[0]), slice, before_pill - rail_first_item);
            _ = c.refraction.markInk(c.scene, c.scene.items.items.len);
        }
    } else if (active_rel) |rel| {
        var pill_motion = try w.liquid.travel(c, b.id("model.rail.pill"), s.picker.filter, rel, .{
            .horizontal = false,
            .squeeze = 0.08,
            .keyboard = c.focus_visible,
            .held = rail_scrub.held,
            .dragging = false,
            .list_pill = true,
        });
        pill_motion.rest_alpha = rail_scrub.rest_alpha;
        if (rail_has_bud) {
            pill_motion.bud_bounds = rect(r.x + 5, pill_clip.y + rail_scrub.bud_doc_y, 32, rail_scrub.bud_h);
            pill_motion.bud_amount = rail_scrub.bud_amount;
        }
        var pill = pill_motion.bounds;
        pill.x += r.x;
        pill.y += r.y;
        if (!pill.intersect(pill_clip).isEmpty() or rail_has_bud) {
            const before_pill = c.scene.items.items.len;
            try c.scene.pushClip(c.pixels(pill_clip), 0);
            defer c.scene.popClip() catch unreachable;
            try pill_motion.paint(c, pill, 8, 1);
            const slice = c.scene.items.items[rail_first_item..];
            std.mem.rotate(@TypeOf(slice[0]), slice, before_pill - rail_first_item);
            _ = c.refraction.markInk(c.scene, c.scene.items.items.len);
        }
    }

    try c.divider(rect(r.x + 1, footer_y, @max(0, r.w - 2), 1));
    const dash_ink = if (c.palette.dark) b.ui.theme.rgba(255, 255, 255, 0.22) else b.ui.theme.rgba(34, 26, 82, 0.22);
    for (0..4) |i| {
        const offset = 5 + 5 * b.num(i);
        for ([_]f32{ add.y, add.bottom() - 1 }) |y| try c.box(rect(add.x + offset, y, 3, 1), 0.5, dash_ink);
        for ([_]f32{ add.x, add.right() - 1 }) |x| try c.box(rect(x, add.y + offset, 1, 3), 0.5, dash_ink);
    }
    if ((try w.iconButton(c, b.id("rail.add"), add, .plus, .{ .tooltip = f.s.tr("Add provider", "添加供应商"), .icon_size = 13 })).clicked) {
        s.picker_open = false;
        try f.emit(.{ .switch_studio_mode = .models });
    }
}

fn popupBounds(view: b.R, anchor: b.R, width: f32, height: f32, side: placement.Placement) b.R {
    const margin = @min(4, @min(view.w, view.h) / 2);
    const size = [2]f32{ @min(width, view.w - 2 * margin), @min(height, view.h - 2 * margin) };
    const x = if (side == .top_start) anchor.x + (anchor.w - size[0]) / 2 else anchor.x;
    const placed = placement.placePopover(
        .{ .x = x, .y = anchor.y, .w = anchor.w, .h = anchor.h },
        size,
        .{ .x = view.x, .y = view.y, .w = view.w, .h = view.h },
        side,
        margin,
    ).rect;
    return rect(placed.x, placed.y, placed.w, placed.h);
}

const PopupAnchor = struct { id: u64, bounds: b.R };

// A fresh press on the backdrop dismisses the popup. The input router keeps
// moves and releases targeted at the pressed slider beyond the card's bounds.
fn beginPopup(c: *b.C, id: u64, r: b.R, opener: b.R, focus: u64, anchors: []const PopupAnchor) !bool {
    const trap = b.keyId(id, "backdrop");
    for (c.events.items) |e| {
        if ((e.target == trap and (e.input == .down or e.input == .context)) or
            (c.layout.focus_trap == trap and e.input == .key and e.input.key.code == .escape)) return false;
    }
    try c.pushOverlay(trap, false);
    errdefer c.popOverlay();
    if (c.layout.focus_trap != trap) c.layer.initial_focus = focus;
    // The overlay owns its scene. Its pose is applied to all paint and clips
    // during composition, while controls keep their final hit rectangles.
    const anim = try c.memory(b.keyId(id, "enter"));
    const snap = c.paused() or c.instant_transition or c.serial <= 1;
    if (anim.tween == null) {
        anim.tween = .init(0, 1, 0.20, .softEase);
    } else _ = anim.tween.?.step(c.dt);
    if (snap) anim.tween.?.snap();
    const progress: f32 = @floatCast(anim.tween.?.value);
    if (anim.tween.?.active) c.animate();
    c.layer.opacity = progress;
    if (!c.scheduler.reduce_motion) {
        const upward = r.y + r.h / 2 < opener.y + opener.h / 2;
        c.layer.scale_x = 0.95 + 0.05 * progress;
        c.layer.scale_y = c.layer.scale_x;
        c.layer.pivot_x = if (opener.x + opener.w / 2 > r.x + r.w / 2) r.right() else r.x;
        c.layer.pivot_y = if (upward) r.bottom() else r.y;
        c.layer.offset_y = (1 - progress) * (if (upward) @as(f32, 6) else -6);
    }
    try c.region(trap, c.viewport, false, .default);
    for (anchors) |anchor| try c.region(anchor.id, anchor.bounds, false, .pointer);
    try c.region(id, r, false, .default);
    try w.paintOverlayGlass(c, r, 14, .popover);
    return true;
}

test "picker popup starts at the opener corner on every open and respects motion preferences" {
    const t = std.testing;
    const c = try b.C.init(t.allocator, null);
    defer c.deinit();
    const popup = rect(12, 12, 100, 60);
    const anchor = rect(100, 80, 20, 12);
    const open = [_]bool{ true, false, true, true, true, false, true };
    for (open, 0..) |visible, i| {
        try c.beginFrame(200, 120, 1, @as(f64, @floatFromInt(i)) * 0.04);
        c.instant_transition = i == 4;
        c.scheduler.reduce_motion = i == 6;
        if (visible) {
            try t.expect(try beginPopup(c, 10, popup, anchor, 11, &.{}));
            switch (i) {
                0, 4 => try t.expectEqual(@as(f32, 1), c.layer.opacity),
                2 => {
                    try t.expectEqual(@as(f32, 0), c.layer.opacity);
                    try t.expectEqual(@as(f32, 0.95), c.layer.scale_x);
                    try t.expectEqual(@as(f32, 6), c.layer.offset_y);
                    try t.expectEqual(popup.right(), c.layer.pivot_x);
                    try t.expectEqual(popup.bottom(), c.layer.pivot_y);
                },
                3 => try t.expect(c.layer.opacity > 0 and c.layer.opacity < 1),
                6 => {
                    try t.expect(!c.needsFrame() and c.next_wake_at == 0);
                    try t.expectEqual(@as(f32, 1), c.layer.opacity);
                    try t.expectEqual(@as(f32, 1), c.layer.scale_x);
                    try t.expectEqual(@as(f32, 0), c.layer.offset_y);
                },
                else => unreachable,
            }
            c.popOverlay();
        }
        _ = try c.finishFrame(false);
    }
}

pub const Steps = struct {
    levels: []const Str,
    labels: []const Str,

    pub fn init(f: *b.Frame, row: models.Row, automatic: bool) !Steps {
        const a = f.c.temp();
        var levels: std.ArrayList(Str) = .empty;
        try levels.ensureTotalCapacity(a, row.levels.len + @intFromBool(automatic));
        if (automatic) levels.appendAssumeCapacity("");
        for (row.levels) |level| {
            if (models.isDefault(level)) continue;
            for (levels.items) |other| {
                if (b.same(other, level)) break;
            } else levels.appendAssumeCapacity(level);
        }
        const labels = try a.alloc(Str, levels.items.len);
        for (levels.items, labels) |level, *label| label.* = models.effortLabel(f.s, level);
        return .{ .levels = levels.items, .labels = labels };
    }

    pub fn index(steps: Steps, level: Str) ?usize {
        for (steps.levels, 0..) |item, i| if (b.same(item, level)) return i;
        return null;
    }
};

pub fn effortMenu(f: *b.Frame, row: models.Row, anchor: b.R) !void {
    const c = f.c;
    const s = &f.s.compose;
    const key = b.id("effort.menu");
    const steps = try Steps.init(f, row, true);
    const descriptions = try c.temp().alloc(Str, steps.levels.len);
    for (steps.levels, descriptions) |level, *desc| desc.* = models.effortDescription(f.s, level);
    const builtin = row.builtinEffort();
    if (builtin.len > 0) descriptions[0] = try std.fmt.allocPrint(c.temp(), "{s} ({s})", .{ descriptions[0], models.effortLabel(f.s, builtin) });
    const inner_width = @min(296, c.viewport.w - 8) - 24;
    var desc_h: f32 = 16;
    for (descriptions) |desc| desc_h = @max(desc_h, try descriptionHeight(c, desc, inner_width));
    const popup = popupBounds(c.viewport, anchor, 296, 24 + effort.effortControlHeight(true) + effort.modeHeight(steps.levels) + desc_h - 16, .top_start);
    if (!try beginPopup(c, b.keyId(key, "popover"), popup, anchor, key, &.{
        .{ .id = b.id("model.open"), .bounds = s.model_rect },
        .{ .id = b.id("composer.effort"), .bounds = anchor },
    })) {
        s.effort_open = false;
        return;
    }
    defer c.popOverlay();
    const result = try effort.effortSliderControl(c, key, popup.inset(.all(12)), .{
        .title = f.s.tr("Thinking level", "思考深度"),
        .mode_label = f.s.tr("Persistent mode", "持续模式"),
        .levels = steps.levels,
        .labels = steps.labels,
        .descriptions = descriptions,
        .current_index = steps.index(composer.composerEffort(f, row)) orelse 0,
        .runtime = row.choice.runtime,
    });
    if (result.changed) try composer.chooseEffort(f, steps.levels[result.index]);
}

fn descriptionHeight(c: *b.C, desc: Str, width: f32) !f32 {
    const metrics = try c.text.measure(desc, .{ .px = 11 * c.scale }, @max(1, width) * c.scale);
    return @max(16, @ceil(metrics.height / c.scale));
}

const AgentChip = struct { row: models.Row, bounds: b.R, hit: w.Interaction = .{} };

const agent_tray_top: f32 = 57;
const agent_tray_pad: f32 = 3;
const agent_tile_h: f32 = 26;
const agent_col_gap: f32 = 4;
const agent_row_gap: f32 = 4;
const agent_max_visible_rows: f32 = 3.35;

const ConfigCard = struct {
    f: *b.Frame,
    key: u64,
    row: models.Row,
    provider: Str,
    chips: []AgentChip,
    tray_h: f32,
    content_h: f32,
    agents_bottom: f32,
    desc_h: f32,
    open: bool = true,

    fn paint(c: *b.C, _: usize, r: b.R) !void {
        const card: *ConfigCard = @ptrCast(@alignCast(c.user_data.?));
        const f = card.f;
        const config = &f.s.compose.picker;
        const p = c.palette;
        const inner = r.inset(.symmetric(11, 10));
        const tray = rect(inner.x, inner.y + agent_tray_top, inner.w, card.tray_h);
        const tray_clip = tray.inset(.all(1));
        const max_scroll = @max(0, card.content_h - card.tray_h);
        const scrollable = max_scroll > 0.5;
        const scroll_key = b.keyId(card.key, "agents.scroll");
        var scroll_y: f32 = 0;

        const prev_wheel = c.layer.wheel;
        if (scrollable) {
            c.layer.wheel = scroll_key;
            try c.region(scroll_key, tray, false, .default);
            const mem = try c.memory(scroll_key);
            if (!mem.flag) {
                mem.flag = true;
                for (card.chips) |chip| {
                    if (b.same(chip.row.choice.runtime, card.row.choice.runtime)) {
                        if (chip.bounds.bottom() + agent_tray_pad > card.tray_h) {
                            mem.scroll_x = chip.bounds.bottom() + agent_tray_pad - card.tray_h;
                        }
                        break;
                    }
                }
            }
            const sres = try c.smoothScroll(scroll_key, &mem.scroll_x, max_scroll, .{});
            scroll_y = sres.snapped;
        }
        var agent_choice: ?w.liquid.Group = null;
        var active_chip_idx: usize = 0;
        for (card.chips, 0..) |chip, ci| {
            if (b.same(chip.row.choice.runtime, card.row.choice.runtime)) {
                active_chip_idx = ci;
                break;
            }
        }
        {
            const prev_clip = c.layer.clip;
            c.layer.clip = prev_clip.intersect(tray_clip);
            defer c.layer.clip = prev_clip;
            if (card.chips.len > 1) {
                const chip_tiles = try c.temp().alloc(b.R, card.chips.len);
                const chip_ids = try c.temp().alloc(u64, card.chips.len);
                const chip_hits = try c.temp().alloc(w.Interaction, card.chips.len);
                for (card.chips, 0..) |chip, ci| {
                    chip_tiles[ci] = rect(tray.x + chip.bounds.x, tray.y + chip.bounds.y - scroll_y, chip.bounds.w, chip.bounds.h);
                    chip_ids[ci] = b.keyId(card.key, chip.row.choice.runtime);
                }
                const ch = try w.liquid.choose(c, b.keyId(card.key, "agent.strip"), chip_tiles, active_chip_idx, .{
                    .bar = true,
                    .ids = chip_ids,
                    .hits = chip_hits,
                });
                for (card.chips, chip_hits) |*chip, h| chip.hit = h;
                agent_choice = ch;
                if (ch.activated and ch.changed) {
                    const picked = card.chips[ch.index];
                    if (card.row.matches(composer.selection(f))) try composer.selectRow(f, picked.row, null);
                    card.row = picked.row;
                    config.config_model = composer.modelKey(picked.row.choice);
                    config.config_effort = null;
                    if (scrollable) {
                        const mem = try c.memory(scroll_key);
                        if (picked.bounds.y - agent_tray_pad < mem.scroll_x) {
                            mem.scroll_x = @max(0, picked.bounds.y - agent_tray_pad);
                        } else if (picked.bounds.bottom() + agent_tray_pad > mem.scroll_x + card.tray_h) {
                            mem.scroll_x = std.math.clamp(picked.bounds.bottom() + agent_tray_pad - card.tray_h, 0, max_scroll);
                        }
                        scroll_y = mem.scroll_x;
                    }
                    c.requestFrame();
                }
            }
        }
        c.layer.wheel = prev_wheel;

        const active = card.row.matches(composer.selection(f));
        const rt = card.row.choice.runtime;

        try c.brandSlug(card.row.brandSlug(), rect(inner.x, inner.y + 3, 17, 17), null);
        const tx = inner.x + 24;
        const close = rect(inner.right() - 20, inner.y, 20, 20);
        try c.labelWeight(rect(tx, inner.y, close.x - tx - 5, 16), card.row.label, 12, b.weight(640), p.text, false);
        const provider = if (card.row.choice.provider.len == 0) models.runtimeName(rt) else card.provider;
        try c.label(rect(tx, inner.y + 15, close.x - tx - 5, 13), provider, 10, p.text_subtle, false);
        if ((try w.iconButton(c, b.keyId(card.key, "close"), close, .x, .{ .icon_size = 11 })).clicked) card.open = false;
        try c.divider(rect(inner.x, inner.y + 33, inner.w, 1));
        try c.labelWeight(rect(inner.x, inner.y + 39, inner.w, 15), f.s.tr("Execution agent", "执行智能体"), 10.5, .medium, p.text_subtle, false);
        if (card.chips.len > 1) {
            const count_lbl = try std.fmt.allocPrint(c.temp(), "{d} {s}", .{ card.chips.len, f.s.tr("agents", "个可用") });
            try c.labelStyled(rect(inner.x, inner.y + 39, inner.w, 15), count_lbl, .{ .px = 10, .weight = .medium, .align_x = .right, .color = p.text_subtle });
        }

        const tray_bg = if (p.dark) b.ui.theme.rgba(255, 255, 255, 0.035) else b.ui.theme.withAlpha(p.surface, 0.72);
        try c.border(tray, 9, tray_bg, p.border_subtle, 1);

        {
            try c.scene.pushClip(c.pixels(tray_clip), 8 * c.scale);
            defer c.scene.popClip() catch unreachable;

            const agent_lens: ?w.liquid.Pose = if (agent_choice) |ch| blk: {
                var l = ch.lens;
                l.track_bounds = null;
                break :blk l;
            } else null;
            const cur_idx = if (agent_choice) |ch| ch.index else active_chip_idx;
            for (card.chips, 0..) |chip, ci| {
                const tile = rect(tray.x + chip.bounds.x, tray.y + chip.bounds.y - scroll_y, chip.bounds.w, chip.bounds.h);
                if (ci == cur_idx) {
                    if (agent_lens == null and !tile.intersect(tray_clip).isEmpty()) {
                        try b.ui.glass.paintTabRestPill(c, tile, 7, 1);
                    }
                } else if (chip.hit.hovered and c.pressed == null and !tile.intersect(tray_clip).isEmpty()) {
                    try b.ui.glass.paintGlassRowHighlight(c, tile, 7, 0, 1);
                }
            }
            if (agent_lens) |l| {
                if (!l.bounds.intersect(tray_clip).isEmpty()) try l.paintRest(c, l.bounds, 7, 1);
            }
            for (card.chips, 0..) |chip, ci| {
                const chip_rt = chip.row.choice.runtime;
                const cur = ci == cur_idx;
                const tile = rect(tray.x + chip.bounds.x, tray.y + chip.bounds.y - scroll_y, chip.bounds.w, chip.bounds.h);
                if (tile.intersect(tray_clip).isEmpty()) continue;
                const hit = chip.hit;
                if (hit.focused and c.focus_visible) try c.border(tile, 7, @splat(0), p.focus, 1);
                try c.runtimeBrand(chip_rt, rect(tile.x + 6, tile.y + 7, 12, 12), null);
                const show_dot = cur and card.chips.len > 1;
                const right_pad: f32 = if (show_dot) 13 else 6;
                try c.labelWeight(
                    rect(tile.x + 22, tile.y, @max(0, tile.w - 22 - right_pad), tile.h),
                    agentLabel(chip_rt, card.chips.len),
                    10.5,
                    if (cur) .semibold else .medium,
                    if (cur or hit.hovered) p.text else p.text_muted,
                    false,
                );
                if (show_dot) {
                    const dot = b.ui.theme.hex(b.rich.ai_logo.agentSpec(chip_rt, p.dark).accent);
                    try c.box(rect(tile.right() - 10, tile.y + 10.5, 5, 5), 2.5, dot);
                }
            }
            if (agent_lens) |l| {
                if (!l.bounds.intersect(tray_clip).isEmpty()) try l.paintTravelOverlay(c, l.bounds, 7, 1);
            }
        }

        if (scrollable) {
            const track_top = tray.y + 5;
            const track_h = @max(12, tray.h - 10);
            const thumb_h = @max(16, track_h * (card.tray_h / card.content_h));
            const thumb_y = track_top + (track_h - thumb_h) * (scroll_y / max_scroll);
            try c.box(rect(tray.right() - 5, thumb_y, 3, thumb_h), 1.5, b.ui.theme.withAlpha(p.text_subtle, 0.42));
        }

        const steps = try Steps.init(f, card.row, false);
        var index = steps.index(try composer.rowEffort(f, card.row)) orelse 0;
        if (!active) if (config.config_effort) |selected| {
            for (steps.levels, 0..) |level, i| if (b.keyId(card.key, level) == selected) {
                index = i;
                break;
            };
        };
        const y = inner.y + card.agents_bottom + 8;
        var level: Str = "";
        var line_y: f32 = y;
        if (card.row.orchestrator != null) {
            const orch_r = rect(inner.x, y, inner.w, 42);
            try c.border(orch_r, 8, b.ui.glass.glassControlBg(p, false), b.ui.glass.glassCardBorder(p), 1);
            try c.icon(.layers, rect(orch_r.x + 10, orch_r.y + 13, 15, 15), p.accent);
            try c.labelWeight(rect(orch_r.x + 31, orch_r.y + 5, orch_r.w - 40, 16), f.s.tr("Orchestrator Dual-Model", "编排器双模型配置"), 11.5, .semibold, p.text, false);
            try c.label(rect(orch_r.x + 31, orch_r.y + 21, orch_r.w - 40, 15), f.s.tr("Configure Planner & Executor from the capsule bar.", "请在输入框胶囊右侧配置 Planner 与 Executor 模型。"), 10.5, p.text_subtle, false);
            line_y = orch_r.bottom() + 8;
        } else {
            const slider = rect(inner.x, y + 19, inner.w, effort.flowCapsuleHeight(false) + effort.modeHeight(steps.levels));
            const result = try effort.flowCapsuleSlider(c, card.key, slider, .{
                .levels = steps.levels,
                .labels = steps.labels,
                .runtime = rt,
                .current_index = index,
                .default_index = steps.index(card.row.builtinEffort()),
                .default_label = f.s.tr("Effort default", "默认深度"),
                .mode_label = f.s.tr("Persistent mode", "持续模式"),
            });
            level = if (steps.levels.len == 0) "" else steps.levels[result.index];
            if (result.changed) {
                config.config_effort = b.keyId(card.key, level);
                if (active) try composer.chooseEffort(f, level);
            }
            try c.labelWeight(rect(inner.x, y, inner.w, 16), f.s.tr("Thinking level", "思考深度"), 10.5, .medium, p.text_subtle, false);
            const level_ink = if (b.same(level, "persistent")) effort.persistentInk(p) else effort.flowLevelInk(p, b.same(level, "ultra"));
            try c.labelStyled(rect(inner.x, y, inner.w, 16), models.effortLabel(f.s, level), .{ .px = 11, .weight = .medium, .align_x = .right, .color = level_ink });
            const desc = rect(inner.x, slider.bottom() + 2, inner.w, card.desc_h);
            try effort.drawEffortDescription(c, desc, models.effortDescription(f.s, level));
            line_y = desc.bottom() + 6;
        }
        try c.divider(rect(inner.x, line_y, inner.w, 1));
        const name = if (active) f.s.tr("Done", "完成") else f.s.tr("Use this config", "使用此配置");
        const name_w = try b.textWidth(c, name, 11.5, .medium);
        const width = @min(inner.w, name_w + @as(f32, if (active) 24 else 40));
        const btn = rect(inner.right() - width, line_y + 7, width, 28);
        const btn_id = b.keyId(card.key, if (active) "done" else "apply");
        const hit = try c.control(btn_id, btn, true);
        if (active) {
            const dot = b.ui.theme.hex(b.rich.ai_logo.agentSpec(rt, p.dark).accent);
            try c.box(rect(inner.x, btn.y + (btn.h - 6) * 0.5, 6, 6), 3, dot);
            try c.labelWeight(rect(inner.x + 12, btn.y, btn.x - inner.x - 18, btn.h), f.s.tr("Active now", "当前生效"), 10.5, .medium, p.text_subtle, false);
        }
        {
            const press = try w.ButtonPress.begin(c, btn_id, hit);
            defer press.apply(c, btn);
            press.trackPointer(c, btn);
            try b.ui.glass.paintLiquidButtonEx(
                c,
                btn,
                btn.h * 0.5,
                if (active) .glass else .accent,
                hit.hovered,
                hit.pressed,
                hit.focused,
                false,
                press.hover,
                press.lean(c, btn),
                std.math.clamp(press.amount, 0, 1),
                press.light,
            );
            const ink = b.ui.glass.buttonInk(p, if (active) .glass else .accent, false);
            if (active) {
                try c.labelWeight(btn.inset(.symmetric(10, 0)), name, 11.5, .medium, ink, true);
            } else {
                const icon_s: f32 = 12;
                const gap: f32 = 5;
                const avail = @max(0, btn.w - 20 - icon_s - gap);
                const tw = @min(avail, name_w);
                const content_w = icon_s + gap + tw;
                const start_x = btn.x + (btn.w - content_w) * 0.5;
                try c.icon(.check, rect(start_x, btn.y + (btn.h - icon_s) * 0.5, icon_s, icon_s), ink);
                try c.labelWeight(rect(start_x + icon_s + gap, btn.y, @min(avail + 1, tw + 1), btn.h), name, 11.5, .medium, ink, false);
            }
        }
        if (hit.clicked) {
            if (!active) {
                try composer.selectRow(f, card.row, if (steps.levels.len > 0) level else null);
                f.s.compose.picker_open = false;
            }
            card.open = false;
        }
    }
};

fn agentLabel(rt: Str, count: usize) Str {
    if (count <= 2) return models.runtimeName(rt);
    inline for (.{
        .{ "codex", "Codex" },
        .{ "agy", "AGY" },
        .{ "claude", "Claude Code" },
        .{ "dim", "DimAgent" },
        .{ "pi", "Pi" },
        .{ "opencode", "OpenCode" },
    }) |pair| {
        if (b.same(rt, pair[0])) return pair[1];
    }
    return models.runtimeName(rt);
}

fn runtimeOrderIndex(rt: Str) usize {
    for (models.runtime_order, 0..) |id, i| if (b.same(id, rt)) return i;
    return models.runtime_order.len;
}

fn agentChipLess(_: void, a: AgentChip, rhs: AgentChip) bool {
    const ia = runtimeOrderIndex(a.row.choice.runtime);
    const ib = runtimeOrderIndex(rhs.row.choice.runtime);
    if (ia != ib) return ia < ib;
    return std.ascii.lessThanIgnoreCase(a.row.choice.runtime, rhs.row.choice.runtime);
}

fn renderQuickConfig(
    f: *b.Frame,
    opener: models.Row,
    anchor: b.R,
    base_w: f32,
    side: placement.Placement,
    key: u64,
    anchors: []const PopupAnchor,
) !bool {
    const c = f.c;
    const s = &f.s.compose.picker;
    const width = @min(base_w, @max(0, c.viewport.w - 8));
    var chips: std.ArrayList(AgentChip) = .empty;
    var provider = if (opener.choice.provider.len > 0) models.providerDisplayName(f, opener.choice.provider) else models.runtimeName(opener.choice.runtime);
    var row = opener;
    for (s.catalog.?.groups.items) |g| for (g.rows.items) |candidate| {
        if (!opener.sameDeployment(candidate)) continue;
        const mkey = composer.modelKey(candidate.choice);
        if (s.config_model == mkey) row = candidate;
        if (composer.modelKey(opener.choice) == mkey) {
            provider = if (opener.choice.provider.len > 0) models.providerDisplayName(f, opener.choice.provider) else g.name;
        }
        for (chips.items) |chip| {
            if (b.same(chip.row.choice.runtime, candidate.choice.runtime)) break;
        } else try chips.append(c.temp(), .{ .row = if (b.same(opener.choice.runtime, candidate.choice.runtime)) opener else candidate, .bounds = .{} });
    };
    if (chips.items.len == 0) {
        try chips.append(c.temp(), .{ .row = opener, .bounds = .{} });
    }
    std.mem.sort(AgentChip, chips.items, {}, agentChipLess);

    const inner_w = @max(0, width - 22);
    const cols: usize = if (chips.items.len <= 1) 1 else 2;
    const rows: usize = (chips.items.len + cols - 1) / cols;
    const content_h = agent_tray_pad * 2 + b.num(rows) * agent_tile_h + b.num(rows -| 1) * agent_row_gap;
    const max_tray_h = agent_tray_pad * 2 + agent_tile_h * agent_max_visible_rows + agent_row_gap * 3;
    const tray_h = if (rows <= 3) content_h else @min(content_h, max_tray_h);
    const scrollable = content_h > tray_h + 0.5;
    const scroll_reserve: f32 = if (scrollable) 7 else 0;
    const grid_w = @max(0, inner_w - agent_tray_pad * 2 - scroll_reserve);
    if (chips.items.len == 2) {
        const avail = @max(0, grid_w - agent_col_gap);
        const half = avail / 2;
        const w0_need = 22 + try b.textWidth(c, agentLabel(chips.items[0].row.choice.runtime, 2), 10.5, .medium) + 15;
        const w1_need = 22 + try b.textWidth(c, agentLabel(chips.items[1].row.choice.runtime, 2), 10.5, .medium) + 15;
        var w0 = half;
        var w1 = avail - w0;
        if (w0_need > half or w1_need > half) {
            const total_need = w0_need + w1_need;
            if (total_need <= avail) {
                const slack = (avail - total_need) / 2;
                w0 = w0_need + slack;
                w1 = avail - w0;
            } else if (total_need > 0) {
                const min_w = avail * 0.35;
                w0 = std.math.clamp(avail * (w0_need / total_need), min_w, avail - min_w);
                w1 = avail - w0;
            }
        }
        chips.items[0].bounds = rect(agent_tray_pad, agent_tray_pad, w0, agent_tile_h);
        chips.items[1].bounds = rect(agent_tray_pad + w0 + agent_col_gap, agent_tray_pad, w1, agent_tile_h);
    } else {
        const cell_w = if (cols == 1) grid_w else @max(0, (grid_w - agent_col_gap) / 2);
        for (chips.items, 0..) |*chip, idx| {
            const col = idx % cols;
            const row_idx = idx / cols;
            chip.bounds = rect(
                agent_tray_pad + b.num(col) * (cell_w + agent_col_gap),
                agent_tray_pad + b.num(row_idx) * (agent_tile_h + agent_row_gap),
                cell_w,
                agent_tile_h,
            );
        }
    }
    const agents_bottom = agent_tray_top + tray_h;
    var desc_h = try descriptionHeight(c, models.effortDescription(f.s, ""), inner_w);
    for (row.levels) |level| desc_h = @max(desc_h, try descriptionHeight(c, models.effortDescription(f.s, level), inner_w));
    const height = 20 + agents_bottom + 8 + 19 + effort.flowCapsuleHeight(false) + effort.modeHeight(row.levels) + 8 + desc_h + 35;
    const popup = popupBounds(c.viewport, anchor, width, height, side);
    if (!try beginPopup(c, b.keyId(key, "popover"), popup, anchor, if (row.levels.len > 1) key else b.keyId(key, "close"), anchors)) {
        return false;
    }
    defer c.popOverlay();
    var card = ConfigCard{
        .f = f,
        .row = row,
        .key = key,
        .provider = provider,
        .chips = chips.items,
        .tray_h = tray_h,
        .content_h = content_h,
        .agents_bottom = agents_bottom,
        .desc_h = desc_h,
    };
    const prev = c.user_data;
    c.user_data = &card;
    defer c.user_data = prev;
    if (height > popup.h) {
        try s.card_scroll.setItemCount(1);
        s.card_scroll.updateItemHeight(0, height);
        try w.virtualListView(c, b.keyId(key, "scroll"), popup, &s.card_scroll, 1, ConfigCard.paint);
    } else try ConfigCard.paint(c, 0, popup);
    if (!card.open) {
        _ = c.state.remove(b.keyId(b.keyId(key, "popover"), "enter"));
        _ = c.state.remove(b.keyId(key, "agents.scroll"));
        _ = c.layer.parent.?.children.pop();
        c.requestFrame();
        return false;
    }
    return true;
}

fn quickConfig(f: *b.Frame, opener: models.Row, picker_rect: b.R, badge: b.R) !void {
    const c = f.c;
    const s = &f.s.compose.picker;
    const base_w: f32 = if (opener.orchestrator != null) 300 else 262;
    const width = @min(base_w, @max(0, c.viewport.w - 8));
    // Prefer opening to the left of the model picker when space allows (Go/MyGo layout).
    const side: placement.Placement = if (picker_rect.x - c.viewport.x >= width + 10) .left_start else .right_start;
    const anchor = rect(picker_rect.x, badge.y, picker_rect.w, badge.h);
    const key = w.childId(composer.modelKey(opener.choice), b.id("effort.menu"));
    const keep_open = try renderQuickConfig(f, opener, anchor, base_w, side, key, &.{
        .{ .id = w.childId(composer.modelKey(opener.choice), 1), .bounds = badge },
    });
    if (!keep_open) s.row_effort = null;
}

/// Quick Config Card opened directly from the right zone of the unified composer capsule.
pub fn quickConfigPopover(f: *b.Frame, catalog: models.Catalog, opener: models.Row, anchor: b.R) !void {
    const s = &f.s.compose;
    var visible = models.Catalog{ .a = f.c.temp() };
    for (catalog.groups.items) |group| {
        if (connectedGroup(f, group)) try visible.groups.append(visible.a, group);
    }
    if (s.picker.filter != b.id("rail.all") and s.picker.filter != b.id("rail.recent") and s.picker.filter != b.id("rail.favorites")) {
        for (visible.groups.items) |group| {
            if (group.key == s.picker.filter) break;
        } else s.picker.filter = b.id("rail.all");
    }
    s.picker.catalog = visible;
    defer s.picker.catalog = null;
    const key = b.id("effort.menu");
    const base_w: f32 = if (opener.orchestrator != null) 308 else 276;
    const keep_open = try renderQuickConfig(f, opener, anchor, base_w, .top_end, key, &.{
        .{ .id = b.id("model.open"), .bounds = s.model_rect },
        .{ .id = b.id("composer.effort"), .bounds = anchor },
    });
    if (!keep_open) s.effort_open = false;
}

fn countConcreteEfforts(row: models.Row) usize {
    var count: usize = 0;
    for (row.levels, 0..) |lvl, i| {
        if (models.isDefault(lvl)) continue;
        var dup = false;
        for (row.levels[0..i]) |prev| {
            if (b.same(prev, lvl)) {
                dup = true;
                break;
            }
        }
        if (!dup) count += 1;
    }
    return count;
}

fn countEligibleAgents(f: *b.Frame, row: models.Row) usize {
    const cat = f.s.compose.picker.catalog orelse return 1;
    var seen: std.ArrayList(Str) = .empty;
    for (cat.groups.items) |g| for (g.rows.items) |cand| {
        if (!row.sameDeployment(cand)) continue;
        var dup = false;
        for (seen.items) |rt| if (b.same(rt, cand.choice.runtime)) {
            dup = true;
            break;
        };
        if (!dup) seen.append(f.c.temp(), cand.choice.runtime) catch break;
    };
    return @max(@as(usize, 1), seen.items.len);
}

fn rowEffortBadge(f: *b.Frame, row: models.Row, model_only: bool) !struct { text: Str, ink: ?w.Color = null } {
    if (row.orchestrator != null) return .{ .text = f.s.tr("Dual", "双模") };
    if (model_only) return .{ .text = "" };
    const level = try composer.rowEffort(f, row);
    return .{
        .text = models.effortLabel(f.s, level),
        .ink = if (b.same(level, "persistent")) effort.persistentInk(f.c.palette) else null,
    };
}

fn rowSubtitle(f: *b.Frame, row: models.Row, group_name: Str, show_provider: bool) !Str {
    if (row.orchestrator != null) {
        const tag = f.s.tr("Planner · Executor", "规划 · 执行");
        if (show_provider and group_name.len > 0) return std.fmt.allocPrint(f.c.temp(), "{s} · {s}", .{ group_name, tag });
        return tag;
    }
    if (show_provider and group_name.len > 0) return group_name;
    return "";
}

/// Runs inside `virtualListViewWithBg` AFTER `scroll_y` has been updated for the current frame
/// and inside the list clip, eliminating 1-frame scroll lag, 2px dead-gap hover flicker, and
/// double-painted static/sliding hover collisions.
fn paintListHoverBg(c: *b.C, area: b.R) !void {
    const f = b.Frame.get(c);
    const s = &f.s.compose;
    const items = s.picker.items;
    var hover_target: ?b.R = null;
    const row_right_inset: f32 = 8;
    if (area.h > 0 and items.len > 0) {
        const win = s.model_list.visibleRange(area.h, 0);
        const scroll_y = s.model_list.scroll_y;
        const active_sel = composer.selection(f);
        const body_hit = rect(area.x, area.y, @max(0, area.w - row_right_inset), area.h);
        // When quick-config popover is open above the list, only accept pointer hit if hover isn't owned by that overlay.
        const quick_blocks = s.picker.row_effort != null and c.hovered != null and c.hovered != b.id("model.list") and blk: {
            for (win.first..win.last) |j| {
                if (items[j] == .model) {
                    const rk = composer.modelKey(items[j].model.row.choice);
                    if (c.hovered == rk or c.hovered == w.childId(rk, 0) or c.hovered == w.childId(rk, 1)) break :blk false;
                }
            }
            break :blk true;
        };
        const pointer_in_body = body_hit.contains(c.pointer) and c.pressed == null and !quick_blocks;

        var content_y = win.first_y;
        for (win.first..win.last) |i| {
            const hh = s.model_list.rowHeight(i);
            if (items[i] == .model) {
                const row = items[i].model.row;
                const key = composer.modelKey(row.choice);
                const row_top: f32 = area.y + @as(f32, @floatCast(content_y - scroll_y));
                const row_bot: f32 = row_top + @as(f32, @floatCast(hh));
                const pointer_hit = pointer_in_body and c.pointer.y >= row_top and c.pointer.y < row_bot;
                const control_hit = c.hovered == key or c.hovered == w.childId(key, 0) or c.hovered == w.childId(key, 1);
                if (pointer_hit or (!pointer_in_body and control_hit)) {
                    s.picker.hovered_row_key = key;
                    if (!row.matches(active_sel) and s.picker.row_effort != key) {
                        hover_target = rect(0, @floatCast(content_y), @max(0, area.w - row_right_inset), @max(0, @as(f32, @floatCast(hh)) - 2));
                    }
                    break;
                }
            }
            content_y += hh;
        }
        if (hover_target == null) if (s.picker.focused_index) |fi| if (fi < items.len and items[fi] != .header) {
            const fy = s.model_list.rowOffset(fi);
            const fh = s.model_list.rowHeight(fi);
            hover_target = rect(0, @floatCast(fy), @max(0, area.w - row_right_inset), @max(0, @as(f32, @floatCast(fh)) - 2));
            if (items[fi] == .model) s.picker.hovered_row_key = composer.modelKey(items[fi].model.row.choice);
        };
    }
    const hl = try c.slidingHighlight(b.id("model.list.hl"), hover_target, c.focus_visible);
    if (hl.alpha > 0.01 and !hl.r.isEmpty() and area.h > 0) {
        const hl_r = rect(area.x + hl.r.x, area.y + hl.r.y - @as(f32, @floatCast(s.model_list.scroll_y)), hl.r.w, hl.r.h);
        if (!hl_r.intersect(area).isEmpty()) {
            try b.ui.glass.paintGlassRowHighlight(c, hl_r, 8, 0, hl.alpha);
        }
    }
}

fn paintItem(c: *b.C, index: usize, r: b.R) !void {
    const f = b.Frame.get(c);
    const s = &f.s.compose;
    const row_r = r.inset(.{ .right = 8 });
    switch (s.picker.items[index]) {
        .header => |group| {
            const top: f32 = if (index == 0) 3 else 8;
            const mark = rect(row_r.x + 6, row_r.y + top, 15, 15);
            try groupBadge(c, group.group, mark, false);
            const count = try std.fmt.allocPrint(c.temp(), "· {d}", .{group.count});
            var digits = try c.text.layoutLines(c.temp(), count, .{ .px = 11 * c.scale, .tnum = true }, 0, .none, false);
            defer digits.deinit();
            const name_x = mark.right() + 6;
            const name_w = @min(try b.textWidth(c, group.group.name, 12, .medium), @max(0, row_r.right() - name_x - 12 - digits.metrics.width / c.scale));
            try c.labelWeight(rect(name_x, mark.y, name_w, 15), group.group.name, 12, .medium, c.palette.text_muted, false);
            try digits.emitGlyphs(c.scene, (name_x + name_w + 6) * c.scale, (mark.y + 7.5) * c.scale - digits.line_height / 2, c.palette.text_subtle);
        },
        .custom => |choice| {
            const row = row_r.inset(.symmetric(2, 4));
            const hit = try c.control(b.id("model.custom"), row, true);
            try b.ui.glass.paintLiquidButton(c, row, row.h / 2, .glass, hit.hovered, hit.pressed, hit.focused, false, 0, 0, .{});
            const button_ink = b.ui.glass.buttonInk(c.palette, .glass, false);
            try c.icon(.plus, rect(row.x + 9, row.y + (row.h - 13) / 2, 13, 13), button_ink);
            const label = try std.fmt.allocPrint(c.temp(), "{s}: {s}", .{ f.s.tr("Use custom model", "使用自定义模型"), choice.model });
            try c.labelWeight(rect(row.x + 28, row.y, @max(0, row.w - 37), row.h), label, 12, b.weight(560), button_ink, false);
            if (hit.clicked) {
                try composer.selectRow(f, .{ .choice = choice, .label = choice.model }, null);
                try s.search.setText("");
                s.picker_open = false;
            }
        },
        .model => |item| {
            const row = item.row;
            const key = composer.modelKey(row.choice);
            const selected = row.matches(composer.selection(f));
            const config_open = s.picker.row_effort == key;
            const read_only = f.thread.TaskID.len > 0;
            const is_orch = row.orchestrator != null;
            const concrete_efforts = countConcreteEfforts(row);
            const eligible_agents = countEligibleAgents(f, row);
            const can_config = !read_only and ((!s.picker.model_only and (concrete_efforts > 1 or is_orch)) or eligible_agents > 1);
            const badge = try rowEffortBadge(f, row, s.picker.model_only);
            const subtitle = try rowSubtitle(f, row, item.group_name, item.show_provider);
            const painted = try w.modelRow(c, key, row_r.inset(.{ .bottom = 2 }), .{
                .title = row.label,
                .subtitle = subtitle,
                .brand_slug = row.brandSlug(),
                .context_badge = "",
                .effort = badge.text,
                .effort_color = badge.ink,
                .effort_runtime = if (!s.picker.model_only and row.choice.runtime.len > 0) row.choice.runtime else null,
                .selected = selected,
                .favorited = s.favorites.contains(key),
                .config_open = config_open,
                .show_config_icon = can_config,
                .external_hover_bg = true,
                .force_hovered = s.picker.hovered_row_key == key,
            });
            if (read_only) return;
            if (painted.clicked) {
                try composer.selectRow(f, row, null);
                s.picker_open = false;
            }
            if (painted.star_clicked) {
                if (!s.favorites.remove(key)) try s.favorites.put(f.s.allocator, key, {});
                try f.emit(.{ .set_favorite_model = .{ .model = row.choice, .favorite = s.favorites.contains(key) } });
            }
            if (painted.effort_clicked and can_config) {
                s.picker.row_effort = if (s.picker.row_effort == key) null else key;
                s.picker.config_model = key;
                s.picker.config_effort = null;
                s.picker.card_scroll.scrollTo(0);
            }
            if (s.picker.row_effort == key) s.picker.effort_anchor = painted.effort_rect;
        },
    }
}

const officialAccount = models.officialAccount;

fn connectedGroup(f: *const b.Frame, group: models.Group) bool {
    if (group.rows.items.len == 0) return false;
    if (group.custom) {
        if (f.store.settings) |settings| for (settings.value.settings.model_providers orelse &.{}) |provider| {
            if (provider.enabled and b.same(group.provider_id, provider.id)) {
                return !b.p.providerOAuthExpired(provider, f.s.provider_oauth);
            }
        };
    } else if (b.same(group.provider_id, "opencode") and models.opencodeInstalled(f)) {
        if (f.store.settings) |settings| for (settings.value.settings.model_providers orelse &.{}) |provider| {
            if (provider.enabled and models.isOpenCodeGoProvider(provider) and !b.p.providerOAuthExpired(provider, f.s.provider_oauth)) return true;
        };
    }
    for (f.s.runtimes) |runtime| {
        const rid = models.runtimeID(runtime);
        if (!group.custom and !b.same(rid, group.provider_id)) continue;
        const is_opencode = b.same(rid, "opencode");
        if (!group.custom and is_opencode and !runtime.Available) continue;
        // Older discovery records provide a catalog without account metadata.
        // OpenCode exposes built-in free models whenever its CLI is installed, even without CLI OAuth login.
        if (!group.custom and !is_opencode and runtime.Account != null and (!runtime.Available or !officialAccount(rid, runtime.Account.?))) continue;
        for (runtime.Models orelse &.{}) |model| {
            if (model.id.len == 0) continue;
            if (!models.modelUsableForRuntime(f, runtime, model)) continue;
            if (if (group.custom) b.same(group.provider_id, model.custom_provider_id) else model.custom_provider_id.len == 0) return true;
        }
    }
    return false;
}

const dedupeKey = b.app.model_policy.dedupeKey;

fn emptyProviderAction(f: *b.Frame, key: u64, r: b.R, text: []const u8, open: bool) !bool {
    const c = f.c;
    const hit = try c.control(key, r, true);
    const p = c.palette;
    const press = try w.ButtonPress.begin(c, key, hit);
    defer press.apply(c, r);
    press.trackPointer(c, r);
    try b.ui.glass.paintLiquidButtonEx(
        c,
        r,
        r.h * 0.5,
        if (open) .accent_subtle else .glass,
        hit.hovered,
        hit.pressed,
        hit.focused,
        false,
        press.hover,
        press.lean(c, r),
        std.math.clamp(press.amount, 0, 1),
        press.light,
    );
    const ink = b.ui.glass.buttonInk(p, .glass, false);
    const weight: w.FontWeight = if (open) .medium else .regular;
    if (open) {
        try c.labelWeight(r.inset(.symmetric(10, 0)), text, 11.5, weight, ink, true);
    } else {
        const icon_s: f32 = 12;
        const gap: f32 = 5;
        const avail = @max(0, r.w - 20 - icon_s - gap);
        const tw = @min(avail, try b.textWidth(c, text, 11.5, weight));
        const start_x = r.x + (r.w - (icon_s + gap + tw)) * 0.5;
        try c.icon(.refresh_cw, rect(start_x, r.y + (r.h - icon_s) * 0.5, icon_s, icon_s), p.text_muted);
        try c.labelWeight(rect(start_x + icon_s + gap, r.y, @min(avail + 1, tw + 1), r.h), text, 11.5, weight, ink, false);
    }
    return hit.clicked;
}

fn disconnected(f: *b.Frame, area: b.R) !void {
    const c = f.c;
    const p = c.palette;
    const inner = area.inset(.symmetric(14, 28));
    const center = area.x + area.w / 2;
    try c.icon(.key_round, rect(center - 10, inner.y, 20, 20), p.text_subtle);
    try c.labelWeight(rect(inner.x, inner.y + 30, inner.w, 18), f.s.tr("No connected model providers", "暂无已连接的模型供应商"), 13, .medium, p.text, true);
    const description = f.s.tr("Sign in to an official CLI account (Codex, Claude Code, AGY) or add any custom API provider to inspect and use models here.", "请先登录官方 CLI 账号（Codex / Claude Code / AGY），或添加任意自定义 API 供应商以在此管理与使用模型。");
    var lines = try c.text.layoutLines(c.temp(), description, .{ .px = 11.5 * c.scale }, @max(1, inner.w) * c.scale, .word, false);
    defer lines.deinit();
    var y = inner.y + 58;
    for (lines.lines.items) |line| {
        try c.label(rect(inner.x, y, inner.w, lines.line_height / c.scale), description[line.from..line.to], 11.5, p.text_subtle, true);
        y += lines.line_height / c.scale;
    }
    if (f.thread.TaskID.len != 0) return;
    const providers = f.s.tr("Model Providers", "模型与供应商");
    const detect = f.s.tr("Re-detect", "重新检测");
    const providers_w = 24 + try b.textWidth(c, providers, 11.5, .medium);
    const detect_w = 38 + try b.textWidth(c, detect, 11.5, .regular);
    const gap = w.ControlMetrics.glass_gap;
    const left = center - (providers_w + detect_w + gap) / 2;
    y += 10;
    if (try emptyProviderAction(f, b.id("model.providers"), rect(left, y, providers_w, 28), providers, true)) {
        f.s.compose.picker_open = false;
        try f.emit(.{ .switch_studio_mode = .models });
    }
    if (try emptyProviderAction(f, b.id("model.detect"), rect(left + providers_w + gap, y, detect_w, 28), detect, false)) {
        try f.emit(.{ .invoke_host_command = .{ .action = "refresh_runtimes" } });
    }
}

fn content(c: *b.C, r: b.R) !void {
    const f = b.Frame.get(c);
    const s = &f.s.compose;
    const p = &s.picker;
    if (!s.effort_rect.isEmpty()) try c.region(b.id("composer.effort"), s.effort_rect, false, .pointer);
    const read_only = f.thread.TaskID.len > 0;
    const show_rail = !read_only;
    if (show_rail) try providerRail(f, rect(r.x, r.y, 42, r.h));
    const filter = if (show_rail) p.filter else b.id("rail.all");
    const right_x = if (show_rail) r.x + 42 else r.x + 1;
    const right_w = @max(0, r.right() - right_x - 1);
    const search_id = b.id("model.search");
    if (c.layout.focus_trap == null) c.layer.initial_focus = search_id;
    const show_shortcut = !p.model_only and s.search.text().len == 0;
    const input = try b.searchField(c, search_id, rect(right_x + 9, r.y + 6, @max(0, right_w - 18), 30), &s.search, f.s.tr("Search model or provider", "搜索模型或供应商"), show_shortcut);
    if (input.changed) s.model_list.scrollTo(0);
    // Crisp 1px search-header bottom divider matching the Go/MyGo model picker.
    try c.divider(rect(right_x, r.y + 42, right_w, 1));
    const query = std.mem.trim(u8, s.search.text(), " \t\n\r");
    var items: std.ArrayList(Item) = .empty;
    const connected = p.catalog.?.groups.items.len > 0;
    var exact = false;
    var custom_runtime = composer.selection(f).runtime;
    const show_provider = query.len > 0 or filter == b.id("rail.recent") or filter == b.id("rail.favorites");
    for (p.catalog.?.groups.items) |*g| {
        const recent = query.len == 0 and filter == b.id("rail.recent");
        const fav = query.len == 0 and filter == b.id("rail.favorites");
        if (query.len == 0 and !recent and !fav and filter != b.id("rail.all") and filter != g.key) continue;
        if (filter == g.key and !g.custom) custom_runtime = g.provider_id;
        const header = items.items.len;
        try items.append(c.temp(), .{ .header = .{ .group = g, .count = 0 } });
        const by_provider = b.contains(g.name, query);
        const active_sel = composer.selection(f);
        var custom_seen: std.StringHashMapUnmanaged(usize) = .empty;
        for (g.rows.items) |row| {
            const key = composer.modelKey(row.choice);
            if (read_only and !b.same(row.choice.runtime, active_sel.runtime)) continue;
            if (recent and !row.matches(active_sel) and std.mem.indexOfScalar(u64, p.recent[0..p.recent_len], key) == null) continue;
            if (fav and !s.favorites.contains(key)) continue;
            const row_provider_name = if (row.choice.provider.len > 0) models.providerDisplayName(f, row.choice.provider) else g.name;
            var matches_id = std.ascii.eqlIgnoreCase(row.choice.model, query) or (row.resolved.len > 0 and std.ascii.eqlIgnoreCase(row.resolved, query));
            var matches_text = by_provider or b.contains(row.label, query) or b.contains(row.choice.model, query) or b.contains(row.resolved, query) or b.contains(row.choice.runtime, query) or b.contains(row.choice.provider, query) or b.contains(row_provider_name, query);
            for (row.aliases) |alias| {
                matches_id = matches_id or std.ascii.eqlIgnoreCase(alias, query);
                matches_text = matches_text or b.contains(alias, query);
            }
            if (!matches_text) continue;
            exact = exact or matches_id;
            // Deduplicate multi-agent custom provider (including OpenCode Go merged into OpenCode) & shared Codex OAuth
            // deployments in list display (keep active agent if matched). Built-in OpenCode free models never share across agents.
            const dedupe_row = g.custom or row.choice.provider.len > 0 or row.codex_oauth;
            var deduped = false;
            if (dedupe_row) {
                var existing_idx: ?usize = custom_seen.get(try dedupeKey(c.temp(), row.choice.provider, row.choice.model));
                if (existing_idx == null and row.resolved.len > 0) existing_idx = custom_seen.get(try dedupeKey(c.temp(), row.choice.provider, row.resolved));
                if (existing_idx == null) {
                    for (row.aliases) |alias| {
                        if (alias.len == 0) continue;
                        if (custom_seen.get(try dedupeKey(c.temp(), row.choice.provider, alias))) |idx| {
                            existing_idx = idx;
                            break;
                        }
                    }
                }
                if (existing_idx) |idx| {
                    const existing = &items.items[idx];
                    if (existing.* == .model and existing.model.row.sameDeployment(row)) {
                        if (row.matches(active_sel)) existing.model.row = row;
                        deduped = true;
                        if (row.choice.model.len > 0) try custom_seen.put(c.temp(), try dedupeKey(c.temp(), row.choice.provider, row.choice.model), idx);
                        if (row.resolved.len > 0) try custom_seen.put(c.temp(), try dedupeKey(c.temp(), row.choice.provider, row.resolved), idx);
                        for (row.aliases) |alias| if (alias.len > 0) try custom_seen.put(c.temp(), try dedupeKey(c.temp(), row.choice.provider, alias), idx);
                    }
                }
            }
            if (!deduped) {
                const idx = items.items.len;
                try items.append(c.temp(), .{ .model = .{
                    .row = row,
                    .group_name = row_provider_name,
                    .show_provider = show_provider or (!g.custom and row.choice.provider.len > 0),
                } });
                if (dedupe_row) {
                    if (row.choice.model.len > 0) try custom_seen.put(c.temp(), try dedupeKey(c.temp(), row.choice.provider, row.choice.model), idx);
                    if (row.resolved.len > 0) try custom_seen.put(c.temp(), try dedupeKey(c.temp(), row.choice.provider, row.resolved), idx);
                    for (row.aliases) |alias| if (alias.len > 0) try custom_seen.put(c.temp(), try dedupeKey(c.temp(), row.choice.provider, alias), idx);
                }
            }
        }
        const count = items.items.len - header - 1;
        if (count == 0 and (recent or fav or !by_provider)) {
            _ = items.pop();
        } else items.items[header].header.count = count;
    }
    if (!read_only and query.len > 0 and !exact) try items.append(c.temp(), .{ .custom = .{ .runtime = try c.temp().dupe(u8, custom_runtime), .model = try c.temp().dupe(u8, query) } });
    p.items = items.items;
    defer p.items = &.{};
    if (p.focused_index) |fi| {
        if (fi >= items.items.len or items.items[fi] == .header) p.focused_index = null;
    }
    const area = rect(right_x + 6, r.y + 46, @max(0, right_w - 8), @max(0, r.h - 52));
    try s.model_list.setItemCount(items.items.len);
    for (items.items, 0..) |item, i| s.model_list.updateItemHeight(i, switch (item) {
        .header => if (i == 0) @as(f64, 21) else 26,
        .model => |m| if ((try rowSubtitle(f, m.row, m.group_name, m.show_provider)).len > 0) @as(f64, 48) else 40,
        .custom => 42,
    });
    s.model_list.setViewportHeight(area.h);
    // Keyboard navigation: Up/Down across selectable rows, Enter to select, Tab/Shift+Tab across rail filters.
    if (!read_only and p.row_effort == null) {
        for (c.events.items) |ev| {
            if (ev.input != .key) continue;
            const k = ev.input.key;
            if (k.code == .down or k.code == .up) {
                if (items.items.len > 0) {
                    const step_dir: isize = if (k.code == .down) 1 else -1;
                    var idx: isize = if (p.focused_index) |fi| @intCast(fi) else if (step_dir > 0) -1 else @intCast(items.items.len);
                    var tries: usize = 0;
                    while (tries < items.items.len) : (tries += 1) {
                        idx = @mod(idx + step_dir, @as(isize, @intCast(items.items.len)));
                        const ui_idx: usize = @intCast(idx);
                        if (items.items[ui_idx] != .header) {
                            p.focused_index = ui_idx;
                            const row_top = s.model_list.rowOffset(ui_idx);
                            const row_bot = s.model_list.rowOffset(ui_idx + 1);
                            if (row_top < s.model_list.scroll_y) s.model_list.scrollTo(row_top) else if (row_bot > s.model_list.scroll_y + area.h) s.model_list.scrollTo(row_bot - area.h);
                            c.requestFrame();
                            break;
                        }
                    }
                }
            } else if (k.code == .enter) {
                const target_idx: ?usize = p.focused_index orelse blk: {
                    for (items.items, 0..) |it, i| if (it != .header) break :blk i;
                    break :blk null;
                };
                if (target_idx) |ti| {
                    switch (items.items[ti]) {
                        .model => |m| {
                            try composer.selectRow(f, m.row, null);
                            s.picker_open = false;
                            c.requestFrame();
                        },
                        .custom => |choice| {
                            try composer.selectRow(f, .{ .choice = choice, .label = choice.model }, null);
                            try s.search.setText("");
                            s.picker_open = false;
                            c.requestFrame();
                        },
                        .header => {},
                    }
                }
            } else if (k.code == .tab and show_rail) {
                const groups = p.catalog.?.groups.items;
                const total_filters = 3 + groups.len;
                var cur_fi: usize = 0;
                if (p.filter == b.id("rail.recent")) cur_fi = 1 else if (p.filter == b.id("rail.favorites")) cur_fi = 2 else {
                    for (groups, 0..) |g, gi| if (g.key == p.filter) {
                        cur_fi = 3 + gi;
                        break;
                    };
                }
                const next_fi = if (k.mods.shift) (cur_fi + total_filters - 1) % total_filters else (cur_fi + 1) % total_filters;
                p.filter = if (next_fi == 0) b.id("rail.all") else if (next_fi == 1) b.id("rail.recent") else if (next_fi == 2) b.id("rail.favorites") else groups[next_fi - 3].key;
                p.focused_index = null;
                s.model_list.scrollTo(0);
                c.requestFrame();
            }
        }
    }
    if (p.reveal_selected) {
        p.reveal_selected = false;
        for (items.items, 0..) |item, i| {
            if (item != .model or !item.model.row.matches(composer.selection(f))) continue;
            const bottom = s.model_list.rowOffset(i + 1);
            if (bottom > area.h) s.model_list.scrollTo(s.model_list.rowOffset(i -| 1));
            break;
        }
    }
    p.effort_anchor = null;
    p.hovered_row_key = null;
    const filter_order: usize = blk: {
        if (filter == b.id("rail.all")) break :blk 0;
        if (filter == b.id("rail.recent")) break :blk 1;
        if (filter == b.id("rail.favorites")) break :blk 2;
        for (p.catalog.?.groups.items, 0..) |g, gi| {
            if (g.key == filter) break :blk 3 + gi;
        }
        break :blk 0;
    };
    const trans_mem = try c.memory(b.id("model.list.trans"));
    if (!trans_mem.flag) {
        trans_mem.flag = true;
        trans_mem.index = filter_order;
        trans_mem.tween = .init(1, 1, 0, .easeOutCubic);
    } else if (trans_mem.index != filter_order) {
        trans_mem.scalar = if (filter_order > trans_mem.index) 1 else -1;
        trans_mem.index = filter_order;
        trans_mem.tween = .init(0, 1, 0.17, .easeOutCubic);
    }
    const trans_tw = &trans_mem.tween.?;
    if (c.scheduler.reduce_motion or c.instant_transition) trans_tw.snap() else if (!c.paused() and trans_tw.step(c.dt)) c.animate();
    const list_p: f32 = @floatCast(trans_tw.value);
    {
        try c.scene.pushClip(c.pixels(area), 0);
        defer c.scene.popClip() catch unreachable;
        const list_first = c.scene.items.items.len;
        const list_clips = c.scene.clips.items.len;
        try w.virtualListViewWithBg(c, b.id("model.list"), area, &s.model_list, items.items.len, paintListHoverBg, paintItem);
        if (items.items.len == 0) {
            if (!connected and query.len == 0 and filter == b.id("rail.all")) try disconnected(f, area) else try c.label(area, f.s.tr("No matching models", "没有匹配的模型"), 13, c.palette.text_muted, true);
        }
        if (list_p < 0.999) {
            const dy = (1 - list_p) * trans_mem.scalar * 6 * c.scale;
            c.scene.applyPoseAndOpacity(list_first, list_clips, 0, dy, 1, 1, 0, 0, 1);
        }
    }
    if (p.effort_anchor) |anchor| {
        for (items.items) |item| {
            if (item == .model and composer.modelKey(item.model.row.choice) == p.row_effort.?) {
                try quickConfig(f, item.model.row, r, anchor);
                break;
            }
        }
    } else p.row_effort = null;
}

fn panelSize(view: b.R, show_rail: bool, model_only: bool) b.core.geometry.Size {
    const w0: f32 = if (show_rail) 364 else 320;
    const h0: f32 = if (model_only) 320 else 356;
    return .{
        .w = if (view.w > 0) @min(w0, @max(304, view.w - 28)) else w0,
        .h = if (view.h > 0) @min(h0, @max(280, view.h - 92)) else h0,
    };
}

test "model panel follows rail, model-only and window budgets" {
    const big = rect(0, 0, 1280, 900);
    try std.testing.expectEqual(b.core.geometry.Size{ .w = 364, .h = 356 }, panelSize(big, true, false));
    try std.testing.expectEqual(b.core.geometry.Size{ .w = 320, .h = 320 }, panelSize(big, false, true));
    try std.testing.expectEqual(b.core.geometry.Size{ .w = 322, .h = 288 }, panelSize(rect(0, 0, 350, 380), true, false));
    try std.testing.expectEqual(b.core.geometry.Size{ .w = 304, .h = 280 }, panelSize(rect(0, 0, 302, 280), true, false));
}

test "officialAccount accepts OAuth logins and excludes non-OAuth auth_token, api_key, and custom endpoints" {
    try std.testing.expect(officialAccount("agy", .{ .logged_in = true, .auth_method = "google" }));
    try std.testing.expect(officialAccount("codex", .{ .logged_in = true, .auth_method = "chatgpt" }));
    try std.testing.expect(officialAccount("claude", .{ .logged_in = true, .auth_method = "oauth_token" }));
    try std.testing.expect(officialAccount("dim", .{ .logged_in = true, .auth_method = "oauth", .endpoint = "https://relay.example.com" }));
    try std.testing.expect(!officialAccount("claude", .{ .logged_in = true, .auth_method = "auth_token", .endpoint = "http://127.0.0.1:3425" }));
    try std.testing.expect(!officialAccount("claude", .{ .logged_in = true, .auth_method = "oauth_token", .endpoint = "http://127.0.0.1:3425" }));
    try std.testing.expect(!officialAccount("codex", .{ .logged_in = true, .auth_method = "api_key" }));
    try std.testing.expect(!officialAccount("agy", .{ .logged_in = false, .auth_method = "oauth" }));
    try std.testing.expect(!officialAccount("codex", .{ .logged_in = true, .auth_method = "custom_providers" }));
    try std.testing.expect(!officialAccount("pi", .{ .logged_in = true, .auth_method = "codex_bridge" }));
    try std.testing.expect(!officialAccount("claude", .{ .logged_in = true, .auth_method = "none" }));
}

test "row effort badge shows Default for default-only models and reserves its tint for persistent" {
    const a = std.testing.allocator;
    var store = try b.Store.init(a, "effort-text-test");
    defer store.deinit();
    var work = try b.WorkbenchState.init(a);
    defer work.deinit();
    const t = try b.ui.tester.Tester.init(a, 600, 400, true);
    defer t.deinit();
    var frame = b.Frame{ .c = t.ctx, .s = &work, .store = &store, .snap = .{} };
    try work.compose.bind(&frame);

    const default_only = models.Row{
        .choice = .{ .runtime = "codex", .model = "opencode-go/qwen3.7-plus", .provider = "opencode-go" },
        .label = "Qwen3.7 Plus",
    };
    const multi_level = models.Row{
        .choice = .{ .runtime = "codex", .model = "opencode-go/qwen4-max", .provider = "opencode-go" },
        .label = "Qwen4 Max",
        .levels = &.{ "low", "medium", "high" },
        .default_effort = "high",
    };
    const orch = models.Row{
        .choice = .{ .runtime = "agy", .model = "orchestrator" },
        .label = "Orchestrator",
        .orchestrator = .{},
    };

    work.language = .zh_CN;
    try std.testing.expectEqualStrings("默认", (try rowEffortBadge(&frame, default_only, false)).text);
    const high = try rowEffortBadge(&frame, multi_level, false);
    try std.testing.expectEqualStrings("高", high.text);
    try std.testing.expect(high.ink == null);
    try std.testing.expectEqualStrings("双模", (try rowEffortBadge(&frame, orch, false)).text);
    try std.testing.expectEqualStrings("", (try rowEffortBadge(&frame, default_only, true)).text);

    work.language = .en;
    try std.testing.expectEqualStrings("Default", (try rowEffortBadge(&frame, default_only, false)).text);
    try std.testing.expectEqualStrings("High", (try rowEffortBadge(&frame, multi_level, false)).text);
    try std.testing.expectEqualStrings("Dual", (try rowEffortBadge(&frame, orch, false)).text);
}

test "persistent follows native model capabilities, labels and changes of runtime" {
    const t = std.testing;
    var store = try b.Store.init(t.allocator, "persistent-mode");
    defer store.deinit();
    var work = try b.WorkbenchState.init(t.allocator);
    defer work.deinit();
    const tester = try b.ui.tester.Tester.init(t.allocator, 620, 460, false);
    defer tester.deinit();
    work.language = .zh_CN;
    work.runtimes = &.{.{ .ID = "codex", .Available = true, .Models = &.{
        .{ .id = "gpt-6.3-astra", .is_default = true, .default_effort = "medium", .efforts = &.{ "low", "medium", "high", "xhigh", "max", "ultra", "persistent" } },
        .{ .id = "gpt-6.2-astra", .default_effort = "low", .efforts = &.{ "low", "high", "ultra" } },
        .{ .id = "future-model", .efforts = &.{ "low", "medium", "persistent" } },
        .{ .id = "no-efforts" },
    } }};
    var frame = b.Frame{ .c = tester.ctx, .s = &work, .store = &store, .snap = .{} };
    try work.compose.bind(&frame);
    const catalog = try models.Catalog.init(&frame, composer.selection(&frame), true);
    const astra = catalog.find(composer.selection(&frame)).?;
    const steps = try Steps.init(&frame, astra, false);
    try t.expectEqualStrings("medium", astra.builtinEffort());
    try t.expectEqualStrings("极致", steps.labels[5]);
    try t.expectEqualStrings("持续", steps.labels[6]);
    try t.expect(b.contains(models.effortDescription(&work, "persistent"), "额度"));
    try t.expectEqualStrings("persistent", catalog.find(.{ .runtime = "codex", .model = "future-model" }).?.effort("persistent"));
    try t.expectEqualStrings("low", catalog.find(.{ .runtime = "codex", .model = "gpt-6.2-astra" }).?.effort("persistent"));
    for ([_]Str{ "dim", "pi", "opencode" }) |rt| {
        const shared = catalog.find(.{ .runtime = rt, .model = "openai-codex/gpt-6.3-astra" }).?;
        try t.expectEqualStrings("medium", shared.effort("persistent"));
        try t.expectEqual(@as(usize, 6), shared.levels.len);
    }
    try composer.chooseEffort(&frame, "persistent");
    try t.expectEqualStrings("persistent", composer.composerEffort(&frame, astra));
    try t.expectEqual(effort.persistentInk(frame.c.palette), (try rowEffortBadge(&frame, astra, false)).ink.?);
    const other = catalog.find(.{ .runtime = "codex", .model = "no-efforts" }).?;
    try composer.selectRow(&frame, other, null);
    try t.expectEqualStrings("", frame.actions.items[frame.actions.items.len - 1].select_effort);
    try t.expectEqualStrings("", composer.composerEffort(&frame, other));
    work.language = .en;
    try t.expectEqualStrings("Persistent", models.effortLabel(&work, "persistent"));
}

test "connectedGroup exposes installed OpenCode free models without OAuth login and merges OpenCode Go" {
    const t = std.testing;
    const a = t.allocator;
    var store = try b.Store.init(a, "picker-opencode-test");
    defer store.deinit();
    var work = try b.WorkbenchState.init(a);
    defer work.deinit();
    const tester = try b.ui.tester.Tester.init(a, 600, 400, true);
    defer tester.deinit();

    const settings_json =
        \\{"settings":{"model_providers":[{"id":"opencode-go","name":"OpenCode Go","api":"multi","base_url":"https://opencode.ai/inference/go","enabled":true,"agents":["codex","claude","pi","dim","opencode"],"models":[{"id":"qwen4-max","name":"Qwen4 Max","enabled":true},{"id":"subq-savant-1.4-free","name":"SubQ Savant 1.4 Free","enabled":true}]}]}}
    ;
    store.settings = try std.json.parseFromSlice(b.p.SettingsState, a, settings_json, .{ .ignore_unknown_fields = true });

    const oc_models = [_]b.p.ModelInfo{
        .{ .id = "opencode/big-pickle", .name = "Big Pickle" },
        .{ .id = "opencode/subq-savant-1.4-free", .name = "SubQ Savant 1.4 Free" },
    };
    const installed_rts = [_]b.p.RuntimeInfo{
        .{ .ID = "opencode", .Name = "OpenCode", .Available = true, .Account = .{ .logged_in = false }, .Models = &oc_models },
    };
    work.runtimes = &installed_rts;

    var frame = b.Frame{ .c = tester.ctx, .s = &work, .store = &store, .snap = .{} };
    const empty_sel = b.Model{ .runtime = "", .model = "" };
    const cat = try models.Catalog.init(&frame, empty_sel, true);
    try t.expectEqual(@as(usize, 1), cat.groups.items.len);
    try t.expect(connectedGroup(&frame, cat.groups.items[0]));

    work.compose.picker.catalog = cat;
    defer work.compose.picker.catalog = null;
    // Built-in OpenCode free model has only 1 eligible agent (opencode).
    try t.expectEqual(@as(usize, 1), countEligibleAgents(&frame, cat.groups.items[0].rows.items[0]));
    try t.expectEqual(@as(usize, 1), countEligibleAgents(&frame, cat.groups.items[0].rows.items[1]));
    // Merged OpenCode Go model keeps 5 eligible shared agents (codex, claude, dim, pi, opencode).
    try t.expectEqual(@as(usize, 5), countEligibleAgents(&frame, cat.groups.items[0].rows.items[2]));
    try t.expectEqual(@as(usize, 5), countEligibleAgents(&frame, cat.groups.items[0].rows.items[7]));

    // End-to-end picker content paint verifies deduplication: 2 free + 2*5 Go rows -> 1 header + 4 rows (no collision on shared name).
    try work.compose.bind(&frame);
    work.compose.picker_open = true;
    work.compose.model_rect = rect(200, 340, 140, 26);
    {
        try tester.ctx.beginFrame(600, 400, 1, 0);
        frame.c = tester.ctx;
        work.compose.picker.catalog = try models.Catalog.init(&frame, empty_sel, true);
        defer work.compose.picker.catalog = null;
        const prev_ud = tester.ctx.user_data;
        tester.ctx.user_data = &frame;
        defer tester.ctx.user_data = prev_ud;
        try content(tester.ctx, rect(100, 20, 364, 356));
        try t.expectEqual(@as(usize, 5), work.compose.model_list.rows.items.len);
        _ = try tester.ctx.finishFrame(false);
    }

    // Searching "OpenCode Go" inside the merged OpenCode group matches only the 2 OpenCode Go models (1 header + 2 rows + custom fallback).
    try work.compose.search.setText("OpenCode Go");
    {
        try tester.ctx.beginFrame(600, 400, 1, 0.05);
        frame.c = tester.ctx;
        work.compose.picker.catalog = try models.Catalog.init(&frame, empty_sel, true);
        defer work.compose.picker.catalog = null;
        const prev_ud = tester.ctx.user_data;
        tester.ctx.user_data = &frame;
        defer tester.ctx.user_data = prev_ud;
        try content(tester.ctx, rect(100, 20, 364, 356));
        try t.expectEqual(@as(usize, 4), work.compose.model_list.rows.items.len);
        _ = try tester.ctx.finishFrame(false);
    }
    try work.compose.search.setText("");

    // When OpenCode is NOT installed, non-custom opencode group is hidden and standalone opencode-go stays connected.
    const uninstalled_rts = [_]b.p.RuntimeInfo{
        .{ .ID = "opencode", .Name = "OpenCode", .Available = false, .Account = .{ .logged_in = false }, .Models = &oc_models },
    };
    work.runtimes = &uninstalled_rts;
    const cat2 = try models.Catalog.init(&frame, empty_sel, true);
    var oc_visible = false;
    var go_visible = false;
    for (cat2.groups.items) |grp| {
        if (!grp.custom and b.same(grp.provider_id, "opencode") and connectedGroup(&frame, grp)) oc_visible = true;
        if (grp.custom and b.same(grp.provider_id, "opencode-go") and connectedGroup(&frame, grp)) go_visible = true;
    }
    try t.expect(!oc_visible);
    try t.expect(go_visible);
}

test "expired agent accounts and expired OAuth providers never expose models in workbench picker" {
    const t = std.testing;
    const a = t.allocator;
    var store = try b.Store.init(a, "picker-expired-test");
    defer store.deinit();
    var work = try b.WorkbenchState.init(a);
    defer work.deinit();
    const tester = try b.ui.tester.Tester.init(a, 600, 400, true);
    defer tester.deinit();

    const settings_json =
        \\{"settings":{"model_providers":[{"id":"opencode-go","name":"OpenCode Go","api":"multi","auth_mode":"oauth","base_url":"https://opencode.ai/inference/go","enabled":true,"agents":["codex","claude","pi","dim","opencode"],"models":[{"id":"qwen4-max","name":"Qwen4 Max","enabled":true}]}]}}
    ;
    store.settings = try std.json.parseFromSlice(b.p.SettingsState, a, settings_json, .{ .ignore_unknown_fields = true });

    const codex_models = [_]b.p.ModelInfo{.{ .id = "gpt-5.4", .name = "GPT-5.4" }};
    const pi_models = [_]b.p.ModelInfo{
        .{ .id = "anthropic/claude-opus-4-6", .name = "Claude Opus" },
        .{ .id = "xai/grok-4", .name = "Grok 4" },
    };
    const pi_oauth = [_]b.p.OAuthProviderEntry{
        .{ .id = "anthropic", .connected = false, .needs_relogin = true, .auth_type = "needs_auth", .status = "expired" },
        .{ .id = "xai", .connected = true, .auth_type = "oauth", .status = "valid" },
    };
    const oc_models = [_]b.p.ModelInfo{
        .{ .id = "opencode/big-pickle", .name = "Big Pickle" },
        .{ .id = "openai/gpt-5.4", .name = "GPT-5.4" },
    };
    const oc_oauth = [_]b.p.OAuthProviderEntry{
        .{ .id = "openai", .connected = false, .needs_relogin = true, .auth_type = "needs_auth", .status = "expired" },
    };
    work.runtimes = &.{
        .{
            .ID = "codex",
            .Name = "Codex",
            .Available = true,
            .Account = .{ .logged_in = false, .needs_relogin = true, .status = "expired", .auth_method = "chatgpt", .email = "old@codex.test" },
            .Models = &codex_models,
        },
        .{
            .ID = "pi",
            .Name = "Pi",
            .Available = true,
            .Account = .{ .logged_in = true, .status = "valid", .auth_method = "oauth", .oauth_providers = &pi_oauth },
            .Models = &pi_models,
        },
        .{
            .ID = "opencode",
            .Name = "OpenCode",
            .Available = true,
            .Account = .{ .logged_in = false, .needs_relogin = true, .status = "expired", .oauth_providers = &oc_oauth },
            .Models = &oc_models,
        },
    };
    work.provider_oauth = &.{
        .{ .provider_id = "opencode-go", .connected = false, .needs_auth = true, .last_error = "OAuth expired" },
    };

    var frame = b.Frame{ .c = tester.ctx, .s = &work, .store = &store, .snap = .{} };
    try work.compose.bind(&frame);
    // Even if the thread was previously on expired Codex gpt-5.4, full picker catalog must NOT list it.
    const cat = try models.Catalog.init(&frame, .{ .runtime = "codex", .model = "gpt-5.4" }, true);
    try t.expect(models.selectionAccountExpired(&frame, .{ .runtime = "codex", .model = "gpt-5.4" }));
    try t.expect(cat.find(.{ .runtime = "codex", .model = "gpt-5.4" }) == null);
    try t.expect(cat.find(.{ .runtime = "pi", .model = "openai-codex/gpt-5.4" }) == null);
    try t.expect(cat.find(.{ .runtime = "pi", .model = "anthropic/claude-opus-4-6" }) == null);
    try t.expect(cat.find(.{ .runtime = "pi", .model = "xai/grok-4" }) != null);
    try t.expect(cat.find(.{ .runtime = "opencode", .model = "openai/gpt-5.4" }) == null);
    try t.expect(cat.find(.{ .runtime = "opencode", .model = "opencode/big-pickle" }) != null);
    try t.expect(cat.find(.{ .runtime = "opencode", .model = "opencode-go/qwen4-max", .provider = "opencode-go" }) == null);
    for (cat.groups.items) |grp| {
        if (!grp.custom and b.same(grp.provider_id, "codex")) try t.expect(!connectedGroup(&frame, grp));
    }
}

pub fn paint(f: *b.Frame, catalog: models.Catalog) !void {
    const s = &f.s.compose;
    var visible = models.Catalog{ .a = f.c.temp() };
    for (catalog.groups.items) |group| {
        if (connectedGroup(f, group)) try visible.groups.append(visible.a, group);
    }
    if (s.picker.filter != b.id("rail.all") and s.picker.filter != b.id("rail.recent") and s.picker.filter != b.id("rail.favorites")) {
        for (visible.groups.items) |group| {
            if (group.key == s.picker.filter) break;
        } else s.picker.filter = b.id("rail.all");
    }
    s.picker.catalog = visible;
    defer s.picker.catalog = null;
    const size = panelSize(f.c.viewport, f.thread.TaskID.len == 0, s.picker.model_only);
    _ = try w.popover(f.c, b.id("model.pop"), s.model_rect, .{ .w = size.w, .h = size.h, .align_end = true }, &s.picker_open, content);
    if (!s.picker_open) {
        s.picker.row_effort = null;
        s.picker.focused_index = null;
    }
}
