const std = @import("std");
const builtin = @import("builtin");
const ui = @import("ui");
const w = ui.widgets;
const m = @import("mod.zig");
const l = @import("controls.zig");
const pcol = m.protocol;
const Pane = l.Pane;
const rect = w.rect;
const id = m.id;
const alpha = ui.theme.withAlpha;

fn permTone(state: m.Str, stale: bool) w.Tone {
    if (stale) return .warning;
    if (m.equal(state, "granted")) return .success;
    if (m.equal(state, "denied") or m.equal(state, "missing")) return .danger;
    return .neutral;
}

fn permLabel(s: *const m.SettingsState, state: m.Str, stale: bool) m.Str {
    if (stale) return s.local("Stale grant", "授权已失效");
    if (m.equal(state, "granted")) return s.local("Granted", "已授权");
    if (m.equal(state, "denied") or m.equal(state, "missing")) return s.local("Missing", "未授权");
    if (m.equal(state, "not_required")) return s.local("Not required", "无需授权");
    return s.local("Unknown", "未知");
}

fn pillWidth(c: *w.UiContext, text: m.Str, px: f32, pad_x: f32) !f32 {
    const measured = try c.text.measure(text, .{ .px = px * c.scale, .weight = w.numericWeight(580) }, 0);
    return @ceil(measured.width / c.scale) + 2 * pad_x;
}

fn statusPill(c: *w.UiContext, r: w.Rect, text: m.Str, tone: w.Tone, px: f32) !void {
    const pal = c.palette;
    const colors: struct { fg: w.Color, bg: w.Color, rim: w.Color } = switch (tone) {
        .success => .{ .fg = pal.success, .bg = pal.success_surface, .rim = alpha(pal.success, 0.28) },
        .warning => .{ .fg = pal.warning, .bg = pal.warning_surface, .rim = alpha(pal.warning, 0.30) },
        .danger => .{ .fg = pal.danger, .bg = pal.danger_surface, .rim = alpha(pal.danger, 0.30) },
        .accent => .{ .fg = pal.accent, .bg = pal.accent_surface, .rim = alpha(pal.accent, 0.28) },
        else => .{ .fg = pal.text_muted, .bg = alpha(pal.text_subtle, if (pal.dark) 0.16 else 0.10), .rim = pal.border_subtle },
    };
    try c.border(r, r.h / 2, colors.bg, colors.rim, 1 / c.scale);
    try c.labelWeight(r, text, px, w.numericWeight(580), colors.fg, true);
}

fn baseName(path: m.Str) m.Str {
    const trimmed = std.mem.trimEnd(u8, path, "/\\");
    if (trimmed.len == 0) return "";
    if (std.mem.lastIndexOfAny(u8, trimmed, "/\\")) |idx| return trimmed[idx + 1 ..];
    return trimmed;
}

fn platformPermsTitle(s: *const m.SettingsState, platform: m.Str) m.Str {
    if (std.ascii.eqlIgnoreCase(platform, "windows")) return s.local("Windows permissions", "Windows 系统权限");
    if (std.ascii.eqlIgnoreCase(platform, "linux")) return s.local("Linux permissions", "Linux 系统权限");
    return s.local("macOS permissions", "macOS 系统权限");
}

// Only show a percentage when curl actually reports a total. Redirects
// and chunked transfers can produce indeterminate progress bars instead.
fn downloadPercent(job: pcol.ComputerInstallJob) ?m.Str {
    const logs = job.logs orelse return null;
    if (logs.len == 0) return null;
    const field = std.mem.trimEnd(u8, std.mem.trimStart(u8, logs[logs.len - 1], "# \t"), " \t");
    if (field.len < 2 or field.len > 7 or field[field.len - 1] != '%') return null;
    const number = field[0 .. field.len - 1];
    for (number) |ch| if (ch != '.' and !std.ascii.isDigit(ch)) return null;
    const value = std.fmt.parseFloat(f32, number) catch return null;
    return if (value <= 100) field else null;
}

