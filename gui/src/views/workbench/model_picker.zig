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
    model: models.Row,
};

pub const State = struct {
    filter: u64 = b.id("rail.all"),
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

    pub fn init(a: std.mem.Allocator) State {
        var rail = b.core.virtual_list.VirtualList.init(a);
        rail.setEstimatedHeight(35);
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
    if (selected) {
        try w.paintLiquidActivePill(c, r, 8, 1);
    } else if (v.hovered) {
        try c.box(r, 8, c.palette.surface_hover);
    }
    if (v.focused and c.focus_visible) try c.border(r, 8, @splat(0), c.palette.focus, 1);
    const side: f32 = if (group != null) 18 else 17;
    const mark = rect(r.x + (r.w - side) / 2, r.y + (r.h - side) / 2, side, side);
    if (group) |g| {
        try groupBadge(c, g, mark, selected);
    } else if (icon) |glyph| {
        try c.icon(glyph, mark, if (selected) c.palette.accent else c.palette.icon_muted);
    } else {
        // Four filled squares form the All filter at small and fractional DPI.
        const ink = if (selected) c.palette.accent else c.palette.icon_muted;
        for (0..4) |i| try c.box(rect(mark.x + 1.5 + 8 * b.num(i % 2), mark.y + 1.5 + 8 * b.num(i / 2), 6, 6), 1, ink);
    }
    if (v.hovered) {
        const elapsed = c.now - c.hover_since;
        if (elapsed >= 0.5) try w.tooltip(c, r, label) else c.scheduleWake(0.5 - elapsed);
    }
}

fn providerIcon(c: *b.C, index: usize, r: b.R) !void {
    const f = b.Frame.get(c);
    const g = &f.s.compose.picker.catalog.?.groups.items[index];
    try filterButton(f, g.key, rect(r.x + 6, r.y + 1, 30, 30), null, g.name, g);
}

fn providerRail(f: *b.Frame, r: b.R) !void {
    const c = f.c;
    const s = &f.s.compose;
    try c.box(rect(r.right() - 1, r.y + 2, 1, r.h - 4), 0, c.palette.border_subtle);
    const labels = [_][]const u8{ f.s.tr("All models", "全部模型"), f.s.tr("Recent", "最近使用"), f.s.tr("Favorites", "收藏") };
    const keys = [_]u64{ b.id("rail.all"), b.id("rail.recent"), b.id("rail.favorites") };
    const icons = [_]?w.IconId{ null, .history, .star };
    const step = @min(34, @max(20, (r.h - 45) / 5));
    for (labels, keys, icons, 0..) |label, key, icon, i| {
        try filterButton(f, key, rect(r.x + 6, r.y + 6 + step * b.num(i), 30, @min(30, step - 2)), icon, label, null);
    }
    const line = r.y + step * 3 + 9;
    try c.box(rect(r.x + 8, line, 26, 1), 0, c.palette.border_subtle);
    try w.virtualListView(c, b.id("rail.list"), rect(r.x, line + 5, r.w - 1, @max(0, r.bottom() - line - 52)), &s.picker.rail, s.picker.catalog.?.groups.items.len, providerIcon);
    const add = rect(r.x + 6, r.bottom() - 36, 30, 29);
    try c.box(rect(r.x + 8, add.y - 7, 26, 1), 0, c.palette.border_subtle);
    for (0..5) |i| {
        const offset = 3 + 5 * b.num(i);
        for ([_]f32{ add.y, add.bottom() - 1 }) |y| try c.box(rect(add.x + offset, y, 3, 1), 0.5, c.palette.border_strong);
        for ([_]f32{ add.x, add.right() - 1 }) |x| try c.box(rect(x, add.y + offset, 1, 3), 0.5, c.palette.border_strong);
    }
    if ((try w.iconButton(c, b.id("rail.add"), add, .plus, .{ .tooltip = f.s.tr("Add provider", "添加供应商") })).clicked) {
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
fn beginPopup(c: *b.C, id: u64, r: b.R, focus: u64, anchors: []const PopupAnchor) !bool {
    const trap = b.keyId(id, "backdrop");
    for (c.events.items) |e| {
        if ((e.target == trap and e.input == .down) or
            (c.layout.focus_trap == trap and e.input == .key and e.input.key.code == .escape)) return false;
    }
    try c.pushOverlay(trap, false);
    errdefer c.popOverlay();
    if (c.layout.focus_trap != trap) c.layer.initial_focus = focus;
    try c.region(trap, c.viewport, false, .default);
    for (anchors) |anchor| try c.region(anchor.id, anchor.bounds, false, .pointer);
    try c.region(id, r, false, .default);
    try w.paintOverlayGlass(c, r, 14, .popover);
    return true;
}

const Steps = struct {
    levels: []const Str,
    labels: []const Str,

    fn init(f: *b.Frame, row: models.Row, automatic: bool) !Steps {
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

    fn index(steps: Steps, level: Str) ?usize {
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
    const popup = popupBounds(c.viewport, anchor, 296, 24 + effort.effortControlHeight(true) + desc_h - 16, .top_start);
    if (!try beginPopup(c, b.keyId(key, "popover"), popup, key, &.{
        .{ .id = b.id("model.open"), .bounds = s.model_rect },
        .{ .id = b.id("composer.effort"), .bounds = anchor },
    })) {
        s.effort_open = false;
        return;
    }
    defer c.popOverlay();
    const result = try effort.effortSliderControl(c, key, popup.inset(.all(12)), .{
        .title = f.s.tr("Thinking level", "思考深度"),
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

const ConfigCard = struct {
    f: *b.Frame,
    key: u64,
    row: models.Row,
    provider: Str,
    chips: []AgentChip,
    agents_bottom: f32,
    desc_h: f32,
    open: bool = true,

    fn paint(c: *b.C, _: usize, r: b.R) !void {
        const card: *ConfigCard = @ptrCast(@alignCast(c.user_data.?));
        const f = card.f;
        const config = &f.s.compose.picker;
        const p = c.palette;
        const inner = r.inset(.symmetric(11, 10));
        for (card.chips) |*chip| {
            const rt = chip.row.choice.runtime;
            const tile = rect(inner.x + chip.bounds.x, inner.y + chip.bounds.y, chip.bounds.w, chip.bounds.h);
            chip.bounds = tile;
            if (card.chips.len > 1) chip.hit = try c.control(b.keyId(card.key, rt), tile, true);
            if (chip.hit.clicked and !b.same(rt, card.row.choice.runtime)) {
                if (card.row.matches(composer.selection(f))) try composer.selectRow(f, chip.row, null);
                card.row = chip.row;
                config.config_model = composer.modelKey(chip.row.choice);
                config.config_effort = null;
                c.requestFrame();
            }
        }
        const active = card.row.matches(composer.selection(f));
        const rt = card.row.choice.runtime;

        try c.brandSlug(card.row.brandSlug(), rect(inner.x, inner.y + 3, 22, 22), null);
        const tx = inner.x + 29;
        const close = rect(inner.right() - 20, inner.y, 20, 20);
        try c.labelWeight(rect(tx, inner.y, close.x - tx - 5, 16), card.row.label, 13, .semibold, p.text, false);
        const window = try contextLabel(c, card.row.context);
        const provider = if (card.row.choice.provider.len == 0) models.runtimeName(rt) else card.provider;
        const sub = if (window.len == 0) provider else try std.fmt.allocPrint(c.temp(), "{s} · {s}", .{ provider, window });
        try c.label(rect(tx, inner.y + 16, close.x - tx - 5, 14), sub, 10.5, p.text_subtle, false);
        if ((try w.iconButton(c, b.keyId(card.key, "close"), close, .x, .{})).clicked) card.open = false;
        try c.box(rect(inner.x, inner.y + 36, inner.w, 1), 0, p.border_subtle);
        try c.labelWeight(rect(inner.x, inner.y + 42, inner.w, 15), f.s.tr("Execution agent", "执行 Agent"), 10.5, .semibold, p.text_subtle, false);
        for (card.chips) |chip| {
            const chip_rt = chip.row.choice.runtime;
            const cur = b.same(rt, chip_rt);
            const tile = chip.bounds;
            const hit = chip.hit;
            if (cur) try w.paintLiquidActivePill(c, tile, 7, 1) else try c.border(tile, 7, if (hit.hovered) p.surface_hover else p.surface, p.border_subtle, 1);
            if (hit.focused and c.focus_visible) try c.border(tile, 7, @splat(0), p.focus, 1);
            try c.runtimeBrand(chip_rt, rect(tile.x + 6, tile.y + 5.5, 12, 12), null);
            try c.labelWeight(rect(tile.x + 22, tile.y, tile.w - 28, tile.h), agentLabel(chip_rt, card.chips.len), 10.5, if (cur) .semibold else .medium, if (cur) p.text else p.text_muted, false);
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
        const slider = rect(inner.x, y + 19, inner.w, effort.flowCapsuleHeight(false));
        const result = try effort.flowCapsuleSlider(c, card.key, slider, .{
            .levels = steps.levels,
            .labels = steps.labels,
            .runtime = rt,
            .current_index = index,
            .default_index = steps.index(card.row.builtinEffort()),
            .default_label = f.s.tr("Effort default", "默认深度"),
        });
        const level = if (steps.levels.len == 0) "" else steps.levels[result.index];
        if (result.changed) {
            config.config_effort = b.keyId(card.key, level);
            if (active) try composer.chooseEffort(f, level);
        }
        try c.labelWeight(rect(inner.x, y, inner.w, 16), f.s.tr("Thinking level", "思考深度"), 10.5, .semibold, p.text_subtle, false);
        try c.labelStyled(rect(inner.x, y, inner.w, 16), models.effortLabel(f.s, level), .{ .px = 11, .weight = .semibold, .align_x = .right, .color = if (b.same(level, "ultra")) p.accent2 else p.accent });
        const desc = rect(inner.x, slider.bottom() + 2, inner.w, card.desc_h);
        try effort.drawEffortDescription(c, desc, models.effortDescription(f.s, level));
        const line_y = desc.bottom() + 6;
        try c.box(rect(inner.x, line_y, inner.w, 1), 0, p.border_subtle);
        const name = if (active) f.s.tr("Done", "完成") else f.s.tr("Use this config", "使用此配置");
        const width = @min(inner.w, try b.textWidth(c, name, 11, .semibold) + @as(f32, if (active) 20 else 38));
        const btn = rect(inner.right() - width, line_y + 7, width, 25);
        const hit = try c.control(b.keyId(card.key, if (active) "done" else "apply"), btn, true);
        if (active) {
            const dot = b.ui.theme.hex(b.rich.ai_logo.agentSpec(rt, p.dark).accent);
            try c.box(rect(inner.x, btn.y + 9.5, 6, 6), 3, dot);
            try c.labelWeight(rect(inner.x + 12, btn.y, btn.x - inner.x - 18, 25), f.s.tr("Active now", "当前生效"), 10.5, .medium, p.text_subtle, false);
        }
        const bg = if (active) (if (hit.hovered) p.surface_hover else p.surface) else if (hit.hovered) p.primary_hover else p.primary_fill;
        try c.border(btn, 7, bg, if (hit.focused and c.focus_visible) p.focus else if (active) p.border_subtle else bg, 1);
        if (!active) try c.icon(.check, rect(btn.x + 10, btn.y + 7, 11, 11), p.primary_fg);
        try c.labelWeight(btn.inset(.{ .left = if (active) 0 else 15 }), name, 11, .semibold, if (active) p.text else p.primary_fg, true);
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
    return if (count >= 3) rt else models.runtimeName(rt);
}

fn renderQuickConfig(
    f: *b.Frame,
    opener: models.Row,
    anchor: b.R,
    side: placement.Placement,
    key: u64,
    anchors: []const PopupAnchor,
) !bool {
    const c = f.c;
    const s = &f.s.compose.picker;
    const width = @min(304, @max(0, c.viewport.w - 8));
    var chips: std.ArrayList(AgentChip) = .empty;
    var provider = models.runtimeName(opener.choice.runtime);
    var row = opener;
    for (s.catalog.?.groups.items) |g| for (g.rows.items) |candidate| {
        if (!opener.sameDeployment(candidate)) continue;
        const mkey = composer.modelKey(candidate.choice);
        if (s.config_model == mkey) row = candidate;
        if (composer.modelKey(opener.choice) == mkey) provider = g.name;
        for (chips.items) |chip| {
            if (b.same(chip.row.choice.runtime, candidate.choice.runtime)) break;
        } else try chips.append(c.temp(), .{ .row = if (b.same(opener.choice.runtime, candidate.choice.runtime)) opener else candidate, .bounds = .{} });
    };
    if (chips.items.len == 0) {
        try chips.append(c.temp(), .{ .row = opener, .bounds = .{} });
    }
    var x: f32 = 0;
    var y: f32 = 60;
    for (chips.items) |*chip| {
        const rt = chip.row.choice.runtime;
        const chip_w = @min(@max(0, width - 22), 30 + try b.textWidth(c, agentLabel(rt, chips.items.len), 10.5, .semibold));
        if (x > 0 and x + chip_w > width - 22) {
            x = 0;
            y += 27;
        }
        chip.bounds = rect(x, y, chip_w, 23);
        x += chip_w + 4;
    }
    const agents_bottom = y + 23;
    var desc_h = try descriptionHeight(c, models.effortDescription(f.s, ""), width - 22);
    for (row.levels) |level| desc_h = @max(desc_h, try descriptionHeight(c, models.effortDescription(f.s, level), width - 22));
    const height = 20 + agents_bottom + 8 + 19 + effort.flowCapsuleHeight(false) + 8 + desc_h + 32;
    const popup = popupBounds(c.viewport, anchor, width, height, side);
    if (!try beginPopup(c, b.keyId(key, "popover"), popup, if (row.levels.len > 1) key else b.keyId(key, "close"), anchors)) {
        return false;
    }
    defer c.popOverlay();
    var card = ConfigCard{ .f = f, .row = row, .key = key, .provider = provider, .chips = chips.items, .agents_bottom = agents_bottom, .desc_h = desc_h };
    const prev = c.user_data;
    c.user_data = &card;
    defer c.user_data = prev;
    if (height > popup.h) {
        try s.card_scroll.setItemCount(1);
        s.card_scroll.updateItemHeight(0, height);
        try w.virtualListView(c, b.keyId(key, "scroll"), popup, &s.card_scroll, 1, ConfigCard.paint);
    } else try ConfigCard.paint(c, 0, popup);
    if (!card.open) {
        _ = c.layer.parent.?.children.pop();
        c.requestFrame();
        return false;
    }
    return true;
}

fn quickConfig(f: *b.Frame, opener: models.Row, picker_rect: b.R, badge: b.R) !void {
    const c = f.c;
    const s = &f.s.compose.picker;
    const width = @min(304, @max(0, c.viewport.w - 8));
    // Prefer opening to the left of the model picker when space allows (MyGo v0.2.0 layout).
    const side: placement.Placement = if (picker_rect.x - c.viewport.x >= width + 10) .left_start else .right_start;
    const anchor = rect(picker_rect.x, badge.y, picker_rect.w, badge.h);
    const key = w.childId(composer.modelKey(opener.choice), b.id("effort.menu"));
    const keep_open = try renderQuickConfig(f, opener, anchor, side, key, &.{
        .{ .id = w.childId(composer.modelKey(opener.choice), 1), .bounds = badge },
    });
    if (!keep_open) s.row_effort = null;
}

/// Quick Config Card opened directly from the right zone of the unified composer capsule.
pub fn quickConfigPopover(f: *b.Frame, catalog: models.Catalog, opener: models.Row, anchor: b.R) !void {
    const s = &f.s.compose;
    s.picker.catalog = catalog;
    defer s.picker.catalog = null;
    const key = b.id("effort.menu");
    const keep_open = try renderQuickConfig(f, opener, anchor, .top_end, key, &.{
        .{ .id = b.id("model.open"), .bounds = s.model_rect },
        .{ .id = b.id("composer.effort"), .bounds = anchor },
    });
    if (!keep_open) s.effort_open = false;
}

fn contextLabel(c: *b.C, tokens: i64) ![]const u8 {
    if (tokens <= 0) return "";
    if (@mod(tokens, 1_000_000) == 0) return std.fmt.allocPrint(c.temp(), "{d}M", .{@divTrunc(tokens, 1_000_000)});
    if (tokens >= 1000) return std.fmt.allocPrint(c.temp(), "{d}k", .{@divTrunc(tokens, 1000)});
    return std.fmt.allocPrint(c.temp(), "{d}", .{tokens});
}

fn paintItem(c: *b.C, index: usize, r: b.R) !void {
    const f = b.Frame.get(c);
    const s = &f.s.compose;
    switch (s.picker.items[index]) {
        .header => |group| {
            const mark = rect(r.x + 8, r.y + 7, 16, 16);
            try groupBadge(c, group.group, mark, false);
            const label = try std.fmt.allocPrint(c.temp(), "{s} · {d}", .{ group.group.name, group.count });
            try c.labelWeight(rect(r.x + 30, r.y, r.w - 40, r.h), label, 12, .semibold, c.palette.text_muted, false);
        },
        .model => |row| {
            const key = composer.modelKey(row.choice);
            const selected = row.matches(composer.selection(f));
            const window = try contextLabel(c, row.context);
            const metadata = if (row.choice.provider.len == 0) window else if (window.len == 0) row.choice.runtime else try std.fmt.allocPrint(c.temp(), "{s} · {s}", .{ row.choice.runtime, window });
            const painted = try w.modelRow(c, key, r.inset(.symmetric(2, 1)), .{
                .title = row.label,
                .brand_slug = row.brandSlug(),
                .context_badge = metadata,
                .effort = models.effortLabel(f.s, try composer.rowEffort(f, row)),
                .effort_runtime = row.choice.runtime,
                .selected = selected,
                .favorited = s.favorites.contains(key),
            });
            if (painted.clicked) {
                try composer.selectRow(f, row, null);
                s.picker_open = false;
            }
            if (painted.star_clicked) {
                if (!s.favorites.remove(key)) try s.favorites.put(f.s.allocator, key, {});
                try f.emit(.{ .set_favorite_model = .{ .model = row.choice, .favorite = s.favorites.contains(key) } });
            }
            if (painted.effort_clicked) {
                s.picker.row_effort = if (s.picker.row_effort == key) null else key;
                s.picker.config_model = key;
                s.picker.config_effort = null;
                s.picker.card_scroll.scrollTo(0);
            }
            if (s.picker.row_effort == key) s.picker.effort_anchor = painted.effort_rect;
        },
    }
}

fn content(c: *b.C, r: b.R) !void {
    const f = b.Frame.get(c);
    const s = &f.s.compose;
    const p = &s.picker;
    if (!s.effort_rect.isEmpty()) try c.region(b.id("composer.effort"), s.effort_rect, false, .pointer);
    try providerRail(f, rect(r.x, r.y, 42, r.h));
    const pane = r.inset(.{ .left = 48, .right = 8, .top = 8, .bottom = 6 });
    const search_id = b.id("model.search");
    if (c.layout.focus_trap == null) c.layer.initial_focus = search_id;
    const input = try b.searchField(c, search_id, rect(pane.x, pane.y, pane.w, 33), &s.search, f.s.tr("Search models or providers", "搜索模型或供应商"), true);
    if (input.changed) s.model_list.scrollTo(0);
    const query = std.mem.trim(u8, s.search.text(), " \t\n\r");
    var items: std.ArrayList(Item) = .empty;
    for (p.catalog.?.groups.items) |*g| {
        const recent = p.filter == b.id("rail.recent");
        const fav = p.filter == b.id("rail.favorites");
        if (!recent and !fav and p.filter != b.id("rail.all") and p.filter != g.key) continue;
        const header = items.items.len;
        try items.append(c.temp(), .{ .header = .{ .group = g, .count = 0 } });
        const by_provider = b.contains(g.name, query);
        for (g.rows.items) |row| {
            const key = composer.modelKey(row.choice);
            if (recent and !row.matches(composer.selection(f)) and std.mem.indexOfScalar(u64, p.recent[0..p.recent_len], key) == null) continue;
            if (fav and !s.favorites.contains(key)) continue;
            if (!by_provider and !b.contains(row.label, query) and !b.contains(row.choice.model, query) and !b.contains(row.choice.runtime, query)) continue;
            try items.append(c.temp(), .{ .model = row });
        }
        const count = items.items.len - header - 1;
        if (count == 0 and (recent or fav or !by_provider)) {
            _ = items.pop();
        } else items.items[header].header.count = count;
    }
    p.items = items.items;
    defer p.items = &.{};
    const area = rect(pane.x, pane.y + 39, pane.w, @max(0, pane.h - 39));
    try s.model_list.setItemCount(items.items.len);
    for (items.items, 0..) |item, i| s.model_list.updateItemHeight(i, if (item == .header) 30 else 44);
    s.model_list.setViewportHeight(area.h);
    if (p.reveal_selected) {
        p.reveal_selected = false;
        for (items.items, 0..) |item, i| {
            if (item != .model or !item.model.matches(composer.selection(f))) continue;
            const bottom = s.model_list.rowOffset(i + 1);
            if (bottom > area.h) s.model_list.scrollTo(s.model_list.rowOffset(i -| 1));
            break;
        }
    }
    // Sliding hover highlight glides smoothly across model rows.
    var hover_target: ?b.R = null;
    if (area.h > 0 and items.items.len > 0) {
        const win = s.model_list.visibleRange(area.h, 0);
        var yy = win.first_y - s.model_list.scroll_y;
        const active_sel = composer.selection(f);
        for (win.first..win.last) |i| {
            const hh = s.model_list.rowHeight(i);
            if (items.items[i] == .model) {
                const row = items.items[i].model;
                const key = composer.modelKey(row.choice);
                if (!row.matches(active_sel) and (c.hovered == key or c.hovered == w.childId(key, 0) or c.hovered == w.childId(key, 1))) {
                    hover_target = rect(area.x, area.y + @as(f32, @floatCast(yy)), area.w, @floatCast(hh)).inset(.symmetric(2, 1));
                    break;
                }
            }
            yy += hh;
        }
    }
    const hl = try c.slidingHighlight(b.id("model.list.hl"), hover_target, c.focus_visible);
    if (hl.alpha > 0.01 and !hl.r.isEmpty() and area.h > 0) {
        try c.scene.pushClip(c.pixels(area), 0);
        try c.box(hl.r, 11, b.ui.theme.withAlpha(c.palette.surface_hover, c.palette.surface_hover[3] * hl.alpha));
        try c.scene.popClip();
    }
    p.effort_anchor = null;
    try w.virtualListView(c, b.id("model.list"), area, &s.model_list, items.items.len, paintItem);
    if (items.items.len == 0) try c.label(area, f.s.tr("No matching models", "没有匹配的模型"), 13, c.palette.text_muted, true);
    if (p.effort_anchor) |anchor| {
        for (items.items) |item| {
            if (item == .model and composer.modelKey(item.model.choice) == p.row_effort.?) {
                try quickConfig(f, item.model, r, anchor);
                break;
            }
        }
    } else p.row_effort = null;
}

pub fn paint(f: *b.Frame, catalog: models.Catalog) !void {
    const s = &f.s.compose;
    s.picker.catalog = catalog;
    defer s.picker.catalog = null;
    const room = @max(s.model_rect.y - f.c.viewport.y, f.c.viewport.bottom() - s.model_rect.bottom());
    _ = try w.popover(f.c, b.id("model.pop"), s.model_rect, .{ .w = 364, .h = @min(356, @max(160, room - 8)) }, &s.picker_open, content);
    if (!s.picker_open) s.picker.row_effort = null;
}
