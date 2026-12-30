const std = @import("std");
const b = @import("mod.zig");
const rect = b.rect;
const w = b.w;
const model_catalog = @import("model_catalog.zig");
const kinds = [_][]const u8{ "shell", "claude", "codex", "agy", "dim", "pi" };

pub fn displayName(s: *const b.WorkbenchState, kind: []const u8) []const u8 {
    const names = [_][]const u8{ s.tr("Local Shell", "本地终端 (Shell)"), "Claude Code", "OpenAI Codex", "Antigravity (AGY)", "DimAgent", "Pi" };
    for (kinds, names) |k, n| if (b.same(k, kind)) return n;
    if (b.same(kind, "antigravity")) return names[3];
    return if (kind.len == 0 or b.same(kind, "shell")) names[0] else model_catalog.runtimeName(kind);
}

fn commandHint(s: *const b.WorkbenchState, kind: []const u8) []const u8 {
    if (!b.same(kind, "shell")) return kind;
    const shell = std.mem.trim(u8, s.cli_shell_label, " \t");
    inline for (.{ .{ "(", ")" }, .{ "（", "）" } }) |pair| {
        if (std.mem.lastIndexOf(u8, shell, pair[0])) |i| {
            const tail = shell[i + pair[0].len ..];
            if (std.mem.indexOf(u8, tail, pair[1])) |end| return std.mem.trim(u8, tail[0..end], " ");
        }
    }
    return b.fallback(shell, "nu");
}

pub fn effectiveAgentKind(tab: b.CliTab) []const u8 {
    if (tab.live_agent.len > 0) return tab.live_agent;
    return tab.agent_kind;
}

pub fn mark(c: *b.C, kind: []const u8, r: b.R, tile: bool) !void {
    if (b.same(kind, "shell") or kind.len == 0) {
        const motion = b.ui.kubai_motion;
        try motion.paintIcon(c, .terminal, r, 0, motion.resolveThemeColors(c.palette, .tool_shell), 1, false);
    } else if (tile) try c.agentTile(kind, r, false) else try c.runtimeBrand(kind, r, null);
}

fn activeTab(s: *const b.WorkbenchState) ?b.CliTab {
    for (s.cli_tabs) |tab| if (b.same(tab.block_id, s.active_cli_block)) return tab;
    return null;
}

pub fn newSession(f: *b.Frame) !void {
    f.s.cli_composing = true;
    if (f.s.mode != .chat) try f.emit(.{ .switch_studio_mode = .chat });
    f.c.requestFrame();
}

fn select(f: *b.Frame, tab: b.CliTab) !void {
    f.s.cli_composing = false;
    try f.emit(.{ .cli_select_tab = tab.block_id });
    if (f.s.mode != .chat) try f.emit(.{ .switch_studio_mode = .chat });
    f.c.requestFrame();
}

fn cliRowKey(f: *const b.Frame, row_idx: usize) u64 {
    const s = &f.s.side;
    const y_id = b.id("cli.tab.sel.y");
    if (row_idx < s.cli_rows.items.len) switch (s.cli_rows.items[row_idx]) {
        .tab => |ti| if (ti < f.s.cli_tabs.len) return b.keyId(y_id, f.s.cli_tabs[ti].block_id),
        else => {},
    };
    return b.keyId(y_id, f.s.active_cli_block);
}

pub fn prepareTabGlide(c: *b.C, list_r: b.R, list: *b.core.virtual_list.VirtualList, _: f32) !void {
    const f = b.Frame.get(c);
    const s = &f.s.side;
    var active_idx: ?usize = null;
    if (!f.s.cli_composing and f.s.mode == .chat and f.s.active_cli_block.len > 0) {
        for (s.cli_rows.items, 0..) |item, idx| {
            switch (item) {
                .tab => |ti| if (ti < f.s.cli_tabs.len and b.same(f.s.cli_tabs[ti].block_id, f.s.active_cli_block)) {
                    active_idx = idx;
                    break;
                },
                else => {},
            }
        }
    }
    const scale_f64: f64 = @max(1.0, @as(f64, c.scale));
    const snapped_scroll: f32 = @floatCast(@round(list.scroll_y * scale_f64) / scale_f64);
    const y_id = b.id("cli.tab.sel.y");
    var scrub_items: std.ArrayList(w.liquid.ScrubItem) = .empty;
    if (c.layout.focus_trap == null) {
        for (s.cli_rows.items, 0..) |item, idx| {
            switch (item) {
                .tab => |ti| if (ti < f.s.cli_tabs.len) {
                    const tab = f.s.cli_tabs[ti];
                    try scrub_items.append(c.temp(), .{
                        .id = b.keyId(b.id("cli.tab"), tab.block_id),
                        .key = b.keyId(y_id, tab.block_id),
                        .index = idx,
                        .doc_y = @as(f32, @floatCast(list.rowOffset(idx))) + 2.0,
                        .h = @max(10, @as(f32, @floatCast(list.rowHeight(idx))) - 4.0),
                    });
                },
                else => {},
            }
        }
    }
    const scrub = try w.liquid.scrubList(c, b.id("cli.tab.sel.scrub"), scrub_items.items, .{
        .viewport = list_r,
        .scroll_y = snapped_scroll,
        .max_scroll = @floatCast(list.maxScroll()),
        .active_index = active_idx,
    });
    if (scrub.auto_scroll_dy != 0) {
        const max_s = list.maxScroll();
        list.scroll_y = std.math.clamp(list.scroll_y + @as(f64, scrub.auto_scroll_dy), 0, max_s);
    }
    if (scrub.commit_index) |ci| {
        if (ci < s.cli_rows.items.len) switch (s.cli_rows.items[ci]) {
            .tab => |ti| if (ti < f.s.cli_tabs.len) {
                active_idx = ci;
                try select(f, f.s.cli_tabs[ti]);
            },
            else => {},
        };
    }
    s.cli_scrub = scrub;
    s.cli_glide_row_index = active_idx;
    s.cli_glide_list_rect = list_r;
    s.cli_glide_painted = false;
    s.cli_lens_start = 0;
}