fn driverLog(p: *Pane, job: pcol.ComputerInstallJob) !void {
    const logs = job.logs orelse return;
    if (logs.len == 0) return;
    const c = p.f.c;
    const s = p.f.s;
    const text = try std.mem.join(c.temp(), "\n", logs);
    const line_h = 18;
    var layout = try c.text.layoutLines(c.temp(), text, .{ .px = 11.5 * c.scale, .mono = true }, @max(1, p.body.w - 32) * c.scale, .word, false);
    defer layout.deinit();
    layout.line_height = line_h * c.scale;
    const content_h = l.num(layout.lines.items.len) * line_h;
    // Keep the controls below a running job still as new output arrives.
    const view_h = if (m.equal(job.status, "running")) 6 * line_h else @min(content_h, 6 * line_h);
    const box = p.spacedRow(view_h + 20, 12);
    if (box.intersect(p.view).isEmpty()) return;
    try c.border(box, 8, c.palette.code_bg, c.palette.border_subtle, 1 / c.scale);
    const inner = box.inset(.symmetric(6, 10));
    const scroll = &s.computer_logs_scroll;
    const key = id(job.id);
    const at_tail = s.computer_log_job != key or scroll.offset + inner.h + 1 >= scroll.height;
    s.computer_log_job = key;
    scroll.height = content_h;
    if (at_tail or content_h <= inner.h) scroll.offset = @max(0, content_h - inner.h);
    if (content_h <= inner.h) {
        try layout.emitGlyphs(c.scene, (box.x + 14) * c.scale, inner.y * c.scale, c.palette.text_muted);
        return;
    }
    var pane = try Pane.begin(p.f, inner, inner.w, id("cua.log.pane"), scroll);
    defer pane.restore();
    const first = @import("core").virtual_list.fixedRange(layout.lines.items.len, line_h, inner.y - pane.start, inner.bottom() - pane.start, 0, 0).first;
    var visible = layout;
    visible.lines.items = layout.lines.items[first..@min(layout.lines.items.len, first + 7)];
    try visible.emitGlyphs(c.scene, pane.body.x * c.scale, (pane.start + l.num(first) * line_h) * c.scale, c.palette.text_muted);
    pane.y = pane.start + content_h - 8; // Pane.finish adds an 8-point footer.
    try pane.finish();
}

