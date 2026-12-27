const std = @import("std");
const ui = @import("ui");
const w = ui.widgets;
const m = @import("mod.zig");
const l = @import("controls.zig");
const compactEdit = @import("tabs_general.zig").compactEdit;
const terminal = @import("terminal_appearance.zig");
const rect = w.rect;
const Host = m.protocol.CliTerminalHostOption;
const Shell = m.protocol.CliShellOption;
const Config = m.protocol.CliTerminal;

const default_hosts = [_]Host{
    .{ .id = "builtin", .name = "Built-in terminal", .name_zh = "内置终端", .desc = "GPU-accelerated tabs inside Kephal.", .desc_zh = "Kephal 内置 GPU 多标签终端，开箱即用。", .available = true },
    .{ .id = "wt", .name = "Windows Terminal", .desc = "Launch in a Windows Terminal tab.", .desc_zh = "在 Windows Terminal 标签页中启动。" },
    .{ .id = "wezterm", .name = "WezTerm", .desc = "Open a WezTerm window.", .desc_zh = "在 WezTerm 终端窗口中启动。" },
    .{ .id = "alacritty", .name = "Alacritty", .desc = "Open an Alacritty window.", .desc_zh = "在 Alacritty 终端窗口中启动。" },
    .{ .id = "powershell", .name = "System console window", .name_zh = "独立系统控制台窗口", .desc = "Open a native console for each session.", .desc_zh = "为每个会话打开独立的系统控制台。" },
    .{ .id = "custom", .name = "Custom terminal program", .name_zh = "自定义托管终端程序", .desc = "Specify an executable and launch arguments.", .desc_zh = "指定本地可执行文件与启动参数。", .available = true },
};
const default_shells = [_]Shell{
    .{ .id = "auto", .name = "System default", .name_zh = "系统默认", .available = true },
    .{ .id = "pwsh", .name = "PowerShell 7 (pwsh)" },
    .{ .id = "powershell", .name = "Windows PowerShell" },
    .{ .id = "git-bash", .name = "Git Bash" },
    .{ .id = "cmd", .name = "Command Prompt (CMD)", .name_zh = "命令提示符 (CMD)" },
    .{ .id = "wsl", .name = "WSL (Linux subsystem)", .name_zh = "WSL (Linux 子系统)" },
    .{ .id = "nushell", .name = "Nushell (nu)" },
    .{ .id = "custom", .name = "Custom shell", .name_zh = "自定义 Shell", .available = true },
};

pub fn actions(f: *m.Frame, r: w.Rect) !void {
    const s = f.s;
    const c = f.c;
    const app_lbl = if (s.terminal_appearance_open) s.local("Terminal & shell", "终端与 Shell") else s.local("Appearance", "终端外观");
    const ref_lbl = s.local("Rescan", "重新检测");
    const app_w = try l.buttonWidth(c, app_lbl, .sliders);
    const ref_w = try l.buttonWidth(c, ref_lbl, .refresh);
    const y = r.y + @max(0, (r.h - 28) / 2);
    const rects: [2]w.Rect = if (app_w + 8 + ref_w <= r.w)
        .{ rect(r.right() - ref_w - 8 - app_w, y, app_w, 28), rect(r.right() - ref_w, y, ref_w, 28) }
    else
        .{ rect(l.column(r, 0, 2, 8).x, y, l.column(r, 0, 2, 8).w, 28), rect(l.column(r, 1, 2, 8).x, y, l.column(r, 1, 2, 8).w, 28) };
    const app_r = rects[0];
    const ref_r = rects[1];
    const app_clicked = if (s.terminal_appearance_open)
        try l.accentButton(c, m.id("cli.appearance"), app_r, app_lbl, .arrow_left, true)
    else
        try l.glassButton(c, m.id("cli.appearance"), app_r, app_lbl, .sliders, true);
    if (app_clicked) {
        s.terminal_appearance_open = !s.terminal_appearance_open;
        s.pages[@backingInt(m.SettingsTab.cli_terminal)].offset = 0;
        s.menu = null;
        c.requestFrame();
    }
    if (try l.glassButton(c, m.id("cli.refresh"), ref_r, ref_lbl, .refresh, true)) {
        s.pending_host = null;
        s.pending_shell = null;
        try f.emit(.refresh_cli_terminal);
    }
}

fn name(s: *m.SettingsState, option: anytype) m.Str {
    return m.fallback(s.local(option.name, m.fallback(option.name_zh, option.name)), option.id);
}