pub fn paintTabGlideIfNeeded(f: *b.Frame) !void {
    const s = &f.s.side;
    if (s.cli_glide_painted) return;
    s.cli_glide_painted = true;
    const c = f.c;
    const list = &f.s.cli_tab_list;
    const list_r = s.cli_glide_list_rect;
    if (list_r.isEmpty()) return;

    const scrub = s.cli_scrub;
    const scale_f64: f64 = @max(1.0, @as(f64, c.scale));
    const snapped_scroll = @round(list.scroll_y * scale_f64) / scale_f64;
    const snapped_f32: f32 = @floatCast(snapped_scroll);
    const scroll_dy = snapped_scroll - s.cli_glide_last_scroll;
    s.cli_glide_last_scroll = snapped_scroll;
    const y_id = b.id("cli.tab.sel.y");
    var lens = w.liquid.Pose{ .bounds = .{} };
    s.cli_glide_last_y -= @floatCast(scroll_dy);
    const has_target = s.cli_glide_row_index != null or scrub.dragging;
    const alpha_val = try c.tween(b.id("cli.tab.sel.alpha"), if (has_target) 1.0 else 0.0, 0.15, .softEase);
    var pill_y = s.cli_glide_last_y;
    var pill_h = s.cli_glide_last_h;
    if (scrub.dragging) {
        const drag_doc_y = scrub.drag_doc_y.?;
        const target_h = @max(10, scrub.drag_h);
        const drag_key = if (scrub.preview_index) |pi| cliRowKey(f, pi) else b.id("cli.tab.sel.drag");
        if (!s.cli_glide_tracked or alpha_val <= 0.01) (try c.memory(y_id)).rect_anim = null;
        s.cli_glide_tracked = true;
        lens = try w.liquid.travel(c, y_id, drag_key, rect(0, drag_doc_y, list_r.w, target_h), .{
            .horizontal = false,
            .squeeze = 0.05,
            .held = true,
            .dragging = true,
            .list_pill = true,
        });
        pill_y = list_r.y + (lens.bounds.y - snapped_f32);
        pill_h = lens.bounds.h;
        s.cli_glide_last_y = pill_y;
        s.cli_glide_last_h = pill_h;
    } else if (s.cli_glide_row_index) |idx| {
        const target_h: f32 = @max(10, @as(f32, @floatCast(list.rowHeight(idx))) - 4.0);
        if (!s.cli_glide_tracked or alpha_val <= 0.01) (try c.memory(y_id)).rect_anim = null;
        s.cli_glide_tracked = true;
        const local_y: f32 = @as(f32, @floatCast(list.rowOffset(idx))) + 2.0;
        lens = try w.liquid.travel(c, y_id, cliRowKey(f, idx), rect(0, local_y, list_r.w, target_h), .{
            .horizontal = false,
            .squeeze = 0.05,
            .keyboard = c.focus_visible,
            .held = scrub.held,
            .dragging = false,
            .list_pill = true,
        });
        pill_y = list_r.y + (lens.bounds.y - snapped_f32);
        pill_h = lens.bounds.h;
        s.cli_glide_last_y = pill_y;
        s.cli_glide_last_h = pill_h;
    } else if (alpha_val <= 0.01) {
        s.cli_glide_tracked = false;
    }
    const inset_x: f32 = if (list_r.w < 60) 1 else 5;
    const base_w = @max(0, list_r.w - 2 * inset_x);
    lens.rest_alpha = scrub.rest_alpha;
    const has_bud = scrub.bud_amount > 0.01 and scrub.bud_index != null and !scrub.dragging;
    if (has_bud) {
        lens.bud_bounds = rect(list_r.x + inset_x, list_r.y + scrub.bud_doc_y - snapped_f32, base_w, scrub.bud_h);
        lens.bud_amount = scrub.bud_amount;
    }
    if ((alpha_val > 0.01 and pill_h > 10) or has_bud) {
        const waist = if (lens.bounds.w > 0 and list_r.w > 0) std.math.clamp(lens.bounds.w / list_r.w, 0.94, 1.0) else 1.0;
        const pill_w = base_w * waist;
        const pill_r = rect(list_r.x + (list_r.w - pill_w) * 0.5, pill_y, pill_w, pill_h);
        const visible_main = alpha_val > 0.01 and pill_h > 10 and pill_r.bottom() >= list_r.y and pill_r.y <= list_r.bottom();
        const visible_bud = if (lens.bud_bounds) |br| !br.intersect(list_r).isEmpty() else false;
        if (visible_main or visible_bud) {
            const paint_op = if (visible_main) alpha_val else 1.0;
            const paint_r = if (visible_main) pill_r else lens.bud_bounds.?;
            if (!visible_main) lens.rest_alpha = 0;
            try lens.paint(c, paint_r, 8.5, paint_op);
            s.cli_lens_start = c.scene.items.items.len;
        }
    }
}

