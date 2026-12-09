const std = @import("std");
const b = @import("mod.zig");
const rect = b.rect;
const w = b.w;
const kinds = [_][]const u8{ "shell", "claude", "codex", "agy", "dim", "pi" };

pub fn displayName(s: *const b.WorkbenchState, kind: []const u8) []const u8 {
    const names = [_][]const u8{ s.tr("Local Shell", "本地终端 (Shell)"), "Claude Code", "OpenAI Codex", "Antigravity (AGY)", "DimAgent", "Pi" };
    for (kinds, names) |k, n| if (b.same(k, kind)) return n;
    return if (b.same(kind, "antigravity")) names[3] else names[0];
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

pub fn prepareTabGlide(f: *b.Frame, list_r: b.R) void {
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
    s.cli_glide_row_index = active_idx;
    s.cli_glide_list_rect = list_r;
    s.cli_glide_painted = false;
}

pub fn paintTabGlideIfNeeded(f: *b.Frame) !void {
    const s = &f.s.side;
    if (s.cli_glide_painted) return;
    s.cli_glide_painted = true;
    const c = f.c;
    const list = &f.s.cli_tab_list;
    const list_r = s.cli_glide_list_rect;
    if (list_r.isEmpty()) return;

    const scroll_dy = list.scroll_y - s.cli_glide_last_scroll;
    s.cli_glide_last_scroll = list.scroll_y;
    const y_id = b.id("cli.tab.sel.y");
    const h_id = b.id("cli.tab.sel.h");
    if (scroll_dy != 0) {
        const ym = try c.memory(y_id);
        if (ym.spring) |*sp| {
            sp.value -= scroll_dy;
            sp.target -= scroll_dy;
        }
        s.cli_glide_last_y -= @floatCast(scroll_dy);
    }

    const has_target = s.cli_glide_row_index != null;
    const alpha_val = try c.tweenFade(b.id("cli.tab.sel.alpha"), if (has_target) 1.0 else 0.0, 0.15, .softEase);
    var pill_y = s.cli_glide_last_y;
    var pill_h = s.cli_glide_last_h;
    if (s.cli_glide_row_index) |idx| {
        const target_y: f32 = list_r.y + @as(f32, @floatCast(list.rowOffset(idx) - list.scroll_y)) + 2.0;
        const target_h: f32 = @max(10, @as(f32, @floatCast(list.rowHeight(idx))) - 4.0);
        if (!s.cli_glide_tracked or alpha_val <= 0.01) {
            (try c.memory(y_id)).spring = b.core.motion.Spring.fromDurationBounce(target_y, 0.26, 0.08, 0.25);
            (try c.memory(h_id)).spring = b.core.motion.Spring.fromDurationBounce(target_h, 0.26, 0.08, 0.25);
            s.cli_glide_tracked = true;
        }
        pill_y = try c.springWith(y_id, 0.26, 0.08, 0.25, target_y);
        pill_h = try c.springWith(h_id, 0.26, 0.08, 0.25, target_h);
        s.cli_glide_last_y = pill_y;
        s.cli_glide_last_h = pill_h;
    } else if (alpha_val <= 0.01) {
        s.cli_glide_tracked = false;
    }
    if (alpha_val > 0.01 and pill_h > 10) {
        const inset_x: f32 = if (list_r.w < 60) 1 else 5;
        const pill_r = rect(list_r.x + inset_x, pill_y, @max(0, list_r.w - 2 * inset_x), pill_h);
        if (pill_r.bottom() >= list_r.y and pill_r.y <= list_r.bottom()) {
            try b.ui.glass.paintLiquidActivePill(c, pill_r, 8.5, alpha_val);
        }
    }
}

pub fn tabRow(c: *b.C, i: usize, r: b.R) !void {
    const f = b.Frame.get(c);
    const tab = f.s.cli_tabs[i];
    const area = r.inset(.symmetric(if (r.w < 60) 1 else 5, 2));
    const key = b.keyId(b.id("cli.tab"), tab.block_id);
    const hit = try c.control(key, area, true);
    if (hit.clicked) try select(f, tab);
    const selected = b.same(tab.block_id, f.s.active_cli_block) and !f.s.cli_composing and f.s.mode == .chat;
    if (selected) {
        if (!f.s.side.cli_glide_painted) try b.ui.glass.paintLiquidActivePill(c, area, 8.5, 1);
    } else if (hit.hovered or hit.focused) {
        try c.box(area, 8.5, c.palette.sidebar_row_hover);
    }
    try mark(c, tab.agent_kind, rect(area.x + 9, area.y + 11, 20, 20), false);
    const dot = if (tab.live and !tab.exited) c.palette.success else c.palette.text_subtle;
    if (r.w < 60) {
        try c.box(rect(area.right() - 10, area.y + 26, 6, 6), 3, dot);
        return;
    }
    try c.labelWeight(rect(area.x + 38, area.y + 2, area.w - 69, 21), b.fallback(tab.title, displayName(f.s, tab.agent_kind)), 13, .medium, c.palette.text, false);
    try c.label(rect(area.x + 38, area.y + 22, area.w - 69, 17), tab.cwd, 11, c.palette.text_subtle, false);
    const close = rect(area.right() - 26, area.y + 9, 24, 24);
    const close_key = b.keyId(key, "close");
    if ((area.contains(c.pointer) and c.layout.focus_trap == null) or hit.focused or c.layout.focused == close_key) {
        if ((try w.iconButton(c, close_key, close, .x, .{ .tooltip = f.s.tr("Close", "关闭") })).clicked) try f.emit(.{ .cli_close_tab = tab.block_id });
    } else try c.box(rect(close.x + 9, close.y + 9, 6, 6), 3, dot);
}

const LaunchLayout = struct {
    width: f32,
    columns: usize,
    height: f32,

    fn init(s: *const b.WorkbenchState, w_pane: f32) LaunchLayout {
        const width = @min(740, @max(1, w_pane - (if (w_pane < 400) @as(f32, 24) else 48)));
        const cols: usize = if (width >= 590) 3 else if (width >= 360) 2 else 1;
        const context_h: f32 = if (width < 420) 62 else 30;
        return .{ .width = width, .columns = cols, .height = 100 + b.num(6 / cols) * 72 + context_h + 126 + (if (s.cli_tabs.len > 0) @as(f32, 36) else 0) };
    }
};

fn pill(c: *b.C, bounds: b.R, label: []const u8) !void {
    try c.box(bounds, bounds.h / 2, c.palette.surface_raised);
    try c.labelWeight(bounds.inset(.symmetric(6, 0)), label, 11.5, .medium, c.palette.text_muted, true);
}

fn launchpad(c: *b.C, _: usize, r: b.R) !void {
    const f = b.Frame.get(c);
    const s = f.s;
    const layout = LaunchLayout.init(s, r.w);
    const width = layout.width;
    const x = r.x + (r.w - width) / 2;
    var y = r.y + @max(12, (r.h - layout.height) / 2);
    if (s.cli_tabs.len > 0) {
        const tab = activeTab(s) orelse s.cli_tabs[0];
        const label = try std.fmt.allocPrint(c.temp(), "{s} {s}", .{ s.tr("Back to", "返回"), b.fallback(tab.title, displayName(s, tab.agent_kind)) });
        if ((try w.button(c, b.id("cli.back"), rect(x, y, @min(width, 38 + try b.textWidth(c, label, 14, .medium)), 28), .{ .label = label, .leading = .arrow_left, .variant = .ghost })).clicked) try select(f, tab);
        y += 36;
    }
    const project = b.fallback(f.project.Name, s.tr("Project", "项目"));
    try w.badge(c, rect(x, y, @min(width, 20 + try b.textWidth(c, project, 11, .medium)), 20), project, .neutral);
    try c.labelWeight(rect(x, y + 23, width, 39), s.tr("New CLI Session", "新建 CLI 终端会话"), 27, .semibold, c.palette.text, false);
    try c.label(rect(x, y + 63, width, 20), f.project.Path, 12.5, c.palette.text_muted, false);
    y += 100;
    const enter_mem = try c.memory(b.id("cli.launchpad.enter"));
    if (!enter_mem.flag) {
        enter_mem.flag = true;
        enter_mem.stamp = if (c.scheduler.reduce_motion or c.instant_transition or c.serial <= 1) c.now - 10.0 else c.now;
    }
    const raw_frac: f32 = if (c.scheduler.reduce_motion or c.instant_transition)
        1.0
    else
        @floatCast(std.math.clamp((c.now - enter_mem.stamp) / 0.260, 0.0, 1.0));
    if (raw_frac < 1.0 and !c.paused()) c.animate();

    const cw = (width - 8 * b.num(layout.columns - 1)) / b.num(layout.columns);
    for (kinds, 0..) |kind, i| {
        const card = rect(x + b.num(i % layout.columns) * (cw + 8), y + b.num(i / layout.columns) * 72, cw, 64);
        const v = try c.control(b.keyId(b.id("cli.agent"), kind), card, true);
        if (v.clicked) {
            s.cli_agent = kind;
            c.requestFrame();
        }
        const card_first_item = c.scene.items.items.len;
        const card_first_clip = c.scene.clips.items.len;
        const selected = b.same(kind, s.cli_agent);
        if (selected) {
            try b.ui.glass.paintLiquidActivePill(c, card, 10, 1);
            try c.border(card, 10, .{ 0, 0, 0, 0 }, b.ui.theme.withAlpha(c.palette.accent, 0.65), 1);
        } else try c.border(card, 10, if (v.hovered or v.focused) c.palette.surface_hover else c.palette.surface, c.palette.border_subtle, 1);
        try mark(c, kind, rect(card.x + 12, card.y + 18, 28, 28), true);
        try c.labelWeight(rect(card.x + 49, card.y + 9, cw - 63, 22), displayName(s, kind), 13, .semibold, c.palette.text, false);
        try c.labelStyled(rect(card.x + 49, card.y + 32, cw - 58, 18), commandHint(s, kind), .{ .px = 11.5, .mono = true, .color = c.palette.text_muted });
        if (selected) {
            const check = rect(card.right() - 16, card.y + 6, 11, 11);
            try c.box(check, 6, c.palette.accent);
            try c.icon(.check, check.inset(.all(1)), c.palette.primary_fg);
        }
        if (raw_frac < 1.0) {
            const start_f = 0.06 * b.num(i);
            const end_f = @min(1.0, start_f + 0.65);
            const u = std.math.clamp((raw_frac - start_f) / (end_f - start_f), 0.0, 1.0);
            const card_p: f32 = @floatCast(b.core.motion.Easing.sample(.easeOutCubic, u));
            if (card_p < 0.999) {
                const ty = (1.0 - card_p) * 10.0 * c.scale;
                const sc = 0.96 + 0.04 * card_p;
                c.scene.applyPoseAndOpacity(card_first_item, card_first_clip, 0, ty, sc, sc, (card.x + card.w * 0.5) * c.scale, (card.y + card.h * 0.5) * c.scale, card_p);
            }
        }
    }
    y += b.num(6 / layout.columns) * 72;
    const host = try std.fmt.allocPrint(c.temp(), "{s}: {s}", .{ s.tr("Host", "托管宿主"), b.fallback(s.cli_host_label, s.tr("Built-in terminal", "内置终端")) });
    const shell = try std.fmt.allocPrint(c.temp(), "Shell: {s}", .{b.fallback(s.cli_shell_label, s.tr("Default shell", "默认 Shell"))});
    const compact = width < 420;
    const avail = if (compact) width else width - 120;
    const hw = @min(avail * 0.54, 14 + try b.textWidth(c, host, 11.5, .medium));
    const sw = @min(avail - hw - 5, 14 + try b.textWidth(c, shell, 11.5, .medium));
    try pill(c, rect(x, y, hw, 24), host);
    try pill(c, rect(x + hw + 5, y, sw, 24), shell);
    if (compact) y += 32;
    if ((try w.button(c, b.id("cli.settings"), rect(if (compact) x else x + width - 112, y - 2, 112, 28), .{ .label = s.tr("Settings", "终端配置"), .leading = .settings, .variant = .ghost })).clicked) try f.emit(.open_terminal_settings);
    y += 36;
    const capsule = rect(x, y, width, 106);
    try b.ui.glass.paintFloatingGlass(c, capsule, 14, true);
    _ = try w.textArea(c, b.id("cli.prompt"), rect(x + 7, y + 6, width - 14, 53), &s.cli_prompt, .{ .borderless = true, .placeholder = s.tr("Enter an initial prompt, or launch an empty terminal…", "输入初始任务提示词（可选），或直接启动空白终端…") });
    if ((try w.button(c, b.id("cli.launch"), rect(capsule.right() - 110, capsule.bottom() - 39, 100, 30), .{ .label = s.tr("Launch", "启动终端"), .leading = .terminal, .variant = .primary })).clicked) {
        try f.emit(.{ .cli_spawn = .{ .agent = s.cli_agent, .prompt = try c.temp().dupe(u8, s.cli_prompt.text()), .project_id = f.store.active_project } });
        try s.cli_prompt.setText("");
        s.cli_composing = false;
        c.requestFrame();
    }
}

fn terminal(f: *b.Frame, pane: b.R, tab: b.CliTab) !void {
    const c = f.c;
    const s = f.s;
    const head = rect(pane.x, pane.y, pane.w, @min(38, pane.h));
    try c.box(head, 0, b.ui.theme.withAlpha(c.palette.toolbar, 0.5));
    try c.box(rect(head.x, head.bottom() - 1, head.w, 1), 0, c.palette.border_subtle);
    var edge = head.right() - 6;
    const compact = head.w < 660;
    const labels = [_][]const u8{ s.tr("Close", "关闭"), s.tr("Terminal settings", "终端设置"), s.tr("Reopen", "重新打开"), s.tr("New", "新建") };
    const ids = [_]u64{ b.id("cli.close"), b.id("cli.settings"), b.id("cli.reopen"), b.id("cli.new") };
    for (labels, ids, [_]w.IconId{ .x, .settings, .refresh, .plus }, 0..) |label, id, icon, i| {
        const width = if (compact) @min(29, head.w / 7) else 41 + try b.textWidth(c, label, 14, .medium);
        edge -= width;
        const r = rect(edge, head.y + 5, width, 27);
        const hit = if (compact) try w.iconButton(c, id, r, icon, .{ .tooltip = label }) else try w.button(c, id, r, .{ .label = label, .leading = icon, .variant = .ghost });
        if (hit.clicked) switch (i) {
            0 => try f.emit(.{ .cli_close_tab = tab.block_id }),
            1 => try f.emit(.open_terminal_settings),
            2 => try f.emit(.{ .cli_reopen_tab = tab.block_id }),
            else => try newSession(f),
        };
    }
    try mark(c, tab.agent_kind, rect(head.x + 10, head.y + 10, 18, 18), false);
    var x = head.x + 35;
    const available = @max(0, edge - x - 8);
    const title = b.fallback(tab.title, displayName(s, tab.agent_kind));
    const tw = @min(if (available > 150) available * 0.50 else available - 12, 2 + try b.textWidth(c, title, 13, .semibold));
    try c.labelWeight(rect(x, head.y, @max(0, tw), 38), title, 13, .semibold, c.palette.text, false);
    x += @max(0, tw) + 6;
    const host = b.fallback(tab.host_label, if (b.same(tab.host_kind, "tern")) "Tern" else if (b.same(tab.host_kind, "builtin") or tab.host_kind.len == 0) s.tr("Built-in", "内置终端") else s.tr("External terminal", "外部终端"));
    const hw = 14 + try b.textWidth(c, host, 11.5, .medium);
    const status_width: f32 = if (tab.exited) 52 else 10;
    const cw = @min(edge - x - hw - status_width - 16, 14 + try b.textWidth(c, tab.cwd, 11.5, .medium));
    if (tab.cwd.len > 0 and cw > 36) {
        try pill(c, rect(x, head.y + 8, cw, 21), tab.cwd);
        x += cw + 5;
    }
    if (edge - x > hw + status_width + 5) {
        try pill(c, rect(x, head.y + 8, hw, 21), host);
        x += hw + 5;
    }
    if (tab.exited and edge - x >= 48) try w.badge(c, rect(x, head.y + 9, 48, 20), s.tr("Exited", "已退出"), .neutral) else try c.box(rect(x, head.y + 16, 6, 6), 3, if (tab.live and !tab.exited) c.palette.success else c.palette.text_subtle);
    if (s.cli_composing) return;
    s.cli_terminal_rect = rect(pane.x, head.bottom(), pane.w, @max(0, pane.bottom() - head.bottom()));
    try c.border(s.cli_terminal_rect, 0, b.ui.theme.withAlpha(c.palette.code_bg, 0.22), c.palette.border_subtle, 1 / c.scale);
}

pub fn paint(f: *b.Frame, pane: b.R) !void {
    if (!f.s.cli_composing) if (activeTab(f.s)) |tab| return terminal(f, pane, tab);
    const list = &f.s.cli_launch_list;
    if (list.itemCount() == 0) try list.setItemCount(1);
    list.updateItemHeight(0, @max(pane.h, LaunchLayout.init(f.s, pane.w).height + 24));
    try w.virtualListView(f.c, b.id("cli.launchpad"), pane, list, 1, launchpad);
}