pub fn paint(p: *Pane) !void {
    const f = p.f;
    const s = f.s;
    const c = f.c;
    const comp = s.data.computer orelse pcol.ComputerState{ .config = s.data.settings.computer_use };
    const drv = comp.status;
    const perm = drv.permission_state;
    const upd = comp.update;
    const job = comp.install;
    const installing = m.equal(job.status, "running");
    const cancelling = installing and job.cancel_requested;
    const updating = m.equal(job.action, "update");
    const has_logs = if (job.logs) |logs| logs.len > 0 else false;

    const path_key = id("cua.driver_path");
    const path_ed = try s.editor(path_key, comp.config.driver_path, false);

    // 1. Unified Primary Card: Desktop automation
    try p.section(s.local("Computer automation", "桌面自动化"));

    // Row 1: Master toggle + soft status pill
    const status_lbl = if (cancelling)
        s.local("Cancelling…", "正在取消…")
    else if (installing and updating)
        s.local("Updating…", "更新中…")
    else if (installing)
        s.local("Installing…", "安装中…")
    else if (!drv.installed)
        s.local("Not installed", "未安装")
    else if (perm.required and !m.equal(perm.status, "granted"))
        s.local("Permissions needed", "需要授权")
    else if (comp.config.enabled)
        s.local("Enabled", "已启用")
    else
        s.local("Disabled", "已停用");
    const status_tone: w.Tone = if (installing) .accent else if (!drv.installed) .neutral else if (perm.required and !m.equal(perm.status, "granted")) .warning else if (comp.config.enabled) .success else .neutral;

    const status_pw = try pillWidth(c, status_lbl, 11, 8);
    const sw_w = w.ControlMetrics.switch_w;
    const sw_gap = w.ControlMetrics.switch_gap;
    const master_r = try p.flatRow(
        s.local("Enable desktop automation", "启用桌面自动化"),
        if (builtin.os.tag == .macos)
            s.local("Agents work in the background. Each foreground action needs your approval.", "智能体默认在后台操作，每次切到前台都需要你单独允许。")
        else
            s.local("Allow connected agents to view windows, click, type, and verify native desktop apps.", "允许已接入的智能体查看窗口画面、点击按钮、输入内容并验证桌面应用状态。"),
        status_pw + sw_gap + sw_w,
        28,
        true,
    );
    if (!master_r.intersect(p.view).isEmpty()) {
        try statusPill(c, rect(master_r.right() - sw_w - sw_gap - status_pw, master_r.y + 3, status_pw, 22), status_lbl, status_tone, 11);
        if (!installing) {
            if (try p.toggleAt(id("cua.enabled"), master_r, comp.config.enabled)) |next| {
                try f.emit(.{ .computer_set_enabled = next });
            }
        } else {
            const first_item = c.scene.items.items.len;
            const first_clip = c.scene.clips.items.len;
            _ = try p.toggleAtEnabled(id("cua.enabled"), master_r, comp.config.enabled, false);
            c.scene.applyPoseAndOpacity(first_item, first_clip, 0, 0, 1, 1, 0, 0, 0.42);
        }
    }

    // Row 2: Desktop automation driver status & primary accent CTA + Check updates
    const progress = if (installing) downloadPercent(job) else null;
    const ver_str = if (cancelling)
        s.local("Stopping the installer…", "正在停止安装程序…")
    else if (installing and job.activating)
        s.local("Verifying the installed driver…", "正在验证已安装的驱动…")
    else if (progress) |percent|
        if (job.target_version.len > 0)
            try f.fmt("{s} v{s} · {s}", .{ s.local("Downloading", "正在下载"), std.mem.trimStart(u8, job.target_version, "vV"), percent })
        else
            try f.fmt("{s} · {s}", .{ s.local("Downloading driver", "正在下载驱动"), percent })
    else if (installing and updating and job.target_version.len > 0)
        try f.fmt("{s} v{s}…", .{ s.local("Updating to", "正在更新至"), std.mem.trimStart(u8, job.target_version, "vV") })
    else if (installing)
        s.local("Installing the desktop driver…", "正在安装桌面控制驱动…")
    else if (drv.installed) blk: {
        const v = if (drv.version.len > 0) try f.fmt("v{s}", .{std.mem.trimStart(u8, drv.version, "vV")}) else s.local("Installed", "已安装");
        const daemon_s = if (drv.daemon_running) s.local("Driver service running", "驱动服务运行中") else s.local("Driver service stopped", "驱动服务未运行");
        if (upd.update_available and upd.latest_version.len > 0) {
            const latest = std.mem.trimStart(u8, upd.latest_version, "vV");
            break :blk try f.fmt("{s} · {s} · {s} v{s}", .{ v, daemon_s, s.local("New version", "发现新版本"), latest });
        }
        if (m.equal(job.status, "succeeded")) {
            const done = if (updating) s.local("Update complete", "更新完成") else s.local("Installation complete", "安装完成");
            break :blk try f.fmt("{s} · {s} · {s}", .{ v, done, daemon_s });
        }
        break :blk try f.fmt("{s} · {s}", .{ v, daemon_s });
    } else s.local("Not installed yet. Install the driver to enable OS permissions and background control.", "尚未安装。安装桌面控制驱动后即可启用系统权限与后台控制。");

    const chk_lbl = s.local("Check updates", "检查更新");
    const chk_w = try l.buttonWidth(c, chk_lbl, .refresh);
    const cancel_lbl = s.local("Cancel", "取消");
    const inst_lbl = s.local("Install driver", "安装驱动");
    const upd_lbl = if (upd.latest_version.len > 0)
        try f.fmt("{s} v{s}", .{ s.local("Update to", "更新至"), std.mem.trimStart(u8, upd.latest_version, "vV") })
    else
        s.local("Update driver", "更新驱动");
    const prim_w: f32 = if (installing)
        try l.buttonWidth(c, cancel_lbl, .x)
    else if (!drv.installed)
        try l.buttonWidth(c, inst_lbl, .download)
    else if (upd.update_available)
        try l.buttonWidth(c, upd_lbl, .arrow_up_circle)
    else
        0;
    const drv_ctrl_w: f32 = if (installing or !drv.installed) prim_w else if (prim_w > 0) prim_w + 8 + chk_w else chk_w;

    const drv_row = try p.flatRow(s.local("Desktop automation driver", "桌面控制驱动"), ver_str, drv_ctrl_w, 28, true);
    if (!drv_row.intersect(p.view).isEmpty()) {
        if (installing) {
            if (try l.glassButton(c, id("cua.install.cancel"), rect(drv_row.right() - prim_w, drv_row.y, prim_w, 28), cancel_lbl, .x, !cancelling and !job.activating))
                try f.emit(.computer_install_cancel);
        } else if (!drv.installed) {
            if (try l.accentButton(c, id("cua.install"), drv_row, inst_lbl, .download, true)) try f.emit(.computer_install);
        } else if (upd.update_available) {
            const fit_both = prim_w + 8 + chk_w <= drv_row.w + 1;
            const upd_x = if (fit_both) drv_row.right() - chk_w - 8 - prim_w else drv_row.right() - @min(drv_row.w, prim_w);
            if (try l.accentButton(c, id("cua.update"), rect(upd_x, drv_row.y, @min(drv_row.w, prim_w), 28), upd_lbl, .arrow_up_circle, true))
                try f.emit(.computer_update);
            if (fit_both and try l.glassButton(c, id("cua.check_update"), rect(drv_row.right() - chk_w, drv_row.y, chk_w, 28), chk_lbl, .refresh, true))
                try f.emit(.computer_check_update);
        } else {
            if (try l.glassButton(c, id("cua.check_update"), rect(drv_row.right() - @min(drv_row.w, chk_w), drv_row.y, @min(drv_row.w, chk_w), 28), chk_lbl, .refresh, true))
                try f.emit(.computer_check_update);
        }
    }
    if (has_logs or job.@"error".len > 0 or drv.@"error".len > 0 or upd.@"error".len > 0) {
        p.y += 12;
        if (m.equal(job.status, "cancelled")) {
            try l.banner(p, s.local("Driver installation cancelled.", "已取消驱动安装或更新。"), .neutral);
        } else if (job.@"error".len > 0) {
            try l.banner(p, try localizeInstallError(s, f, job.@"error"), .danger);
        }
        try driverLog(p, job);
        if (drv.@"error".len > 0) try l.banner(p, drv.@"error", .danger);
        if (upd.@"error".len > 0) try l.banner(p, upd.@"error", .warning);
        try p.cardDivider();
    }

    // Row 3: Auto-check driver updates toggle
    const auto_r = try p.flatRow(
        s.local("Auto-check driver updates", "自动检查驱动更新"),
        s.local("Automatically check GitHub for newer cua-driver releases at startup and when opening Automation.", "启动 Kephal 或打开自动化设置时自动静默检查 GitHub 上的桌面控制驱动更新。"),
        w.ControlMetrics.switch_w,
        24,
        true,
    );
    if (try p.toggleAt(id("cua.auto_check"), auto_r, !comp.config.disable_auto_check)) |v| {
        var next_cfg = comp.config;
        next_cfg.disable_auto_check = !v;
        try f.emit(.{ .computer_set_config = next_cfg });
    }

    // Row 4: OS Permissions (inside the same card, hairline-separated)
    const show_perms = builtin.os.tag == .macos or perm.required or std.ascii.eqlIgnoreCase(perm.platform, "darwin") or perm.accessibility.len > 0 or perm.screen_recording.len > 0;
    if (show_perms) {
        p.y += 14;
        const perm_hdr = p.spacedRow(20, 12);
        if (!perm_hdr.intersect(p.view).isEmpty()) {
            try c.icon(.shield_check, rect(perm_hdr.x, perm_hdr.y + 3, 14, 14), c.palette.accent);
            try c.labelWeight(perm_hdr.inset(.{ .left = 20 }), platformPermsTitle(s, perm.platform), 13, .medium, c.palette.text, false);
        }

        const sr_state = if (perm.screen_recording_capturable.len > 0 and !m.equal(perm.screen_recording_capturable, "unknown"))
            perm.screen_recording_capturable
        else
            perm.screen_recording;
        const perm_cols: usize = if (p.body.w >= 460) 2 else 1;
        const perm_items = [_]struct { title: m.Str, desc: m.Str, state: m.Str, stale: bool }{
            .{
                .title = s.local("Accessibility", "辅助功能"),
                .desc = s.local("Read UI elements and perform clicks or typing.", "读取界面元素并执行点击与输入。"),
                .state = perm.accessibility,
                .stale = false,
            },
            .{
                .title = s.local("Screen Recording", "录屏与系统录音"),
                .desc = s.local("Capture window screenshots to locate controls and verify results.", "截取窗口画面用于识别界面与核验结果。"),
                .state = sr_state,
                .stale = perm.stale_screen_recording_grant,
            },
        };
        const subcard_fill = l.glassTint(c.palette, 0.36, 0.30);
        const open_lbl = s.local("Open System Settings", "打开系统设置");
        const open_bw = try l.buttonWidth(c, open_lbl, .external_link);
        var prow: w.Rect = undefined;
        for (perm_items, 0..) |item, i| {
            if (i % perm_cols == 0) prow = p.spacedRow(118, 12);
            const card = l.column(prow, i % perm_cols, perm_cols, 12);
            if (card.intersect(p.view).isEmpty()) continue;
            try c.border(card, 12, subcard_fill, c.palette.border_subtle, 1 / c.scale);
            const inner = card.inset(.symmetric(14, 13));
            const plbl = permLabel(s, item.state, item.stale);
            const pw = @min(inner.w * 0.48, try pillWidth(c, plbl, 10.5, 7));
            try c.labelWeight(rect(inner.x, inner.y, @max(1, inner.w - pw - 8), 20), item.title, 12.5, .medium, c.palette.text, false);
            try statusPill(c, rect(inner.right() - pw, inner.y, pw, 20), plbl, permTone(item.state, item.stale), 10.5);
            var dlines = try c.text.layoutLines(c.temp(), item.desc, .{ .px = 11.5 * c.scale }, @max(1, inner.w * c.scale), .word, false);
            defer dlines.deinit();
            dlines.line_height = 11.5 * 1.45 * c.scale;
            try dlines.emitGlyphs(c.scene, inner.x * c.scale, (inner.y + 26) * c.scale, c.palette.text_muted);
            if (item.stale or !m.equal(item.state, "granted")) {
                if (try l.glassButton(c, w.childId(id("cua.grant_perms"), i), rect(inner.x, inner.bottom() - 28, @min(inner.w, open_bw), 28), open_lbl, .external_link, true)) try f.emit(.computer_grant_permissions);
            }
        }

        if (perm.stale_screen_recording_grant) {
            try l.banner(p, s.local("Screen Recording appears toggled on but capture failed (stale grant). Toggle CuaDriver off and back on in macOS Screen Recording settings, then click Recheck.", "系统设置中录屏开关看似已开启，但实际截图失败（旧签名授权失效）。请在“录屏与系统录音”中将 CuaDriver 关闭后重新打开，再点击重新检查。"), .warning);
        } else if (perm.guidance.len > 0 and !m.equal(perm.status, "granted")) {
            try l.wrapNote(p, perm.guidance, c.palette.text_muted);
        }

        const pbtn_r = p.spacedRow(28, 14);
        if (!pbtn_r.intersect(p.view).isEmpty()) {
            const ref_lbl = s.local("Recheck permissions", "重新检查权限");
            const rw = @min(pbtn_r.w, try l.buttonWidth(c, ref_lbl, .refresh));
            if (try l.glassButton(c, id("cua.refresh_perms"), rect(pbtn_r.x, pbtn_r.y, rw, 28), ref_lbl, .refresh, true)) {
                try f.emit(.computer_refresh);
            }
            const guide_lbl = s.local("Open CuaDriver permission guide", "打开 CuaDriver 权限指南");
            const gw = @min(@max(0, pbtn_r.w - rw - w.ControlMetrics.glass_gap), try l.buttonWidth(c, guide_lbl, .external_link));
            if (gw >= 80 and try l.glassButton(c, id("cua.perm_guide"), rect(pbtn_r.x + rw + w.ControlMetrics.glass_gap, pbtn_r.y, gw, 28), guide_lbl, .external_link, true)) {
                try f.emit(.{ .open_url = "https://github.com/trycua/cua" });
            }
        }

        try p.cardDivider();
    }

    // Row 5: Collapsible Technical Details footer row (inside the same card)
    const auto_open_details = installing or (m.equal(job.status, "failed") and has_logs);
    var details_open = s.cua_details_open or auto_open_details;
    p.y += 4;
    const det_r = p.spacedRow(32, if (details_open) 4 else 6);
    if (!det_r.intersect(p.view).isEmpty()) {
        const det_in = try c.control(id("cua.details.toggle"), det_r, true);
        try c.focusRing(det_in.focused, det_r, 8);
        if (det_in.clicked) {
            s.cua_details_open = !s.cua_details_open;
            details_open = s.cua_details_open or auto_open_details;
            c.requestFrame();
        }
        const ink = if (det_in.hovered) c.palette.text else c.palette.text_muted;
        const rotation = try c.tweenInteractive(id("cua.details.chevron"), if (details_open) 1 else 0, if (details_open) 0.22 else 0.16, if (details_open) .disclosureOpen else .softEase);
        try l.rotatedIcon(c, .chevron_right, rect(det_r.x, det_r.y + (det_r.h - 12.5) / 2, 12.5, 12.5), c.palette.text_subtle, rotation * std.math.pi / 2);
        const default_tag: m.Str = if (builtin.os.tag == .macos or std.ascii.eqlIgnoreCase(perm.platform, "darwin")) "CuaDriver.app" else "cua-driver";
        const right_tag: m.Str = if (!details_open)
            ""
        else if (drv.app_bundle_path.len > 0)
            baseName(drv.app_bundle_path)
        else if (drv.binary_path.len > 0)
            baseName(drv.binary_path)
        else if (drv.installed)
            default_tag
        else
            "";
        const tag_w: f32 = if (right_tag.len > 0) @min(det_r.w * 0.45, 160) else 0;
        try c.labelWeight(rect(det_r.x + 18, det_r.y, @max(1, det_r.w - 22 - tag_w), det_r.h), s.local("Technical details", "技术详情"), 12, w.numericWeight(560), ink, false);
        if (right_tag.len > 0) {
            try c.labelStyled(rect(det_r.right() - tag_w, det_r.y, tag_w, det_r.h), right_tag, .{ .px = 11, .mono = true, .color = c.palette.text_subtle, .align_x = .right });
        }
    }

    if (try l.Disclosure.begin(p, id("cua.details.disclosure"), details_open)) |disc| {
        // Metadata box
        const KvItem = struct { k: m.Str, v: m.Str };
        var kvs: [5]KvItem = undefined;
        var kv_len: usize = 0;
        kvs[kv_len] = .{ .k = s.local("MCP server", "MCP 网关"), .v = "kephal_computer" };
        kv_len += 1;
        if (drv.binary_path.len > 0) {
            kvs[kv_len] = .{ .k = s.local("Driver binary", "驱动路径"), .v = drv.binary_path };
            kv_len += 1;
        }
        if (drv.app_bundle_path.len > 0) {
            kvs[kv_len] = .{ .k = s.local("App bundle", "应用包路径"), .v = drv.app_bundle_path };
            kv_len += 1;
        }
        if (perm.attribution.len > 0) {
            kvs[kv_len] = .{ .k = s.local("TCC attribution", "权限归属"), .v = perm.attribution };
            kv_len += 1;
        }
        if (drv.daemon_running and drv.daemon_pid > 0) {
            kvs[kv_len] = .{ .k = s.local("Daemon PID", "守护进程 PID"), .v = try f.fmt("{d}", .{drv.daemon_pid}) };
            kv_len += 1;
        }
        const kv_box = p.row(14 + l.num(kv_len) * 20);
        if (!kv_box.intersect(p.view).isEmpty()) {
            try c.border(kv_box, 8, c.palette.code_bg, c.palette.border_subtle, 1 / c.scale);
            const inner = kv_box.inset(.symmetric(11, 7));
            const key_w: f32 = @min(136, inner.w * 0.34);
            for (kvs[0..kv_len], 0..) |kv, ki| {
                const ky = inner.y + l.num(ki) * 20;
                try c.labelWeight(rect(inner.x, ky, key_w, 18), kv.k, 11.5, .medium, c.palette.text_subtle, false);
                try c.labelStyled(rect(inner.x + key_w + 8, ky, @max(1, inner.w - key_w - 8), 18), kv.v, .{ .px = 11.5, .mono = true, .color = c.palette.text_muted });
            }
        }

        // Custom driver path + Save
        const cfg_r = p.row(30);
        if (!cfg_r.intersect(p.view).isEmpty()) {
            const lbl_w: f32 = @min(144, cfg_r.w * 0.28);
            const save_lbl = s.tr(.save);
            const save_w = try l.buttonWidth(c, save_lbl, .save);
            try c.labelWeight(rect(cfg_r.x, cfg_r.y, @max(1, lbl_w - 8), 30), s.local("Custom driver path", "自定义驱动路径"), 12, .medium, c.palette.text_muted, false);
            const inp_w = @max(60, cfg_r.w - lbl_w - save_w - 8);
            _ = try w.textInput(c, path_key, rect(cfg_r.x + lbl_w, cfg_r.y, inp_w, 30), path_ed, .{ .placeholder = "/usr/local/bin/cua-driver", .font = .{ .px = 12, .mono = true } });
            if (try l.accentButton(c, id("cua.save_config"), rect(cfg_r.right() - save_w, cfg_r.y, save_w, 30), save_lbl, .save, !installing)) {
                var next_cfg = comp.config;
                next_cfg.driver_path = std.mem.trim(u8, path_ed.text(), " \t");
                try f.emit(.{ .computer_set_config = next_cfg });
            }
        }

        // Inspect computer tools
        const tools_count = if (s.data.computer_tools.len > 0) s.data.computer_tools.len else s.data.computer_tools_count;
        const tools_desc = if (tools_count > 0)
            try f.fmt("{d} {s}", .{ tools_count, s.local("guarded desktop tools exposed to agents", "项受控桌面工具已暴露给智能体") })
        else
            s.local("Inspect available guarded tools exposed by cua-driver.", "查看 cua-driver 提供的受控桌面操作工具。");
        const tools_r = p.spacedRow(30, 12);
        if (!tools_r.intersect(p.view).isEmpty()) {
            const btn_lbl = s.local("Inspect tools", "查看工具");
            const bw = try l.buttonWidth(c, btn_lbl, .wrench);
            try c.label(rect(tools_r.x, tools_r.y, @max(1, tools_r.w - bw - 10), 30), tools_desc, 12, c.palette.text_muted, false);
            if (try l.glassButton(c, id("cua.list_tools"), rect(tools_r.right() - bw, tools_r.y + 1, bw, 28), btn_lbl, .wrench, true)) {
                try f.emit(.computer_list_tools);
            }
        }
        if (s.data.computer_tools.len > 0) {
            try l.wrapNote(p, try std.mem.join(c.temp(), " · ", s.data.computer_tools), c.palette.text_muted);
            p.pad(4);
        }
        const gh_row = p.spacedRow(28, 8);
        if (!gh_row.intersect(p.view).isEmpty()) {
            const gh_lbl = s.local("View trycua/cua on GitHub", "在 GitHub 查看 trycua/cua");
            const ghw = @min(gh_row.w, try l.buttonWidth(c, gh_lbl, .external_link));
            if (try l.glassButton(c, id("cua.github"), rect(gh_row.x, gh_row.y, ghw, 28), gh_lbl, .external_link, true)) {
                try f.emit(.{ .open_url = "https://github.com/trycua/cua" });
            }
        }
        p.pad(4);
        try disc.finish();
    }

    // 2. Built-in safety guardrails card (4 hairline-divided rows matching Screenshot 4 verbatim)
    try p.section(s.local("Active safety guards", "内置安全防护"));
    const active_lbl = s.local("Active", "运行中");
    const active_pw = try pillWidth(c, active_lbl, 10.5, 7);
    const guards = [_][2]m.Str{
        .{
            s.local("Unified guarded gateway", "统一安全入口"),
            s.local("All desktop actions pass through a single guarded channel, preventing duplicate tool conflicts.", "所有桌面操作均通过统一受控通道执行，自动避免重复工具冲突。"),
        },
        .{
            s.local("Bypass protection", "防绕过拦截"),
            s.local("Blocks agents from simulating mouse or keyboard input directly through shell scripts.", "自动拦截智能体通过命令行脚本私自模拟鼠标或键盘操作。"),
        },
        .{
            s.local("Password & system shortcut protection", "密码与系统热键保护"),
            s.local("Refuses typing into password or secure fields and blocks lock-screen, logout, and sleep shortcuts.", "禁止向密码框或敏感输入区写入内容，并拦截锁屏、注销和休眠等系统快捷键。"),
        },
        .{
            s.local("User-first control", "人工操作优先"),
            s.local("Automatically yields whenever you are using the mouse or keyboard, preferring non-intrusive background actions.", "检测到你正在操作键鼠时自动避让，不抢占前台焦点，优先使用无打扰后台操作。"),
        },
    };
    for (guards, 0..) |g_item, gi| {
        const gr = try p.flatRow(g_item[0], g_item[1], active_pw, 20, gi + 1 < guards.len);
        if (!gr.intersect(p.view).isEmpty()) {
            try statusPill(c, gr, active_lbl, .success, 10.5);
        }
    }
}