fn selection(options: anytype, current: m.Str, pending: *?u64) m.Str {
    const key = pending.* orelse return current;
    if (key != m.id(current)) {
        for (options) |opt| if (key == m.id(opt.id)) return opt.id;
    }
    pending.* = null;
    return current;
}

fn columns(width: f32, min_width: f32) usize {
    return @intFromFloat(std.math.clamp(@floor((width + 8) / (min_width + 8)), 1, 3));
}

fn hostEnabled(opt: Host) bool {
    return m.equal(opt.id, "builtin") or m.equal(opt.id, "custom") or opt.available;
}

fn shellEnabled(opt: Shell) bool {
    return opt.available or m.equal(opt.id, "auto") or m.equal(opt.id, "custom");
}

fn hostTileContent(f: *m.Frame, r: w.Rect, opt: Host, active: bool, dimmed: bool, focused: bool, probed: bool) !void {
    const c = f.c;
    const s = f.s;
    const pal = c.palette;
    const first_item = c.scene.items.items.len;
    const first_clip = c.scene.clips.items.len;
    defer if (dimmed) c.scene.applyPoseAndOpacity(first_item, first_clip, 0, 0, 1, 1, 0, 0, 0.56);

    const builtin = m.equal(opt.id, "builtin");
    const custom = m.equal(opt.id, "custom");
    if (focused and c.focus_visible) try c.border(r, 12, @splat(0), pal.focus, 1.5);
    const status = if (builtin) s.local("Built-in", "内置") else if (custom) s.local("Custom", "自定义") else if (opt.available) s.local("Detected", "已检测") else if (probed) s.local("Not found", "未安装") else s.local("Unprobed", "未检测");
    const box = r.inset(.symmetric(13, 11));
    const measured_st = try c.text.measure(status, .{ .px = 10 * c.scale, .weight = w.numericWeight(580) }, 0);
    const pill_width = @min(box.w * 0.42, @max(42, @ceil(measured_st.width / c.scale) + 14));
    const badge = rect(box.right() - pill_width, box.y + 1, pill_width, 19);
    const badge_fg = if (builtin) pal.accent else if (opt.available) pal.success else if (custom) pal.text_muted else pal.text_subtle;
    const badge_bg = if (builtin) pal.accent_surface else if (opt.available) pal.success_surface else pal.surface;
    try c.border(badge, badge.h / 2, badge_bg, ui.theme.withAlpha(badge_fg, 0.28), 1 / c.scale);
    try c.labelWeight(badge, status, 10, w.numericWeight(580), badge_fg, true);
    try c.icon(.square_terminal, rect(box.x, box.y + 3, 14, 14), if (active) pal.accent else if (dimmed) pal.text_subtle else pal.icon_muted);
    try c.labelWeight(rect(box.x + 21, box.y, @max(0, box.w - 25 - pill_width), 22), name(s, opt), 13, w.numericWeight(620), if (dimmed) pal.text_muted else pal.text, false);
    try c.label(rect(box.x, box.y + 25, box.w, 19), s.local(opt.desc, m.fallback(opt.desc_zh, opt.desc)), 11.5, if (dimmed) pal.text_subtle else pal.text_muted, false);
    if (opt.path.len > 0) try c.labelStyled(rect(box.x, box.y + 45, box.w, 17), opt.path, .{ .px = 10.5, .mono = true, .color = pal.text_subtle });
}

fn shellTileContent(f: *m.Frame, r: w.Rect, opt: Shell, active: bool, dimmed: bool, focused: bool, probed: bool) !void {
    const s = f.s;
    const c = f.c;
    const pal = c.palette;
    const first_item = c.scene.items.items.len;
    const first_clip = c.scene.clips.items.len;
    defer if (dimmed) c.scene.applyPoseAndOpacity(first_item, first_clip, 0, 0, 1, 1, 0, 0, 0.56);

    const enabled = shellEnabled(opt);
    if (focused and c.focus_visible) try c.border(r, 8, @splat(0), pal.focus, 1 / c.scale);
    try c.box(rect(r.x + 10, r.y + r.h / 2 - 3, 6, 6), 3, if (!enabled) pal.text_subtle else if (active) pal.accent else pal.success);
    const missing_width: f32 = if (enabled) 0 else if (s.language() == .en) 65 else 45;
    try c.labelWeight(rect(r.x + 23, r.y, @max(0, r.w - 31 - missing_width), r.h), name(s, opt), 13, .medium, if (dimmed) pal.text_muted else pal.text, false);
    if (!enabled) try c.labelStyled(rect(r.right() - missing_width - 8, r.y, missing_width, r.h), if (probed) s.local("Missing", "未安装") else s.local("Unprobed", "未检测"), .{ .px = 11, .color = pal.text_subtle, .align_x = .right });
}

