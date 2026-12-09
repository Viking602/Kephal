const std = @import("std");
const ui = @import("ui");
const m = @import("mod.zig");
const l = @import("controls.zig");

const Level = struct { key: m.Str, en: m.Str, zh: m.Str, description: m.Str, description_zh: m.Str };
const levels = [_]Level{
    .{ .key = "", .en = "Default", .zh = "默认", .description = "Use the CLI or model’s built-in thinking level.", .description_zh = "使用命令行或模型内置的思考深度。" },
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
    const widths = try c.temp().alloc(f32, n);
    var natural: f32 = 6;
    for (labels, widths) |name, *width| {
        const metrics = try c.text.measure(name, .{ .px = 12 * c.scale, .weight = .medium }, 0);
        width.* = @ceil(metrics.width / c.scale) + 16;
        natural += width.*;
    }
    const width = @min(360, p.body.w, natural);
    var used: f32 = 0;
    var lines: usize = 1;
    for (widths) |*slot| {
        slot.* = @min(slot.*, @max(0, width - 6));
        if (used > 0 and used + slot.* > width - 6) {
            lines += 1;
            used = 0;
        }
        used += slot.*;
    }
    const selected = l.selected(values[0..n], canonical(current));
    const area = try p.flatRow(s.local("Thinking level", "思考深度"), "", width, l.num(lines) * 26 + 6, false);
    const description = if (info(values[selected])) |level| s.local(level.description, level.description_zh) else s.local("Model-specific thinking level.", "模型提供的思考深度。");
    var subtitle = try c.text.layoutLines(c.temp(), description, .{ .px = 12 * c.scale }, @max(1, p.body.w * c.scale), .word, false);
    defer subtitle.deinit();
    p.y -= 5;
    const caption = p.spacedRow(subtitle.metrics.height / c.scale, 13);
    if (!caption.intersect(p.view).isEmpty()) try subtitle.emitGlyphs(c.scene, caption.x * c.scale, caption.y * c.scale, c.palette.text_muted);
    if (area.intersect(p.view).isEmpty()) return null;
    try c.border(area, 14, ui.theme.withAlpha(c.palette.text_subtle, 0.09), c.palette.border_subtle, 1 / c.scale);
    var x = area.x + 3;
    var y = area.y + 3;
    var changed: ?m.Str = null;
    for (widths, labels, values[0..n], 0..) |slot, name, key, i| {
        if (x > area.x + 3 and x + slot > area.right() - 3 + 0.01) {
            x = area.x + 3;
            y += 26;
        }
        const tile = ui.widgets.rect(x, y, slot, 26);
        const key_id = ui.widgets.childId(id, i);
        const input = try c.control(key_id, tile, true);
        const ultra = m.equal(key, "ultra");
        const ink = if (ultra) ui.theme.hex(if (c.palette.dark) 0xf1a7df else 0x99418a) else c.palette.accent;
        if (i == selected) {
            try ui.glass.paintLiquidActivePill(c, tile, 13, 1);
            if (ultra) try c.border(tile, 13, ui.theme.withAlpha(ink, 0.13), ui.theme.withAlpha(ink, 0.5), 1 / c.scale);
        } else if (input.hovered) try l.hoverGlass(c, tile, 13);
        if (input.focused and c.focus_visible) try c.border(tile, 13, @splat(0), c.palette.focus, 1 / c.scale);
        try c.labelWeight(tile, name, 12, .medium, if (ultra or i == selected) ink else c.palette.text_muted, true);
        if (input.clicked and i != selected) changed = key;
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
            if (next != selected) changed = values[next];
        }
        x += slot;
    }
    return changed;
}
