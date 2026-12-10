const std = @import("std");
const ui = @import("ui");
const m = @import("mod.zig");
const l = @import("controls.zig");

const Level = struct { key: m.Str, en: m.Str, zh: m.Str, description: m.Str, description_zh: m.Str };
const levels = [_]Level{
    .{ .key = "", .en = "Default", .zh = "默认", .description = "Use the CLI or model’s built-in thinking level.", .description_zh = "使用 CLI 或模型内置的默认思考深度。" },
    .{ .key = "low", .en = "Low", .zh = "低", .description = "Fast responses with light reasoning for quick edits.", .description_zh = "轻量推理，适合快速编辑。" },
    .{ .key = "medium", .en = "Medium", .zh = "中", .description = "Balanced speed and reasoning depth for daily tasks.", .description_zh = "兼顾速度与推理深度，适合日常任务。" },
    .{ .key = "high", .en = "High", .zh = "高", .description = "Deep reasoning for architecture and multi-file refactoring.", .description_zh = "深入推理，适合架构设计与跨文件重构。" },
    .{ .key = "xhigh", .en = "Extra high", .zh = "极高", .description = "Extended reasoning for tough debugging and design.", .description_zh = "延长推理时间，适合复杂调试与设计。" },
    .{ .key = "max", .en = "Max", .zh = "最大", .description = "Maximum thinking budget for the hardest problems.", .description_zh = "投入最大的思考预算，解决最棘手的问题。" },
    .{ .key = "ultra", .en = "Ultra", .zh = "极致", .description = "Maximum reasoning with automatic task delegation.", .description_zh = "以最大推理深度自动分派任务。" },
};

fn info(raw: m.Str) ?Level {
    const key = std.mem.trim(u8, raw, " \t\r\n");
    if (std.ascii.eqlIgnoreCase(key, "default")) return levels[0];
    for (levels) |level| if (std.ascii.eqlIgnoreCase(key, level.key)) return level;
    return null;
}

fn canonical(raw: m.Str) m.Str {
    return if (info(raw)) |level| level.key else raw;
}

pub fn label(s: *const m.SettingsState, key: m.Str) m.Str {
    return if (info(key)) |level| s.local(level.en, level.zh) else key;
}

pub fn control(p: *l.Pane, id: u64, advertised: []const m.Str, current: m.Str) !?m.Str {
    return controlResolved(p, id, advertised, current, "");
}