fn pathBox(p: *l.Pane, label: m.Str, value: m.Str) !void {
    const c = p.f.c;
    const r = p.row(34);
    if (r.intersect(p.view).isEmpty()) return;
    try c.border(r, 7, c.palette.code_bg, c.palette.border_subtle, 1);
    var box = r.inset(.symmetric(11, 0));
    if (label.len > 0) {
        const width = if (p.f.s.language() == .en) @as(f32, 96) else 84;
        try c.labelWeight(rect(box.x, box.y, width, box.h), label, 12, .medium, c.palette.text_muted, false);
        box = box.inset(.{ .left = width });
    }
    try c.labelStyled(box, value, .{ .px = 12, .mono = true });
}

fn configWithDrafts(f: *m.Frame) !Config {
    var cfg = f.s.data.cli_capabilities.config;
    for ([_]m.Str{ "cli.custom.host", "cli.custom.shell" }, 0..) |group, i| {
        const fields: [2]*m.Str = if (i == 0) .{ &cfg.custom_host_path, &cfg.custom_host_args } else .{ &cfg.custom_shell_path, &cfg.custom_shell_args };
        for (fields, 0..) |field, j| {
            const key = w.childId(m.id(group), j);
            if (f.s.editors.contains(key)) field.* = (try f.s.editor(key, field.*, false)).text();
        }
    }
    return cfg;
}

fn customFields(p: *l.Pane, cfg: *Config, host: bool) !void {
    const f = p.f;
    const s = f.s;
    const key = m.id(if (host) "cli.custom.host" else "cli.custom.shell");
    const source = s.data.cli_capabilities.config;
    const path_key = w.childId(key, 0);
    const args_key = w.childId(key, 1);
    _ = try compactEdit(p, path_key, s.local("Executable", "可执行文件"), if (host) source.custom_host_path else source.custom_shell_path, s.local("Path to executable", "可执行文件路径"));
    _ = try @import("tabs_general.zig").compactEditDivider(p, args_key, s.local("Arguments", "启动参数"), if (host) source.custom_host_args else source.custom_shell_args, if (host) "{cwd} {shell} {command}" else "", false);
    // Inserting another editor may reallocate the editor table.
    const path = s.editors.get(path_key).?.value.text();
    const args = s.editors.get(args_key).?.value.text();
    if (host) {
        cfg.custom_host_path = path;
        cfg.custom_host_args = args;
    } else {
        cfg.custom_shell_path = path;
        cfg.custom_shell_args = args;
    }
    const r = p.actionRow(28);
    if (!r.intersect(p.view).isEmpty()) {
        const bw = @min(r.w, @max(88, try l.buttonWidth(f.c, s.tr(.save), .save)));
        if (try l.accentButton(f.c, w.childId(key, 2), rect(r.right() - bw, r.y, bw, 28), s.tr(.save), .save, true)) try f.emit(.{ .save_cli_terminal = cfg.* });
    }
}

