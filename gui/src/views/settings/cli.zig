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
    .{ .id = "tern", .name = "Tern persistent terminal", .name_zh = "Tern 持久化终端", .desc = "Keep sessions running in the Tern daemon.", .desc_zh = "通过 Tern 守护进程保持会话。" },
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

fn hostTile(f: *m.Frame, r: w.Rect, opt: Host, active: bool, probed: bool) !bool {
    const c = f.c;
    const s = f.s;
    const builtin = m.equal(opt.id, "builtin");
    const custom = m.equal(opt.id, "custom");
    const enabled = builtin or custom or opt.available;
    const input = try c.control(m.keyed(m.id("cli.host"), opt.id), r, enabled);
    if (!active) {
        try l.choiceSurface(c, r, input, false);
    } else if (input.focused and c.focus_visible) {
        try c.border(r, 10, @splat(0), c.palette.focus, 1 / c.scale);
    }
    const status = if (builtin) s.local("Built-in", "内置") else if (custom) s.local("Custom", "自定义") else if (opt.available) s.local("Detected", "已检测") else if (probed) s.local("Missing", "未安装") else s.local("Unprobed", "未检测");
    const box = r.inset(.symmetric(13, 11));
    const measured_st = try c.text.measure(status, .{ .px = 10 * c.scale, .weight = w.numericWeight(580) }, 0);
    const pill_width = @min(box.w * 0.42, @max(42, @ceil(measured_st.width / c.scale) + 14));
    const badge = rect(box.right() - pill_width, box.y + 1, pill_width, 19);
    const ink = if (builtin or opt.available) c.palette.success else c.palette.text_muted;
    try c.border(badge, badge.h / 2, ui.theme.withAlpha(ink, 0.12), ui.theme.withAlpha(ink, 0.24), 1 / c.scale);
    try c.labelWeight(badge, status, 10, w.numericWeight(580), ink, true);
    try c.icon(if (active) .check else if (m.equal(opt.id, "tern")) .layers else .square_terminal, rect(box.x, box.y + 3, 14, 14), if (active) c.palette.accent else c.palette.icon_muted);
    try c.labelWeight(rect(box.x + 21, box.y, box.w - 25 - pill_width, 22), name(s, opt), 13, w.numericWeight(620), if (enabled or active) c.palette.text else c.palette.text_muted, false);
    try c.label(rect(box.x, box.y + 25, box.w, 19), s.local(opt.desc, m.fallback(opt.desc_zh, opt.desc)), 11.5, c.palette.text_muted, false);
    if (opt.path.len > 0) try c.labelStyled(rect(box.x, box.y + 45, box.w, 17), opt.path, .{ .px = 11, .mono = true, .color = c.palette.text_muted });
    return input.clicked;
}

fn shellTile(f: *m.Frame, r: w.Rect, opt: Shell, active: bool, probed: bool) !bool {
    const s = f.s;
    const c = f.c;
    const custom = m.equal(opt.id, "custom");
    const enabled = opt.available or m.equal(opt.id, "auto") or custom;
    const input = try c.control(m.keyed(m.id("cli.shell"), opt.id), r, enabled);
    if (!active) {
        try l.choiceSurface(c, r, input, false);
    } else if (input.focused and c.focus_visible) {
        try c.border(r, 10, @splat(0), c.palette.focus, 1 / c.scale);
    }
    try c.box(rect(r.x + 10, r.y + r.h / 2 - 3, 6, 6), 3, if (enabled) c.palette.success else c.palette.text_subtle);
    const missing_width: f32 = if (enabled) 0 else if (s.language() == .en) 65 else 45;
    try c.labelWeight(rect(r.x + 23, r.y, r.w - 31 - missing_width, r.h), name(s, opt), 13, .medium, if (enabled or active) c.palette.text else c.palette.text_muted, false);
    if (!enabled) try c.labelStyled(rect(r.right() - missing_width - 8, r.y, missing_width, r.h), if (probed) s.local("Missing", "未安装") else s.local("Unprobed", "未检测"), .{ .px = 11, .color = c.palette.text_muted, .align_x = .right });
    return input.clicked;
}