pub fn tabRow(c: *b.C, i: usize, r: b.R) !void {
    const f = b.Frame.get(c);
    const tab = f.s.cli_tabs[i];
    const area = r.inset(.symmetric(if (r.w < 60) 1 else 5, 2));
    const key = b.keyId(b.id("cli.tab"), tab.block_id);
    const hit = try c.control(key, area, true);
    if (hit.clicked and !f.s.side.cli_scrub.consumed_click) try select(f, tab);
    const selected = b.same(tab.block_id, f.s.active_cli_block) and !f.s.cli_composing and f.s.mode == .chat;
    if (selected) {
        if (!f.s.side.cli_glide_painted) try b.ui.glass.paintLiquidActivePill(c, area, 8.5, 1);
    } else if ((hit.hovered or hit.focused) and !f.s.side.cli_scrub.active()) {
        try c.box(area, 8.5, c.palette.sidebar_row_hover);
    }
    const icon_kind = effectiveAgentKind(tab);
    try mark(c, icon_kind, rect(area.x + 9, area.y + 11, 20, 20), false);
    const dot = if (tab.live and !tab.exited) c.palette.success else c.palette.text_subtle;
    if (r.w < 60) {
        try c.box(rect(area.right() - 10, area.y + 26, 6, 6), 3, dot);
        return;
    }
    try c.labelWeight(rect(area.x + 38, area.y + 2, area.w - 69, 21), b.fallback(tab.title, displayName(f.s, icon_kind)), 13, .medium, c.palette.text, false);
    try c.label(rect(area.x + 38, area.y + 22, area.w - 69, 17), tab.cwd, 11, c.palette.text_subtle, false);
    const close = rect(area.right() - 26, area.y + 9, 24, 24);
    const close_key = b.keyId(key, "close");
    if ((!f.s.side.cli_scrub.active() and area.contains(c.pointer) and c.layout.focus_trap == null) or hit.focused or c.layout.focused == close_key) {
        if ((try w.iconButton(c, close_key, close, .x, .{ .tooltip = f.s.tr("Close", "关闭") })).clicked) try f.emit(.{ .cli_close_tab = tab.block_id });
    } else try c.box(rect(close.x + 9, close.y + 9, 6, 6), 3, dot);
}

const launch_order = [_][]const u8{ "claude", "codex", "agy", "pi", "dim", "shell" };
const launch_tile_size = 28;

pub fn warmLaunchpad(c: *b.C) void {
    // These tiles use a different atlas size from the model picker.
    for (launch_order) |kind| {
        if (!b.same(kind, "shell")) c.icons.warmAgentTileBrand(kind, launch_tile_size, c.scale, c.palette.dark);
    }
    // The launch button measures the return symbol in medium and draws it in semibold.
    for ([_]w.FontWeight{ .medium, .semibold }) |weight| {
        _ = c.text.glyph('↵', .{ .px = 12.5 * c.scale, .weight = weight }) catch {};
    }
}

fn shortName(s: *const b.WorkbenchState, kind: []const u8) []const u8 {
    if (b.same(kind, "codex")) return "Codex";
    if (b.same(kind, "agy")) return "Antigravity";
    if (b.same(kind, "shell")) return s.tr("Shell", "本地 Shell");
    return displayName(s, kind);
}

fn projectLetters(c: *b.C, name: []const u8) ![]const u8 {
    var words = std.mem.tokenizeAny(u8, name, "-_ ./");
    const first = words.next() orelse return "P";
    const first_len = std.unicode.utf8ByteSequenceLength(first[0]) catch return "P";
    if (first_len > first.len) return "P";
    if (words.next()) |second| {
        const second_len = std.unicode.utf8ByteSequenceLength(second[0]) catch return "P";
        if (second_len > second.len) return "P";
        return std.ascii.allocUpperString(c.temp(), try std.mem.concat(c.temp(), u8, &.{ first[0..first_len], second[0..second_len] }));
    }
    const len = if (first.len >= 2 and first[0] < 128 and first[1] < 128) 2 else first_len;
    return std.ascii.allocUpperString(c.temp(), first[0..len]);
}

pub fn projectBadge(c: *b.C, r: b.R, project: b.p.Project) !void {
    const ic = project.Icon orelse b.p.ProjectIcon{};
    const swatches = [_][4]u24{
        .{ 0xe3ebf9, 0x375d97, 0x28364c, 0xa6bce4 }, .{ 0xdff0e5, 0x326c4d, 0x273a32, 0x98cbae },
        .{ 0xede6f6, 0x6e4d96, 0x362d47, 0xc3b0df }, .{ 0xf6e7da, 0x984a2d, 0x3e3028, 0xe0ad8f },
        .{ 0xdfedf4, 0x35647c, 0x283a47, 0x98c8db }, .{ 0xf4e3ed, 0x8e416b, 0x402c3a, 0xdba9c4 },
        .{ 0xf6edd0, 0x795417, 0x3a3325, 0xdcc486 }, .{ 0xddefea, 0x2b685d, 0x293c3a, 0x97c9bd },
        .{ 0xf4dde1, 0x9b354b, 0x3e2a34, 0xe2a7b4 },
    };
    const keys = [_][]const u8{ "blue", "emerald", "violet", "orange", "cyan", "", "amber", "teal", "rose" };
    const label = std.mem.trim(u8, project.Name, " \t\r\n");
    var idx: usize = std.hash.Fnv1a_32.hash(try std.ascii.allocLowerString(c.temp(), label)) % 8;
    var rim: f32 = 0.14;
    for (keys, 0..) |color, i| if (color.len != 0 and std.ascii.eqlIgnoreCase(ic.color, color)) {
        idx = i;
        rim = 0.16;
        break;
    };
    const sw = swatches[idx];
    const bg = b.ui.theme.hex(if (c.palette.dark) sw[2] else sw[0]);
    const fg = b.ui.theme.hex(if (c.palette.dark) sw[3] else sw[1]);
    try c.border(r, r.h * 0.28, bg, b.ui.theme.withAlpha(fg, rim), 1);
    if (b.same(ic.kind, "lucide") and ic.name.len > 0) {
        const icon = std.meta.stringToEnum(w.IconId, ic.name) orelse .folder;
        try c.icon(icon, r.inset(.all(r.h * 0.21)), fg);
    } else {
        const letters = if (ic.text.len != 0) try std.ascii.allocUpperString(c.temp(), ic.text) else try projectLetters(c, label);
        try c.labelWeight(r, letters, r.h * 0.48, .bold, fg, true);
    }
}