fn localizeInstallError(s: *const m.SettingsState, f: anytype, raw: m.Str) !m.Str {
    if (m.equal(raw, "Driver installer exited with an error. See the log below."))
        return s.local("Driver installation failed. See the log below.", "驱动安装或更新失败，请查看下方日志。");
    if (s.language() == .en) return raw;
    if (m.equal(raw, "Driver installation timed out."))
        return "驱动安装超时，请检查网络后重试。";
    if (m.equal(raw, "The selected driver is managed outside Kephal. Update it at its original location."))
        return "驱动路径与默认安装位置不一致。请检查路径，或通过原安装方式更新。";
    if (m.equal(raw, "Could not find bash in PATH or standard system directories. Install bash or add it to PATH."))
        return "未在 PATH 或系统目录中找到 bash，请先安装 bash 或将其加入 PATH。";
    if (m.equal(raw, "Driver installer finished, but cua-driver binary was not found. See the log below.") or
        m.equal(raw, "Driver installer finished, but cua-driver was not found. See the log below."))
        return "驱动安装已完成，但未找到 cua-driver 可执行文件，请查看下方日志。";
    if (m.equal(raw, "The driver did not report the requested version."))
        return "已安装驱动未返回预期版本，请查看下方日志。";
    if (m.equal(raw, "The installed driver could not be verified. See the log below."))
        return "已安装驱动校验失败，请查看下方日志。";
    if (m.equal(raw, "Failed to download the cua-driver installer. See the log below."))
        return "下载驱动安装脚本失败，请检查网络后重试。";
    if (m.equal(raw, "Driver recovery failed. The previous bundle was kept at the path in the log."))
        return "驱动回滚恢复失败，旧版本已保留在日志所示路径。";

    const prefixes = [_]struct { en: m.Str, zh: m.Str }{
        .{ .en = "Driver installer exited with ", .zh = "驱动安装或更新失败：" },
        .{ .en = "Failed to download cua-driver installer: ", .zh = "下载驱动安装脚本失败：" },
        .{ .en = "Failed to launch driver installer ", .zh = "启动驱动安装器失败：" },
        .{ .en = "Driver installer finished, but cua-driver was not found at ", .zh = "驱动安装已完成，但未找到 cua-driver：" },
        .{ .en = "Installed driver could not be executed ", .zh = "无法运行已安装的驱动：" },
        .{ .en = "Installed driver failed verification ", .zh = "已安装驱动校验失败：" },
        .{ .en = "Installed driver at ", .zh = "驱动版本校验失败：" },
    };
    for (prefixes) |item| {
        if (std.mem.startsWith(u8, raw, item.en)) {
            return try f.fmt("{s}{s}", .{ item.zh, raw[item.en.len..] });
        }
    }
    return raw;
}