pub fn controlResolved(p: *l.Pane, id: u64, advertised: []const m.Str, current: m.Str, resolved: m.Str) !?m.Str {
    const c = p.f.c;
    const s = p.f.s;
    const values = try c.temp().alloc(m.Str, advertised.len + 1);
    values[0] = "";
    var n: usize = 1;
    for (advertised) |raw| {
        const key = canonical(raw);
        for (values[0..n]) |prior| {
            if (m.equal(key, prior)) break;
        } else {
            values[n] = key;
            n += 1;
        }
    }
    const labels = try c.temp().alloc(m.Str, n);
    for (values[0..n], labels) |key, *name| name.* = label(s, key);
    const gap: f32 = 2;
    const widths = try c.temp().alloc(f32, n);
    var natural: f32 = 5 + (if (n > 1) gap * l.num(n - 1) else 0);
    for (labels, widths) |name, *width| {
        const metrics = try c.text.measure(name, .{ .px = 12 * c.scale, .weight = ui.widgets.numericWeight(540) }, 0);
        width.* = @ceil(metrics.width / c.scale) + 20;
        natural += width.*;
    }
    const width = @min(@max(1, p.body.w - 4), natural);
    var used: f32 = 0;
    var lines: usize = 1;
    for (widths) |*slot| {
        slot.* = @min(slot.*, @max(0, width - 5));
        const next_used = if (used > 0) used + gap + slot.* else slot.*;
        if (used > 0 and next_used > width - 5 + 0.01) {
            lines += 1;
            used = slot.*;
        } else {
            used = next_used;
        }
    }
    const selected = l.selected(values[0..n], canonical(current));
    const description = if (selected == 0 and resolved.len > 0) try p.f.fmt("{s} ({s})", .{ s.local(levels[0].description, levels[0].description_zh), label(s, resolved) }) else if (info(values[selected])) |level| s.local(level.description, level.description_zh) else s.local("Model-specific thinking level.", "模型提供的思考深度。");
    p.y += 14;
    const title = s.local("Thinking level", "思考等级");
    const title_size = try c.text.measure(title, .{ .px = 13.5 * c.scale, .weight = ui.widgets.numericWeight(580) }, 0);
    const inner_width = @max(0, p.body.w - 4);
    const inline_track = c.viewport.w >= 840 and inner_width >= title_size.width / c.scale + 12 + width;
    const row_height = l.num(lines) * 26 + 5;
    const head = p.spacedRow(if (inline_track) row_height else 20, 8);
    try c.labelWeight(head.inset(.{ .left = 2, .right = if (inline_track) width + 14 else 2 }), title, 13.5, ui.widgets.numericWeight(580), c.palette.text, false);
    const area = if (inline_track) ui.widgets.rect(head.right() - width - 2, head.y, width, row_height) else blk: {
        const r = p.spacedRow(row_height, 8);
        break :blk ui.widgets.rect(r.x + 2, r.y, width, r.h);
    };
    var wrapped = try c.text.layoutLines(c.temp(), description, .{ .px = 12 * c.scale }, @max(1, p.body.w - 4) * c.scale, .word, false);
    defer wrapped.deinit();
    wrapped.line_height = 12 * 1.45 * c.scale;
    const desc = p.spacedRow(l.num(wrapped.metrics.line_count) * 12 * 1.45, 14);
    try wrapped.emitGlyphs(c.scene, (desc.x + 2) * c.scale, desc.y * c.scale, c.palette.text_muted);
    if (area.intersect(p.view).isEmpty()) return null;
    const trk = ui.glass.choiceTrackColors(c.palette);
    try c.border(area, 16.5, trk.bg, trk.rim, 1);
    var x = area.x + 2.5;
    var y = area.y + 2.5;
    const tiles = try c.temp().alloc(ui.widgets.Rect, n);
    const hits = try c.temp().alloc(ui.widgets.Interaction, n);
    var next_selected = selected;
    var changed: ?m.Str = null;
    for (widths, tiles, values[0..n], 0..) |slot, *tile, key, i| {
        if (x > area.x + 2.5 and x + slot > area.right() - 2.5 + 0.01) {
            x = area.x + 2.5;
            y += 26;
        }
        tile.* = ui.widgets.rect(x, y, slot, 26);
        x += slot + gap;
        const key_id = ui.widgets.childId(id, i);
        hits[i] = try c.control(key_id, tile.*, true);
        if (hits[i].clicked and i != selected) {
            next_selected = i;
            changed = key;
        }
        for (c.events.items) |event| {
            if (event.target != key_id or event.input != .key) continue;
            const next = switch (event.input.key.code) {
                .left => (i + n - 1) % n,
                .right => (i + 1) % n,
                .home => 0,
                .end => n - 1,
                else => continue,
            };
            _ = c.layout.setFocus(ui.widgets.childId(id, next));
            if (next != selected) {
                next_selected = next;
                changed = values[next];
            }
        }
    }
    const sel = tiles[next_selected];
    var pill = try c.elasticPillFor(ui.widgets.childId(id, 899), next_selected, ui.widgets.rect(sel.x - area.x, sel.y - area.y, sel.w, sel.h), true, 0.15, c.focus_visible);
    pill.x += area.x;
    pill.y += area.y;
    try ui.glass.paintLiquidActivePill(c, pill, 13, 1);
    const tint = try c.tween(ui.widgets.childId(id, 898), if (m.equal(values[next_selected], "ultra")) 1 else 0, 0.15, .easeInOut);
    const pink = ui.theme.hex(if (c.palette.dark) 0xf472b6 else 0xbe185d);
    if (tint > 0) try c.border(pill, 13, ui.theme.withAlpha(pink, 0.14 * tint), ui.theme.withAlpha(pink, 0.38 * tint), 1);
    for (tiles, hits, labels, values[0..n], 0..) |tile, input, name, key, i| {
        const ultra = m.equal(key, "ultra");
        const ink = if (ultra) ui.theme.hex(if (c.palette.dark) 0xf472b6 else 0xbe185d) else c.palette.text;
        if (i != next_selected and input.hovered) try l.hoverGlass(c, tile, 13);
        if (input.focused and c.focus_visible) try c.border(tile, 13, @splat(0), c.palette.focus, 1 / c.scale);
        try c.labelWeight(tile, name, 12, ui.widgets.numericWeight(540), if (i == next_selected) ink else if (input.hovered) c.palette.text else c.palette.text_muted, true);
    }
    return changed;
}