const LaunchLayout = struct {
    width: f32,
    columns: usize,
    height: f32,

    fn init(s: *const b.WorkbenchState, stage_width: f32) LaunchLayout {
        const width = @min(760, @max(1, stage_width - 56));
        const cols: usize = if (width >= 660) 3 else 2;
        const header_h: f32 = if (width < 450) 84 else 44;
        const grid_h = b.num(6 / cols) * 88 - 10;
        return .{ .width = width, .columns = cols, .height = header_h + 18 + 48 + 18 + 26 + grid_h + (if (s.cli_tabs.len > 0) @as(f32, 36) else 0) };
    }
};

fn spawn(f: *b.Frame, kind: []const u8) !void {
    if (!f.store.connected) return;
    f.s.cli_agent = kind;
    try f.emit(.{ .cli_spawn = .{ .agent = kind, .prompt = try f.c.temp().dupe(u8, f.s.cli_prompt.text()), .project_id = f.launch_project.ID } });
    try f.s.cli_prompt.setText("");
    f.s.cli_composing = false;
    f.c.requestFrame();
}

const LaunchBand = struct {
    first: usize,
    clip: usize,

    fn start(c: *b.C) LaunchBand {
        return .{ .first = c.scene.items.items.len, .clip = c.scene.clips.items.len };
    }

    fn translate(band: LaunchBand, c: *b.C, clock: f32, start_at: f32, end_at: f32, offset: f32) void {
        if (clock >= end_at) return;
        const remaining = 1 - std.math.clamp((clock - start_at) / (end_at - start_at), 0, 1);
        c.scene.applyPoseAndOpacity(band.first, band.clip, 0, offset * remaining * remaining * remaining * c.scale, 1, 1, 0, 0, 1);
    }
};