test "desktop driver progress follows only the current percentage in the download output" {
    const t = std.testing;
    try t.expectEqualStrings("22.3%", downloadPercent(.{ .logs = &.{"#############                       22.3% "} }).?);
    try t.expectEqualStrings("0.0%", downloadPercent(.{ .logs = &.{"               0.0%"} }).?);
    try t.expect(downloadPercent(.{ .logs = &.{ "100.0%", "Verifying download..." } }) == null);
    try t.expect(downloadPercent(.{ .logs = &.{"##O#-#"} }) == null);
    try t.expect(downloadPercent(.{ .logs = &.{"warning 40%"} }) == null);
}

test "desktop driver log keeps its gap, follows new output and respects manual scrolling" {
    const t = std.testing;
    const Tester = ui.tester.Tester;
    const Fixture = struct {
        fn draw(c: *w.UiContext, r: w.Rect) !void {
            const s: *m.SettingsState = @ptrCast(@alignCast(c.user_data.?));
            _ = try m.paintSettingsModal(c, r, s);
        }
        fn bounds(a: *Tester, key: u64) !w.Rect {
            for (a.ctx.layout.regions.items) |region| {
                if (region.id != key) continue;
                const r = region.rect.intersect(region.clip);
                if (!r.isEmpty()) return r;
            }
            return error.MissingDriverControl;
        }
    };
    const a = try Tester.init(t.allocator, 1600, 1000, true);
    defer a.deinit();
    var state = m.SettingsState.init(t.allocator);
    defer state.deinit();
    const lines = [_]m.Str{ "starting", "1", "2", "3", "4", "5", "6", "7", "8", "9", "10", "11", "12", "13" };
    state.prefs.Language = "zh-CN";
    state.data.computer = .{
        .status = .{ .installed = true, .version = "0.73.6" },
        .install = .{ .id = "a", .status = "running", .action = "update", .target_version = "0.73.7", .logs = lines[0..1] },
    };
    state.show(.automation);
    a.setView(Fixture.draw, &state);
    try a.frame();
    for (0..25) |_| try a.advance(16);
    const auto_y = (try Fixture.bounds(a, id("cua.auto_check"))).y;
    const job = &state.data.computer.?.install;
    job.logs = lines[0..12];
    try a.advance(200);
    const view = try Fixture.bounds(a, id("cua.log.pane"));
    const cancel = try Fixture.bounds(a, id("cua.install.cancel"));
    try t.expect(view.y - cancel.bottom() >= 32);
    try t.expectEqual(auto_y, (try Fixture.bounds(a, id("cua.auto_check"))).y);
    const scroll = &state.computer_logs_scroll;
    try t.expectEqual(scroll.height - view.h, scroll.offset);
    try a.trackpad(view.x + 20, view.y + 20, -54);
    try a.advance(16);
    try a.endTrackpad(false);
    try a.advance(16);
    const offset = scroll.offset;
    try t.expect(offset < scroll.height - view.h);
    job.logs = &lines;
    try a.advance(200);
    try t.expectEqual(offset, scroll.offset);
    job.id = "b";
    try a.advance(200);
    try t.expectEqual(scroll.height - view.h, scroll.offset);
}