pub fn paint(p: *l.Pane) !void {
    const f = p.f;
    const s = f.s;
    const caps = s.data.cli_capabilities;
    const scanned_hosts = caps.hosts orelse &.{};
    const scanned_shells = caps.shells orelse &.{};
    const hosts = if (scanned_hosts.len > 0) scanned_hosts else &default_hosts;
    const shells = if (scanned_shells.len > 0) scanned_shells else &default_shells;
    var cfg = try configWithDrafts(f);
    cfg.host = selection(hosts, m.fallback(cfg.host, "builtin"), &s.pending_host);
    cfg.shell = selection(shells, m.fallback(cfg.shell, "auto"), &s.pending_shell);
    const sub_slide = try l.PageSlide.begin(f.c, m.id("cli.subpage.slide"), @intFromBool(s.terminal_appearance_open), 16, 0.22);
    defer sub_slide.finish(f.c);
    if (s.terminal_appearance_open) return terminal.paint(p);
    try p.section(s.local("Managed terminal program", "托管启动终端程序"));
    p.pad(12);
    const c = f.c;
    const pal = c.palette;
    const hc: usize = if (c.viewport.w < 840) 1 else if (p.body.w >= 940) 4 else if (p.body.w >= 720) 3 else 2;
    var row: w.Rect = undefined;
    var host_name = cfg.host;
    const host_rects = try c.temp().alloc(w.Rect, hosts.len);
    const host_inputs = try c.temp().alloc(w.Interaction, hosts.len);
    @memset(host_inputs, .{});
    const host_en_tiles = try c.temp().alloc(w.Rect, hosts.len);
    const host_en_ids = try c.temp().alloc(u64, hosts.len);
    const host_en_hits = try c.temp().alloc(w.Interaction, hosts.len);
    const host_en_map = try c.temp().alloc(usize, hosts.len);
    var host_en_len: usize = 0;
    var active_host_en: usize = 0;
    for (hosts, 0..) |opt, i| {
        if (i % hc == 0) row = p.spacedRow(94, 10);
        const r = l.column(row, i % hc, hc, 10);
        host_rects[i] = r;
        const enabled = hostEnabled(opt);
        if (enabled) {
            if (m.equal(opt.id, cfg.host)) active_host_en = host_en_len;
            host_en_tiles[host_en_len] = r;
            host_en_ids[host_en_len] = m.keyed(m.id("cli.host"), opt.id);
            host_en_map[host_en_len] = i;
            host_en_len += 1;
        } else if (!r.intersect(p.view).isEmpty()) {
            host_inputs[i] = try c.control(m.keyed(m.id("cli.host"), opt.id), r, false);
        }
    }
    const host_choice = try ui.liquid.choose(c, m.id("cli.host.strip"), host_en_tiles[0..host_en_len], active_host_en, .{
        .bar = true,
        .ids = host_en_ids[0..host_en_len],
        .hits = host_en_hits[0..host_en_len],
    });
    for (0..host_en_len) |ei| host_inputs[host_en_map[ei]] = host_en_hits[ei];
    if (host_choice.activated and host_choice.changed and host_en_len > 0) {
        const opt = hosts[host_en_map[host_choice.index]];
        cfg.host = opt.id;
        s.pending_host = m.id(opt.id);
        if (!m.equal(opt.id, "custom") or std.mem.trim(u8, cfg.custom_host_path, " \t").len > 0) {
            try f.emit(.{ .save_cli_terminal = cfg });
        } else {
            c.requestFrame();
        }
    }
    const sel_host_idx: ?usize = if (host_en_len > 0) host_en_map[host_choice.index] else null;
    if (sel_host_idx) |si| host_name = name(s, hosts[si]);
    var host_lens = host_choice.lens;
    host_lens.track_bounds = null;
    const host_raised = host_lens.raised(c);
    const host_rest_k = 1 - host_raised;
    for (hosts, host_rects, host_inputs, 0..) |opt, r, input, i| {
        if (r.intersect(p.view).isEmpty()) continue;
        const is_sel = sel_host_idx == i or (sel_host_idx == null and m.equal(opt.id, cfg.host));
        const face = if (host_en_len > 0) 1 - host_lens.coverage(r) * host_rest_k else @as(f32, 1);
        if (face <= 0.005) continue;
        const bg_first = c.scene.items.items.len;
        const bg_clips = c.scene.clips.items.len;
        if (!hostEnabled(opt)) {
            try c.border(r, 12, l.glassTint(pal, 0.34, 0.28), pal.border, 1 / c.scale);
            c.scene.applyPoseAndOpacity(bg_first, bg_clips, 0, 0, 1, 1, 0, 0, 0.56 * face);
        } else {
            const ht = try c.tweenInteractive(w.childId(m.keyed(m.id("cli.host"), opt.id), 777), if (input.hovered and !is_sel and c.pressed == null) 1.0 else 0.0, 0.13, .disclosureOpen);
            const bg = ui.theme.mix(l.glassTint(pal, 0.34, 0.28), ui.glass.glassHoverBg(pal), ht);
            const edge = ui.theme.mix(pal.border, ui.glass.glassHoverBorder(pal), ht);
            try c.border(r, 12, bg, edge, 1 / c.scale);
            if (face < 1) c.scene.applyPoseAndOpacity(bg_first, bg_clips, 0, 0, 1, 1, 0, 0, face);
        }
    }
    if (host_en_len > 0 and host_rest_k > 0.01 and !host_lens.bounds.intersect(p.view).isEmpty()) {
        try host_lens.paintRest(c, host_lens.bounds, 12, 1);
        try c.border(host_lens.bounds, 12, ui.theme.withAlpha(pal.accent, (if (pal.dark) @as(f32, 0.10) else 0.06) * host_rest_k), ui.theme.withAlpha(pal.accent, (if (pal.dark) @as(f32, 0.42) else 0.32) * host_rest_k), 1 / c.scale);
    }
    for (hosts, host_rects, host_inputs, 0..) |opt, r, input, i| {
        if (r.intersect(p.view).isEmpty()) continue;
        const is_sel = sel_host_idx == i or (sel_host_idx == null and m.equal(opt.id, cfg.host));
        const dimmed = !hostEnabled(opt) and !is_sel;
        try hostTileContent(f, r, opt, is_sel, dimmed, input.focused, scanned_hosts.len != 0);
    }
    if (host_en_len > 0 and !host_lens.bounds.intersect(p.view).isEmpty()) {
        try host_lens.paintTravelOverlay(c, host_lens.bounds, 12, 1);
    }
    if (m.equal(cfg.host, "custom")) try customFields(p, &cfg, true) else p.pad(2);
    try p.section(s.local("Terminal shell", "终端启动 Shell"));
    p.pad(10);
    try l.wrapNote(p, s.local("Used by new agent tabs, local shell tabs, and session terminals.", "适用于新建的 Agent 标签页、本地 Shell 标签页，以及会话底部的终端。"), pal.text_muted);
    const sc: usize = if (c.viewport.w < 840) 2 else 3;
    var shell_name = cfg.shell;
    var path: m.Str = "";
    const shell_rects = try c.temp().alloc(w.Rect, shells.len);
    const shell_inputs = try c.temp().alloc(w.Interaction, shells.len);
    @memset(shell_inputs, .{});
    const shell_en_tiles = try c.temp().alloc(w.Rect, shells.len);
    const shell_en_ids = try c.temp().alloc(u64, shells.len);
    const shell_en_hits = try c.temp().alloc(w.Interaction, shells.len);
    const shell_en_map = try c.temp().alloc(usize, shells.len);
    var shell_en_len: usize = 0;
    var active_shell_en: usize = 0;
    for (shells, 0..) |opt, i| {
        if (i % sc == 0) row = p.row(38);
        const r = l.column(row, i % sc, sc, 8);
        shell_rects[i] = r;
        const enabled = shellEnabled(opt);
        if (enabled) {
            if (m.equal(opt.id, cfg.shell)) active_shell_en = shell_en_len;
            shell_en_tiles[shell_en_len] = r;
            shell_en_ids[shell_en_len] = m.keyed(m.id("cli.shell"), opt.id);
            shell_en_map[shell_en_len] = i;
            shell_en_len += 1;
        } else if (!r.intersect(p.view).isEmpty()) {
            shell_inputs[i] = try c.control(m.keyed(m.id("cli.shell"), opt.id), r, false);
        }
    }
    const shell_choice = try ui.liquid.choose(c, m.id("cli.shell.strip"), shell_en_tiles[0..shell_en_len], active_shell_en, .{
        .bar = true,
        .ids = shell_en_ids[0..shell_en_len],
        .hits = shell_en_hits[0..shell_en_len],
    });
    for (0..shell_en_len) |ei| shell_inputs[shell_en_map[ei]] = shell_en_hits[ei];
    if (shell_choice.activated and shell_choice.changed and shell_en_len > 0) {
        const opt = shells[shell_en_map[shell_choice.index]];
        cfg.shell = opt.id;
        s.pending_shell = m.id(opt.id);
        if (!m.equal(opt.id, "custom") or std.mem.trim(u8, cfg.custom_shell_path, " \t").len > 0) {
            try f.emit(.{ .save_cli_terminal = cfg });
        } else {
            c.requestFrame();
        }
    }
    const sel_shell_idx: ?usize = if (shell_en_len > 0) shell_en_map[shell_choice.index] else null;
    if (sel_shell_idx) |si| {
        shell_name = name(s, shells[si]);
        path = shells[si].path;
    }
    var shell_lens = shell_choice.lens;
    shell_lens.track_bounds = null;
    const shell_raised = shell_lens.raised(c);
    const shell_rest_k = 1 - shell_raised;
    for (shells, shell_rects, shell_inputs, 0..) |opt, r, input, i| {
        if (r.intersect(p.view).isEmpty()) continue;
        const is_sel = sel_shell_idx == i or (sel_shell_idx == null and m.equal(opt.id, cfg.shell));
        const face = if (shell_en_len > 0) 1 - shell_lens.coverage(r) * shell_rest_k else @as(f32, 1);
        if (face <= 0.005) continue;
        const bg_first = c.scene.items.items.len;
        const bg_clips = c.scene.clips.items.len;
        if (!shellEnabled(opt)) {
            try c.border(r, 8, l.glassTint(pal, 0.34, 0.28), pal.border, 1 / c.scale);
            c.scene.applyPoseAndOpacity(bg_first, bg_clips, 0, 0, 1, 1, 0, 0, 0.56 * face);
        } else {
            const ht = try c.tweenInteractive(w.childId(m.keyed(m.id("cli.shell"), opt.id), 777), if (input.hovered and !is_sel and c.pressed == null) 1.0 else 0.0, 0.13, .disclosureOpen);
            const bg = ui.theme.mix(l.glassTint(pal, 0.34, 0.28), ui.glass.glassHoverBg(pal), ht);
            const edge = ui.theme.mix(pal.border, ui.glass.glassHoverBorder(pal), ht);
            try c.border(r, 8, bg, edge, 1 / c.scale);
            if (face < 1) c.scene.applyPoseAndOpacity(bg_first, bg_clips, 0, 0, 1, 1, 0, 0, face);
        }
    }
    if (shell_en_len > 0 and shell_rest_k > 0.01 and !shell_lens.bounds.intersect(p.view).isEmpty()) {
        try shell_lens.paintRest(c, shell_lens.bounds, 8, 1);
        try c.border(shell_lens.bounds, 8, ui.theme.withAlpha(pal.accent, (if (pal.dark) @as(f32, 0.10) else 0.06) * shell_rest_k), ui.theme.withAlpha(pal.accent, (if (pal.dark) @as(f32, 0.42) else 0.32) * shell_rest_k), 1 / c.scale);
    }
    for (shells, shell_rects, shell_inputs, 0..) |opt, r, input, i| {
        if (r.intersect(p.view).isEmpty()) continue;
        const is_sel = sel_shell_idx == i or (sel_shell_idx == null and m.equal(opt.id, cfg.shell));
        const dimmed = !shellEnabled(opt) and !is_sel;
        try shellTileContent(f, r, opt, is_sel, dimmed, input.focused, scanned_shells.len != 0);
    }
    if (shell_en_len > 0 and !shell_lens.bounds.intersect(p.view).isEmpty()) {
        try shell_lens.paintTravelOverlay(c, shell_lens.bounds, 8, 1);
    }
    if (m.equal(cfg.shell, "custom")) {
        try customFields(p, &cfg, false);
        path = cfg.custom_shell_path;
    }
    try pathBox(p, s.local("Resolved path", "当前解析路径"), m.fallback(path, "—"));
    p.pad(4);
    try p.section(s.local("Launch command preview", "启动命令预览"));
    p.pad(12);
    const resolved = m.fallback(path, shell_name);
    const snapshot = m.equal(cfg.host, m.fallback(caps.config.host, "builtin")) and m.equal(cfg.shell, m.fallback(caps.config.shell, "auto")) and m.equal(cfg.custom_host_path, caps.config.custom_host_path) and m.equal(cfg.custom_host_args, caps.config.custom_host_args) and m.equal(cfg.custom_shell_path, caps.config.custom_shell_path) and m.equal(cfg.custom_shell_args, caps.config.custom_shell_args);
    const preview = if (snapshot and caps.launch_preview.len > 0) caps.launch_preview else if (m.equal(cfg.host, "custom"))
        try f.fmt("{s} {s}", .{ cfg.custom_host_path, m.fallback(cfg.custom_host_args, resolved) })
    else
        try f.fmt("[{s}] {s} ({s})", .{ host_name, shell_name, resolved });
    try pathBox(p, "", preview);
    const r = p.spacedRow(30, 12);
    const reset_label = s.local("Restore defaults (built-in terminal + system shell)", "恢复默认（内置终端 + 系统默认 Shell）");
    const reset_width = @min(r.w, try l.buttonWidth(f.c, reset_label, .refresh));
    if (!r.intersect(p.view).isEmpty() and try l.glassButton(f.c, m.id("cli.reset"), rect(r.x, r.y + 1, reset_width, 28), reset_label, .refresh, true)) {
        cfg.host = "builtin";
        cfg.shell = "auto";
        s.pending_host = m.id(cfg.host);
        s.pending_shell = m.id(cfg.shell);
        try f.emit(.{ .save_cli_terminal = cfg });
    }
}