fn launchpad(c: *b.C, _: usize, r: b.R) !void {
    const f = b.Frame.get(c);
    const s = f.s;
    const entrance = try c.memory(b.id("cli.launch.enter"));
    if (!entrance.flag or entrance.first + 1 < c.serial) {
        entrance.stamp = c.workbench_time;
        entrance.flag = true;
    }
    entrance.first = @intCast(c.serial);
    const clock: f32 = if (c.paused() or c.instant_transition) 1 else @floatCast(std.math.clamp((c.workbench_time - entrance.stamp) / 0.240, 0, 1));
    if (clock < 1) c.animate();
    const heading_band = LaunchBand.start(c);
    const layout = LaunchLayout.init(s, r.w);
    const width = layout.width;
    const x = r.x + (r.w - width) / 2;
    var y = r.y + 24 + @max(0, (r.h - 24 - 68 - layout.height) / 2);
    if (s.cli_tabs.len > 0) {
        const tab = activeTab(s) orelse s.cli_tabs[0];
        const label = try std.fmt.allocPrint(c.temp(), "{s} {s}", .{ s.tr("Back to", "返回"), b.fallback(tab.title, displayName(s, tab.agent_kind)) });
        if ((try w.button(c, b.id("cli.back"), rect(x, y, @min(width, 38 + try b.textWidth(c, label, 14, .medium)), 26), .{ .label = label, .leading = .arrow_left, .variant = .ghost })).clicked) try select(f, tab);
        y += 36;
    }
    const project = f.launch_project;
    const brand = rect(x, y + 6, 32, 32);
    if (project.Name.len == 0) try c.kephalMark(brand) else try projectBadge(c, brand, project);
    const title = if (project.Name.len == 0) s.tr("New Terminal", "新建终端") else if (s.language == .en)
        try std.fmt.allocPrint(c.temp(), "New Terminal in {s}", .{project.Name})
    else
        try std.fmt.allocPrint(c.temp(), "在 {s} 启动终端", .{project.Name});
    const compact = width < 450;
    const metadata_width = @min(width, 228);
    const title_w = @max(0, width - 43 - (if (compact) @as(f32, 0) else metadata_width + 12));
    try c.labelWeight(rect(x + 43, y, title_w, 24), title, 18.5, b.weight(650), c.palette.text, false);
    const path = rect(x + 43, y + 24, title_w, 20);
    if ((try c.control(b.id("cli.project"), path, true)).clicked) try f.emit(.open_project_picker);
    try c.labelStyled(path, b.fallback(project.Path, s.tr("Home directory (~) · Select project", "默认主目录 (~) · 点击选择项目")), .{ .px = 11, .mono = true, .color = c.palette.text_subtle });
    const metadata = rect(if (compact) x else x + width - metadata_width, if (compact) y + 52 else y + 8, metadata_width, 28);
    const host = b.fallback(s.cli_host_label, s.tr("Built-in", "内置终端"));
    const shell = b.fallback(s.cli_shell_label, s.tr("Default shell", "默认 Shell"));
    const hw = @min(metadata.w * 0.42, 18 + try b.textWidth(c, host, 11.5, .medium));
    const sw = @min(@max(0, metadata.w - hw - 38), 18 + try b.textWidth(c, shell, 11.5, .medium));
    var mx = metadata.right() - hw - sw - 38;
    for ([_][]const u8{ host, shell }, [_]f32{ hw, sw }, 0..) |name, item_w, i| {
        const item = rect(mx, metadata.y, item_w, 28);
        const hit = try c.control(w.childId(b.id("cli.metadata"), i), item, true);
        if (hit.clicked) try f.emit(.open_terminal_settings);
        try c.border(item, 8, if (hit.hovered) c.palette.surface_hover else c.palette.surface, c.palette.border_subtle, 1);
        try c.labelWeight(item.inset(.symmetric(6, 0)), name, 11.5, .medium, c.palette.text_muted, true);
        mx += item_w + 5;
    }
    if ((try w.iconButton(c, b.id("cli.settings"), rect(mx, metadata.y, 28, 28), .settings, .{ .tooltip = s.tr("Terminal settings", "终端设置") })).clicked) try f.emit(.open_terminal_settings);
    y += (if (compact) @as(f32, 84) else 44) + 18;
    heading_band.translate(c, clock, 0, 0.54, 8);
    const prompt_band = LaunchBand.start(c);
    const bar = rect(x, y, width, 48);
    try b.ui.glass.paintFloatingGlass(c, bar, 12, c.layout.focused == b.id("cli.prompt"));
    const target = shortName(s, s.cli_agent);
    const tw = @min(width * 0.42, 56 + try b.textWidth(c, target, 12, .medium));
    const selector = rect(x + 8, y + 8, tw, 32);
    const target_key = b.id("cli.target");
    var open = (try c.memory(target_key)).flag;
    const sel_hit = try c.control(target_key, selector, true);
    if (sel_hit.clicked) open = !open;
    try c.border(selector, 8, if (sel_hit.hovered or open) c.palette.surface_hover else c.palette.surface_raised, if (sel_hit.hovered or open) c.palette.border_strong else c.palette.border_subtle, 1);
    try mark(c, s.cli_agent, rect(selector.x + 9, selector.y + 8.75, 14.5, 14.5), false);
    try c.labelWeight(rect(selector.x + 29.5, selector.y, @max(0, selector.w - 56), 32), target, 12, .medium, c.palette.text, false);
    try c.icon(.chevron_down, rect(selector.right() - 20.5, selector.y + 10.25, 11.5, 11.5), c.palette.text_subtle);
    const has_draft = std.mem.trim(u8, s.cli_prompt.text(), " \t\r\n").len != 0;
    const launch_label = if (has_draft) s.tr("Send ↵", "发送启动 ↵") else s.tr("Open ↵", "打开终端 ↵");
    const launch_w = @min(width * 0.36, @max(@as(f32, 95), 45 + try b.textWidth(c, launch_label, 12.5, .medium)));
    const launch = rect(bar.right() - 7 - launch_w, y + 9, launch_w, 30);
    const launch_hit = try w.button(c, b.id("cli.launch"), launch, .{ .label = launch_label, .leading = .play, .variant = .primary, .disabled = !f.store.connected });
    const end = if (has_draft) launch.x - 38 else launch.x - 8;
    if (has_draft) {
        if ((try w.iconButton(c, b.id("cli.clear"), rect(launch.x - 30, y + 13, 22, 22), .x, .{ .tooltip = s.tr("Clear", "清空") })).clicked) try s.cli_prompt.setText("");
    }
    const placeholder = if (s.language == .en) try std.fmt.allocPrint(c.temp(), "Initial prompt for {s} (Enter to launch, or leave empty)…", .{target}) else try std.fmt.allocPrint(c.temp(), "输入给 {s} 的首条指令回车启动，或留空直接按 Enter 打开终端…", .{target});
    const input = try w.textInput(c, b.id("cli.prompt"), rect(selector.right() + 2, y + 7, @max(1, end - selector.right() - 2), 34), &s.cli_prompt, .{ .font = .{ .px = 13 }, .borderless = true, .placeholder = placeholder });
    if (input.submitted or launch_hit.clicked) try spawn(f, s.cli_agent);
    y += 48 + 18;
    prompt_band.translate(c, clock, 0.16, 0.78, 10);
    const grid_band = LaunchBand.start(c);
    const shortcuts = if (@import("builtin").os.tag == .macos) s.tr("⌘N New · ⌘D Split", "⌘N 新建 · ⌘D 分屏") else s.tr("Ctrl+N New · Ctrl+Shift+D Split", "Ctrl+N 新建 · Ctrl+Shift+D 分屏");
    const shortcuts_w: f32 = if (width > 460) 210 else 0;
    try c.labelWeight(rect(x + 2, y, @max(0, width - shortcuts_w - 4), 16), s.tr("Quick Launch · Click any card to open terminal", "快速启动 · 点击即开终端"), 11.5, .medium, c.palette.text_subtle, false);
    if (shortcuts_w > 0) try c.labelStyled(rect(x + width - shortcuts_w - 2, y, shortcuts_w, 16), shortcuts, .{ .px = 10.5, .mono = true, .align_x = .right, .color = c.palette.text_subtle });
    y += 26;
    const cw = (width - 10 * b.num(layout.columns - 1)) / b.num(layout.columns);
    const desc = [_][]const u8{ s.tr("Architecture & deep implementation", "主力架构设计与深度代码实现"), s.tr("Sandboxed execution & testing", "沙盒执行验证与自动化测试"), s.tr("Multimodal & global task planning", "多模态协作与全局任务规划"), s.tr("Minimal extensible multi-model agent", "多模型可扩展极简编码代理"), s.tr("Resident multiplexed Rust agent", "Rust 常驻多路复用代理"), s.tr("Native interactive login shell", "原生交互式命令行环境") };
    for (launch_order, desc, 0..) |kind, explanation, i| {
        const card = rect(x + b.num(i % layout.columns) * (cw + 10), y + b.num(i / layout.columns) * 88, cw, 78);
        const hit = try c.control(b.keyId(b.id("cli.agent"), kind), card, f.store.connected);
        if (hit.clicked) try spawn(f, kind);
        const selected = b.same(kind, s.cli_agent);
        const rim = if (hit.hovered or selected) b.ui.theme.withAlpha(c.palette.accent, if (hit.hovered) 0.55 else 0.32) else c.palette.border_subtle;
        try c.border(card, 11, if (selected or hit.hovered) c.palette.surface_raised else c.palette.surface, rim, 1);
        try mark(c, kind, rect(card.x + 14, card.y + 13, launch_tile_size, launch_tile_size), true);
        const hint = if (selected) s.tr("Target", "当前目标") else commandHint(s, kind);
        const hw_hint = @min(cw * 0.30, 12 + try b.textWidth(c, hint, 10, .medium));
        try c.labelWeight(rect(card.x + 51, card.y + 13, @max(0, cw - hw_hint - 74), 28), displayName(s, kind), 13, .medium, c.palette.text, false);
        try c.labelStyled(rect(card.right() - hw_hint - 14, card.y + 17, hw_hint, 19), hint, .{ .px = 10, .mono = !selected, .color = if (selected) c.palette.accent else c.palette.text_subtle, .align_x = .right });
        try c.label(rect(card.x + 14, card.y + 49, @max(0, cw - 28), 16), explanation, 11.5, c.palette.text_muted, false);
    }
    grid_band.translate(c, clock, 0.30, 1, 12);
    (try c.memory(target_key)).flag = open;
    _ = try w.popover(c, b.id("cli.target.menu"), selector, .{ .w = 268, .h = 226 }, &open, targetMenu);
    if (!open) (try c.memory(target_key)).flag = false;
}

