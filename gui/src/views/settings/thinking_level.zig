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
    .{ .key = "persistent", .en = "Persistent", .zh = "持续", .description = "Keep working on long tasks. May use your allowance faster.", .description_zh = "持续推进长任务，可能更快消耗额度。" },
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
    const title = s.local("Thinking level", "思考等级");
    const row_height = l.num(lines) * 26 + 5;
    const area = try p.flatRow(title, description, width, row_height, false);
    if (area.intersect(p.view).isEmpty()) return null;
    var x = area.x + 2.5;
    var y = area.y + 2.5;
    const tiles = try c.temp().alloc(ui.widgets.Rect, n);
    const hits = try c.temp().alloc(ui.widgets.Interaction, n);
    for (widths, tiles) |slot, *tile| {
        if (x > area.x + 2.5 and x + slot > area.right() - 2.5 + 0.01) {
            x = area.x + 2.5;
            y += 26;
        }
        tile.* = ui.widgets.rect(x, y, slot, 26);
        x += slot + gap;
    }
    const choice = try ui.liquid.choose(c, id, tiles, selected, .{ .bar = true, .hits = hits });
    const next_selected = choice.index;
    const pill = choice.lens.bounds;
    try choice.paintTrack(c, area, if (lines > 1) 14 else area.h / 2);
    try choice.lens.paint(c, pill, 13, 1);
    const rest_k = 1 - std.math.clamp(@max(choice.lens.lift, choice.lens.clear), 0, 1);
    const tint = (try c.tweenInteractive(ui.widgets.childId(id, 898), if (m.equal(values[next_selected], "ultra")) 1 else 0, 0.16, .disclosureOpen)) * rest_k;
    const pink = ui.theme.hex(if (c.palette.dark) 0xf472b6 else 0xbe185d);
    if (tint > 0.01) try c.border(pill, 13, ui.theme.withAlpha(pink, 0.14 * tint), ui.theme.withAlpha(pink, 0.38 * tint), 1);
    const hov_bg = ui.theme.withAlpha(c.palette.text, if (c.palette.dark) 0.06 else 0.045);
    for (tiles, hits, labels, values[0..n], 0..) |tile, input, name, key, i| {
        const ultra = m.equal(key, "ultra");
        const active = i == next_selected;
        const ink = if (ultra) ui.theme.hex(if (c.palette.dark) 0xf472b6 else 0xbe185d) else c.palette.text;
        const ht = try c.tweenInteractive(ui.widgets.childId(id, 920 + i), if (!active and input.hovered and c.pressed == null) 1 else 0, 0.12, .disclosureOpen);
        if (!active and ht > 0.005) try c.box(tile, 13, ui.theme.withAlpha(hov_bg, hov_bg[3] * ht));
        if (input.focused and c.focus_visible) try c.border(tile, 13, @splat(0), c.palette.focus, 1 / c.scale);
        const content_mark = c.scene.items.items.len;
        const content_clip = c.scene.clips.items.len;
        const label_ink = if (active) ink else ui.theme.mix(c.palette.text_muted, c.palette.text, ht);
        try c.labelWeight(tile, name, 12, if (active) ui.widgets.numericWeight(600) else ui.widgets.numericWeight(540), label_ink, true);
        choice.lens.magnify(c, tile, content_mark, content_clip);
    }
    return if (choice.changed) values[next_selected] else null;
}