test "desktop driver failure banner localizes actionable diagnostics in EN and ZH" {
    const t = std.testing;
    const Fmt = struct {
        a: std.mem.Allocator,
        bufs: std.ArrayList([]u8) = .empty,
        fn deinit(self: *@This()) void {
            for (self.bufs.items) |b| self.a.free(b);
            self.bufs.deinit(self.a);
        }
        fn fmt(self: *@This(), comptime pattern: []const u8, args: anytype) !m.Str {
            const s = try std.fmt.allocPrint(self.a, pattern, args);
            try self.bufs.append(self.a, s);
            return s;
        }
    };
    var f: Fmt = .{ .a = t.allocator };
    defer f.deinit();

    var state = m.SettingsState.init(t.allocator);
    defer state.deinit();

    state.prefs.Language = "en";
    try t.expectEqualStrings(
        "Driver installation failed. See the log below.",
        try localizeInstallError(&state, &f, "Driver installer exited with an error. See the log below."),
    );
    try t.expectEqualStrings(
        "Failed to download cua-driver installer: HTTP 503",
        try localizeInstallError(&state, &f, "Failed to download cua-driver installer: HTTP 503"),
    );

    state.prefs.Language = "zh-CN";
    try t.expectEqualStrings(
        "未在 PATH 或系统目录中找到 bash，请先安装 bash 或将其加入 PATH。",
        try localizeInstallError(&state, &f, "Could not find bash in PATH or standard system directories. Install bash or add it to PATH."),
    );
    try t.expectEqualStrings(
        "下载驱动安装脚本失败：HTTP 503",
        try localizeInstallError(&state, &f, "Failed to download cua-driver installer: HTTP 503"),
    );
    try t.expectEqualStrings(
        "驱动安装或更新失败：status 127: /bin/bash: No such file or directory",
        try localizeInstallError(&state, &f, "Driver installer exited with status 127: /bin/bash: No such file or directory"),
    );
}