/// Agent rows of the launchpad target menu and of the terminal "+" menu.
/// Returns the kind of the clicked row.
fn agentRows(c: *b.C, r: b.R, title: []const u8, option_id: u64, rows: []const []const u8, selected: []const u8) !?[]const u8 {
    const f = b.Frame.get(c);
    try c.labelWeight(rect(r.x + 10, r.y + 5, r.w - 20, 22), title, 11, .medium, c.palette.text_subtle, false);
    var hover_rel: ?b.R = null;
    for (rows, 0..) |kind, i| {
        if (c.hovered == b.keyId(option_id, kind)) {
            hover_rel = rect(6, 30 + b.num(i) * 32, r.w - 12, 31);
            break;
        }
    }
    const hl = try c.slidingHighlight(b.keyId(option_id, "hl"), hover_rel, c.focus_visible);
    if (hl.alpha > 0.01 and !hl.r.isEmpty()) {
        const hl_r = rect(r.x + hl.r.x, r.y + hl.r.y, hl.r.w, hl.r.h);
        try c.box(hl_r, 8, b.ui.theme.withAlpha(c.palette.surface_hover, c.palette.surface_hover[3] * hl.alpha));
    }
    var picked: ?[]const u8 = null;
    for (rows, 0..) |kind, i| {
        const row = rect(r.x + 6, r.y + 30 + b.num(i) * 32, r.w - 12, 31);
        const hit = try c.control(b.keyId(option_id, kind), row, true);
        try mark(c, kind, rect(row.x + 8, row.y + 7, 17, 17), false);
        try c.labelWeight(rect(row.x + 34, row.y, row.w - 65, row.h), displayName(f.s, kind), 12.5, .medium, c.palette.text, false);
        if (b.same(selected, kind)) try c.icon(.check, rect(row.right() - 22, row.y + 9, 13, 13), c.palette.accent);
        if (hit.clicked) picked = kind;
    }
    return picked;
}

fn targetMenu(c: *b.C, r: b.R) !void {
    const f = b.Frame.get(c);
    if (try agentRows(c, r, f.s.tr("Target CLI Agent", "选择命令行目标"), b.id("cli.target.option"), &launch_order, f.s.cli_agent)) |kind| {
        f.s.cli_agent = kind;
        (try c.memory(b.id("cli.target"))).flag = false;
        c.requestFrame();
    }
}

/// Rows of the terminal "+" menu: Local Shell, then each runtime that the probe reports as available.
fn spawnKinds(f: *b.Frame) ![]const []const u8 {
    var rows: std.ArrayList([]const u8) = .empty;
    try rows.append(f.c.temp(), "shell");
    for (model_catalog.runtime_order) |id| {
        for (f.s.runtimes) |rt| if (rt.Available and b.same(model_catalog.runtimeID(rt), id)) {
            try rows.append(f.c.temp(), id);
            break;
        };
    }
    return rows.items;
}