fn pathBox(p: *l.Pane, label: m.Str, value: m.Str) !void {
    const c = p.f.c;
    const r = p.row(34);
    if (r.intersect(p.view).isEmpty()) return;
    try c.border(r, 7, c.palette.code_bg, c.palette.border_subtle, 1);
    var box = r.inset(.symmetric(11, 0));
    if (label.len > 0) {
        const width = if (p.f.s.language() == .en) @as(f32, 96) else 84;
        try c.labelWeight(rect(box.x, box.y, width, box.h), label, 12, .semibold, c.palette.text_muted, false);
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
    _ = try compactEdit(p, args_key, s.local("Arguments", "启动参数"), if (host) source.custom_host_args else source.custom_shell_args, if (host) "{cwd} {shell} {command}" else "");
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
    const r = p.row(30);
    if (!r.intersect(p.view).isEmpty()) {
        const bw = @min(r.w, @max(88, try l.buttonWidth(f.c, s.tr(.save), .save)));
        if (try l.accentButton(f.c, w.childId(key, 2), rect(r.right() - bw, r.y + 1, bw, 28), s.tr(.save), .save, true)) try f.emit(.{ .save_cli_terminal = cfg.* });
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
    const sub_mem = try f.c.memory(m.id("cli.subpage.fade"));
    const sub_sel: usize = @intFromBool(s.terminal_appearance_open);
    if (!sub_mem.flag) {
        sub_mem.flag = true;
        sub_mem.index = sub_sel;
        sub_mem.tween = .init(1, 1, 0, .softEase);
    } else if (sub_mem.index != sub_sel) {
        sub_mem.index = sub_sel;
        sub_mem.tween = .init(0, 1, 0.20, .softEase);
    }
    const sub_tw = &sub_mem.tween.?;
    if (f.c.scheduler.reduce_motion or f.c.instant_transition) sub_tw.snap() else if (!f.c.paused() and sub_tw.step(f.c.dt)) f.c.animate();
    const sub_op: f32 = @floatCast(sub_tw.value);
    const sub_first = f.c.scene.items.items.len;
    const sub_clips = f.c.scene.clips.items.len;
    defer if (sub_op < 0.999) f.c.scene.applyPoseAndOpacity(sub_first, sub_clips, 0, 0, 1, 1, 0, 0, sub_op);
    if (s.terminal_appearance_open) return terminal.paint(p);
    try p.section(s.local("Managed terminal program", "托管启动终端程序"));
    const hc: usize = if (f.c.viewport.w < 840) 1 else if (p.body.w >= 940) 4 else if (p.body.w >= 720) 3 else 2;
    var row: w.Rect = undefined;
    var host_name = cfg.host;
    const hosts_first = f.c.scene.items.items.len;
    var active_host_rel: ?w.Rect = null;
    var active_host_key: u64 = m.id(cfg.host);
    for (hosts, 0..) |opt, i| {
        if (i % hc == 0) row = p.spacedRow(94, 10);
        const r = l.column(row, i % hc, hc, 10);
        var is_sel = m.equal(opt.id, cfg.host);
        if (!r.intersect(p.view).isEmpty() and try hostTile(f, r, opt, is_sel, scanned_hosts.len != 0)) {
            cfg.host = opt.id;
            s.pending_host = m.id(opt.id);
            is_sel = true;
            try f.emit(.{ .save_cli_terminal = cfg });
        }
        if (is_sel) {
            host_name = name(s, opt);
            active_host_rel = rect(r.x - p.body.x, r.y - p.start, r.w, r.h);
            active_host_key = m.id(opt.id);
        }
    }
    if (active_host_rel) |rel| {
        var pill = try f.c.elasticPillFor(m.id("cli.host.pill"), active_host_key, rel, true, 0.05, f.c.focus_visible);
        pill.x += p.body.x;
        pill.y += p.start;
        if (!pill.intersect(p.view).isEmpty()) {
            const before_pill = f.c.scene.items.items.len;
            try l.choiceSurface(f.c, pill, .{}, true);
            const slice = f.c.scene.items.items[hosts_first..];
            std.mem.rotate(@TypeOf(slice[0]), slice, before_pill - hosts_first);
        }
    }
    if (m.equal(cfg.host, "tern")) {
        const path = try compactEdit(p, m.id("cli.tern.path"), s.local("Tern executable", "Tern 可执行文件"), cfg.tern_path, "tern");
        if (!m.equal(path.text(), cfg.tern_path) and try l.settingsGlassButton(f.c, m.id("cli.tern.save"), p.row(28), s.tr(.save), .save, true)) {
            cfg.tern_path = path.text();
            try f.emit(.{ .save_cli_terminal = cfg });
        }
    }
    if (m.equal(cfg.host, "custom")) try customFields(p, &cfg, true);
    try p.section(s.local("Terminal shell", "终端启动 Shell"));
    try l.wrapNote(p, s.local("Used by new agent tabs, local shell tabs, and session terminals.", "适用于新建的 Agent 标签页、本地 Shell 标签页，以及会话底部的终端。"), f.c.palette.text_muted);
    const sc: usize = if (f.c.viewport.w < 840) 2 else 3;
    var shell_name = cfg.shell;
    var path: m.Str = "";
    const shells_first = f.c.scene.items.items.len;
    var active_shell_rel: ?w.Rect = null;
    var active_shell_key: u64 = m.id(cfg.shell);
    for (shells, 0..) |opt, i| {
        if (i % sc == 0) row = p.row(38);
        const r = l.column(row, i % sc, sc, 8);
        var is_sel = m.equal(opt.id, cfg.shell);
        if (!r.intersect(p.view).isEmpty() and try shellTile(f, r, opt, is_sel, scanned_shells.len != 0)) {
            cfg.shell = opt.id;
            s.pending_shell = m.id(opt.id);
            is_sel = true;
            try f.emit(.{ .save_cli_terminal = cfg });
        }
        if (is_sel) {
            shell_name = name(s, opt);
            path = opt.path;
            active_shell_rel = rect(r.x - p.body.x, r.y - p.start, r.w, r.h);
            active_shell_key = m.id(opt.id);
        }
    }
    if (active_shell_rel) |rel| {
        var pill = try f.c.elasticPillFor(m.id("cli.shell.pill"), active_shell_key, rel, true, 0.06, f.c.focus_visible);
        pill.x += p.body.x;
        pill.y += p.start;
        if (!pill.intersect(p.view).isEmpty()) {
            const before_pill = f.c.scene.items.items.len;
            try l.choiceSurface(f.c, pill, .{}, true);
            const slice = f.c.scene.items.items[shells_first..];
            std.mem.rotate(@TypeOf(slice[0]), slice, before_pill - shells_first);
        }
    }
    if (m.equal(cfg.shell, "custom")) {
        try customFields(p, &cfg, false);
        path = cfg.custom_shell_path;
    }
    try pathBox(p, s.local("Resolved path", "当前解析路径"), m.fallback(path, "—"));
    try p.section(s.local("Launch command preview", "启动命令预览"));
    const resolved = m.fallback(path, shell_name);
    const snapshot = m.equal(cfg.host, m.fallback(caps.config.host, "builtin")) and m.equal(cfg.shell, m.fallback(caps.config.shell, "auto")) and m.equal(cfg.custom_host_path, caps.config.custom_host_path) and m.equal(cfg.custom_host_args, caps.config.custom_host_args) and m.equal(cfg.custom_shell_path, caps.config.custom_shell_path) and m.equal(cfg.custom_shell_args, caps.config.custom_shell_args);
    const preview = if (snapshot and caps.launch_preview.len > 0) caps.launch_preview else if (m.equal(cfg.host, "custom"))
        try f.fmt("{s} {s}", .{ cfg.custom_host_path, m.fallback(cfg.custom_host_args, resolved) })
    else
        try f.fmt("[{s}] {s} ({s})", .{ host_name, shell_name, resolved });
    try pathBox(p, "", preview);
    const r = p.row(30);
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