/// The "+" menu of the terminal surface. A row starts that harness at once, without the launchpad.
fn spawnMenu(c: *b.C, r: b.R) !void {
    const f = b.Frame.get(c);
    if (try agentRows(c, r, f.s.tr("New session", "新建会话"), b.id("cli.spawn.option"), try spawnKinds(f), "")) |kind| {
        (try c.memory(b.id("cli.spawn"))).flag = false;
        try f.emit(.{ .cli_spawn = .{ .agent = kind, .prompt = "", .project_id = f.s.surface.spawnProject(f.launch_project.ID) } });
        c.requestFrame();
    }
}

fn terminal(f: *b.Frame, pane: b.R, tab: b.CliTab) !void {
    const c = f.c;
    const s = f.s;
    const head = rect(pane.x, pane.y, pane.w, @min(40, pane.h));
    try c.box(head, 0, b.ui.theme.withAlpha(c.palette.toolbar, 0.5));
    try c.divider(rect(head.x, head.bottom() - 1, head.w, 1));
    var edge = head.right() - 8;
    const show_reopen = !tab.live or tab.exited;
    const btn_sz: f32 = w.ControlMetrics.compact;
    const btn_y = head.y + (head.h - btn_sz) / 2;
    {
        edge -= btn_sz;
        const close_r = rect(edge, btn_y, btn_sz, btn_sz);
        const ch = try c.control(b.id("cli.close"), close_r, true);
        const press = try w.ButtonPress.begin(c, b.id("cli.close"), ch);
        defer press.apply(c, close_r);
        press.trackPointer(c, close_r);
        try b.ui.glass.paintHoverLiquidButton(c, close_r, w.ControlMetrics.radius(close_r.h), .danger, ch.hovered, ch.pressed, ch.focused, false, false, press.hover, press.lean(c, close_r), std.math.clamp(press.amount, 0, 1), press.light);
        try c.icon(.x, rect(close_r.x + (close_r.w - 13.5) / 2, close_r.y + (close_r.h - 13.5) / 2, 13.5, 13.5), if (ch.hovered or ch.pressed) c.palette.danger else c.palette.icon_muted);
        if (ch.clicked) try f.emit(.{ .cli_close_tab = tab.block_id });
        edge -= w.ControlMetrics.glass_gap;
    }
    {
        edge -= btn_sz;
        const set_r = rect(edge, btn_y, btn_sz, btn_sz);
        if ((try w.iconButton(c, b.id("cli.settings"), set_r, .sliders_horizontal, .{ .tooltip = s.tr("Terminal settings", "终端设置"), .icon_size = 14 })).clicked) {
            try f.emit(.open_terminal_settings);
        }
        edge -= w.ControlMetrics.glass_gap;
    }
    if (show_reopen) {
        edge -= btn_sz;
        const re_r = rect(edge, btn_y, btn_sz, btn_sz);
        if ((try w.iconButton(c, b.id("cli.reopen"), re_r, .refresh, .{ .tooltip = s.tr("Reopen", "重新打开"), .icon_size = 14 })).clicked) {
            try f.emit(.{ .cli_reopen_tab = tab.block_id });
        }
        edge -= w.ControlMetrics.glass_gap;
    }
    {
        edge -= btn_sz;
        const new_r = rect(edge, btn_y, btn_sz, btn_sz);
        if (s.surface.chrome().launchpad) {
            if ((try w.iconButton(c, b.id("cli.new"), new_r, .plus, .{ .tooltip = s.tr("New terminal", "新建终端"), .icon_size = 14 })).clicked) {
                try newSession(f);
            }
        } else {
            // The terminal surface has no launchpad, so "+" opens the target rows as a menu.
            const spawn_key = b.id("cli.spawn");
            var open = (try c.memory(spawn_key)).flag;
            if ((try w.iconButton(c, b.id("cli.new"), new_r, .plus, .{ .tooltip = s.tr("New session", "新建会话"), .icon_size = 14 })).clicked) {
                open = !open;
                // Terminal mode sends no early probe, so the first open asks for the runtime list.
                if (open and s.runtimes.len == 0) try f.emit(.{ .invoke_host_command = .{ .action = "refresh_runtimes" } });
            }
            (try c.memory(spawn_key)).flag = open;
            const menu_h = 34 + b.num((try spawnKinds(f)).len) * 32;
            _ = try w.popover(c, b.id("cli.spawn.menu"), new_r, .{ .w = 268, .h = menu_h, .align_end = true }, &open, spawnMenu);
            if (!open) (try c.memory(spawn_key)).flag = false;
        }
        edge -= 6;
    }
    const cy = head.y + head.h / 2;
    const dot = tab.program_status_color orelse if (tab.live and !tab.exited) c.palette.success else b.ui.theme.withAlpha(c.palette.text_subtle, 0.55);
    try c.box(rect(head.x + 10, cy - 3.25, 6.5, 6.5), 3.25, dot);
    const icon_kind = effectiveAgentKind(tab);
    try mark(c, icon_kind, rect(head.x + 23.5, cy - 6.75, 13.5, 13.5), false);
    var x = head.x + 44;
    const host = b.fallback(tab.host_label, if (b.same(tab.host_kind, "builtin")) s.tr("Built-in", "内置终端") else tab.host_kind);
    const shell = tab.shell_label;
    const hw = try b.textWidth(c, host, 11, .medium);
    var shell_line = try c.text.layoutLines(c.temp(), shell, .{ .px = 11 * c.scale, .mono = true, .weight = b.weight(520) }, 0, .none, false);
    defer shell_line.deinit();
    const sw = @ceil(shell_line.metrics.width / c.scale);
    const middle = host.len > 0 and shell.len > 0;
    const dw: f32 = if (middle) try b.textWidth(c, "·", 11, .regular) else 0;
    const meta_width = hw + sw + (if (middle) dw + 10 else 0);
    const available = @max(0, edge - x - 6);
    const show_meta = meta_width > 0 and available > 60 + meta_width;
    const title = b.fallback(tab.title, displayName(s, icon_kind));
    const tw = @min(@max(0, available - (if (show_meta) 15 + meta_width else 0)), try b.textWidth(c, title, 12.5, .medium));
    try c.labelWeight(rect(x, head.y, tw, head.h), title, 12.5, .medium, c.palette.text, false);
    x += tw + 7;
    if (show_meta) {
        try c.divider(rect(x, cy - 5.5, 1, 11));
        x += 8;
        if (host.len != 0) {
            try c.labelWeight(rect(x, head.y, hw, head.h), host, 11, .medium, c.palette.text_subtle, false);
            x += hw;
        }
        if (middle) {
            try c.label(rect(x + 5, head.y, dw, head.h), "·", 11, b.ui.theme.withAlpha(c.palette.text_subtle, 0.65), false);
            x += 10 + dw;
        }
        if (shell.len != 0) try c.labelStyled(rect(x, head.y, sw, head.h), shell, .{ .px = 11, .mono = true, .weight = b.weight(520), .color = c.palette.text_subtle });
    }
    if (s.cli_composing) return;
    s.cli_terminal_rect = rect(pane.x, head.bottom(), pane.w, @max(0, pane.bottom() - head.bottom()));
    try c.border(s.cli_terminal_rect, 0, b.ui.theme.withAlpha(c.palette.code_bg, 0.22), c.palette.border_subtle, 1 / c.scale);
}

pub fn paint(f: *b.Frame, pane: b.R) !void {
    if (!f.s.surface.chrome().launchpad) {
        if (activeTab(f.s)) |tab| return terminal(f, pane, tab);
        return emptyState(f, pane);
    }
    if (!f.s.cli_composing) if (activeTab(f.s)) |tab| return terminal(f, pane, tab);
    const list = &f.s.cli_launch_list;
    if (list.itemCount() == 0) try list.setItemCount(1);
    list.updateItemHeight(0, @max(pane.h, @max(460, LaunchLayout.init(f.s, pane.w).height + 24 + 68)));
    try w.virtualListView(f.c, b.id("cli.launchpad"), pane, list, 1, launchpad);
}

/// The terminal surface with no session. The card offers a new shell; a shell never starts by itself here.
fn emptyState(f: *b.Frame, pane: b.R) !void {
    const c = f.c;
    const s = f.s;
    const p = c.palette;
    const width = @min(390, @max(0, pane.w - 32));
    const height: f32 = 172;
    if (width < 160 or pane.h < height) return;
    const card = rect(pane.x + (pane.w - width) / 2, pane.y + (pane.h - height) / 2, width, height);
    try c.border(card, 14, b.ui.glass.glassCardFill(p), b.ui.glass.glassCardBorder(p), 1);
    const badge = rect(card.x + (width - 40) / 2, card.y + 18, 40, 40);
    try c.border(badge, 12, p.accent_surface, p.border_subtle, 1);
    try c.icon(.terminal, badge.inset(.all(10)), p.accent);
    try c.labelWeight(rect(card.x + 8, card.y + 66, width - 16, 24), s.tr("No terminal session", "没有终端会话"), 16, .semibold, p.text, true);
    try c.labelStyled(rect(card.x + 10, card.y + 92, width - 20, 20), s.tr("A new shell starts in your home directory.", "新的 Shell 在主目录中启动。"), .{ .px = 12, .align_x = .center, .color = p.text_muted, .ellipsis = true });
    const bw = (width - 40) / 2;
    const open_r = rect(card.x + 16, card.bottom() - 46, bw, 30);
    if ((try w.button(c, b.id("cli.empty.open"), open_r, .{ .label = if (s.cli_starting) s.tr("Starting…", "正在启动…") else s.tr("Open terminal", "打开终端"), .variant = .primary, .leading = .terminal, .disabled = !f.store.connected or s.cli_starting })).clicked)
        try f.emit(.{ .cli_spawn = .{ .agent = "shell", .prompt = "", .project_id = s.surface.spawnProject(f.launch_project.ID) } });
    if ((try w.button(c, b.id("cli.empty.settings"), rect(open_r.right() + 8, open_r.y, bw, 30), .{ .label = s.tr("Terminal settings", "终端设置"), .variant = .ghost })).clicked)
        try f.emit(.open_terminal_settings);
}

test "launchpad column width and quick-launch wrap respect reference breakpoints" {
    var state = try b.WorkbenchState.init(std.testing.allocator);
    defer state.deinit();
    try std.testing.expectEqual(@as(f32, 760), LaunchLayout.init(&state, 1200).width);
    try std.testing.expectEqual(@as(usize, 3), LaunchLayout.init(&state, 716).columns);
    try std.testing.expectEqual(@as(usize, 2), LaunchLayout.init(&state, 715).columns);
    try std.testing.expectEqual(@as(f32, 344), LaunchLayout.init(&state, 400).width);
    try std.testing.expectEqualStrings("shell", effectiveAgentKind(.{ .agent_kind = "shell", .live_agent = "" }));
    try std.testing.expectEqualStrings("claude", effectiveAgentKind(.{ .agent_kind = "shell", .live_agent = "claude" }));
    try std.testing.expectEqualStrings("opencode", effectiveAgentKind(.{ .agent_kind = "shell", .live_agent = "opencode" }));
    try std.testing.expectEqualStrings("codex", effectiveAgentKind(.{ .agent_kind = "codex", .live_agent = "" }));
}
