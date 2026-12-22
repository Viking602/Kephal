const std = @import("std");
const ui = @import("ui");
const w = ui.widgets;
const m = @import("mod.zig");
const l = @import("controls.zig");
const usage_tab = @import("usage_tab.zig");
const Pane = l.Pane;
const rect = w.rect;
const id = m.id;
pub const presets = [_]m.Theme{ .spring_missive, .nebula, .graphite, .velvet_eclipse, .glacier_violet, .wonder_horizon, .aurora_slate };
pub const theme_names = [_]m.Str{ "spring-missive", "nebula-glass", "graphite", "velvet-eclipse", "glacier-violet", "wonder-horizon", "aurora-slate" };
pub const runtime_ids = [_]m.Str{ "codex", "agy", "claude", "dim", "pi", "opencode" };
pub const runtime_names = [_]m.Str{ "Codex", "AGY", "Claude Code", "DimAgent", "pi", "OpenCode 2" };
pub fn runtime(data: *const m.SettingsData, name: m.Str) ?m.protocol.RuntimeInfo {
    for (data.runtimes) |rt| {
        if (m.equal(m.protocol.canonicalRuntimeId(m.fallback(rt.ID, rt.Name)), name)) return rt;
    }
    return null;
}
pub fn paint(p: *Pane) !void {
    switch (p.f.s.tab) {
        .appearance => try appearance(p),
        .agents => try agents(p),
        .shortcuts => try shortcuts(p),
        .data_storage => try storage(p),
        .usage => try usage_tab.paint(p),
        .about => try about(p),
        else => unreachable,
    }
}
fn appearance(p: *Pane) !void {
    const f = p.f;
    const c = f.c;
    const s = f.s;
    const pref = &s.prefs;
    const previews = @import("appearance_previews.zig");

    try p.heading(s.local("Appearance", "外观"), null);
    try previews.modes(p);
    try p.heading(s.local("Color theme", "配色主题"), null);
    try previews.themes(p);
    p.y += 8;

    try p.section(s.local("Interface & Language", "界面与语言"));
    const language = try p.flatRow(
        s.tr(.language),
        s.local("Display language for the workbench and preferred language for websites.", "设置工作台的显示语言和内嵌浏览器的首选语言。"),
        156,
        30,
        true,
    );
    if (try p.segmentAt(id("language"), language, &.{ "简体中文", "English" }, @intFromBool(s.language() == .en))) |i| {
        pref.Language = if (i == 1) "en" else "zh-Hans";
        try f.emit(.{ .set_language = s.language() });
    }
    if (try previews.sliderRow(
        p,
        id("glass"),
        s.local("Glass transparency", "毛玻璃透明度"),
        s.local("Adjust translucency of topbar, sidebar, canvas, floating composer, and dialogs (0% solid, 60% default, 100% ultra clear).", "调节顶栏、侧栏、主画布、悬浮输入框与弹窗的毛玻璃通透度（0% 纯实心隐藏壁纸，默认 60%，100% 极致通透）。"),
        .glass,
        pref.GlassTransparency orelse 60,
        true,
    )) |v| {
        pref.GlassTransparency = v;
        try f.emit(.{ .set_glass_transparency = v });
    }
    if (s.system_reduce_transparency or s.data.system_reduce_transparency) {
        const note = s.local("System Reduce Transparency is active and currently overrides glass effects.", "系统已开启降低透明度，毛玻璃表面将显示为实心。");
        var lines = try c.text.layoutLines(c.temp(), note, .{ .px = 11.5 * c.scale }, p.body.w * c.scale, .word, false);
        defer lines.deinit();
        lines.line_height = 11.5 * 1.4 * c.scale;
        const r = p.row(l.num(lines.metrics.line_count) * 11.5 * 1.4);
        try lines.emitGlyphs(c.scene, r.x * c.scale, r.y * c.scale, c.palette.warning);
    }
    const motion = try p.flatRow(
        s.local("Reduce motion", "减少动效"),
        s.local("Disable shimmer, animated status icons, and spring animations (follows system Reduce Motion).", "关闭流光、动态状态图标与面板弹性动画（跟随系统「减少动态效果」）。"),
        44,
        24,
        false,
    );
    if (try p.toggleAt(id("reduce.motion"), motion, pref.ReduceMotion)) |v| {
        pref.ReduceMotion = v;
        c.scheduler.reduce_motion = v;
        try f.emit(.{ .set_reduce_motion = v });
    }
    try p.section(s.local("Wallpaper", "壁纸"));
    try previews.wallpaperSection(p);

    try p.section(s.local("Typography", "字体与排版"));
    try previews.fontPickerRow(
        p,
        id("ui.font"),
        s.tr(.ui_font),
        s.local("Chat and interface text follow your system font by default. Choose any installed or bundled font.", "聊天和界面默认跟随系统，可选择任意已安装字体或内置字体。"),
        false,
        true,
    );
    try previews.fontPickerRow(
        p,
        id("code.font"),
        s.tr(.code_font),
        s.local("Code, the editor, terminal and file paths use the system monospace font by default.", "代码、编辑器、终端与文件路径默认使用系统等宽字体，也可自行选择。"),
        true,
        true,
    );
    try previews.chatFontSizeRow(p);
    const fold = try p.flatRow(s.tr(.auto_fold_steps), s.tr(.auto_fold_steps_note), 44, 24, false);
    if (try p.toggleAt(id("chat.auto_fold"), fold, pref.AutoFoldSteps)) |v| {
        pref.AutoFoldSteps = v;
        try f.emit(.{ .set_auto_fold = v });
    }
    try previews.typographyPreview(p);

    try p.section(s.local("Streaming text", "流式文本动效"));
    try previews.streamingTextSection(p);

    try titleGeneration(p);
    try @import("model_studio.zig").paintJevIntegrationSection(p, "general.jev", true);
    try notifications(p);
    if (s.data.supports_tray) {
        try p.section(s.local("System tray", "系统托盘"));
        const tray_row = try p.flatRow(
            s.local("Close window to system tray", "关闭窗口时隐藏到系统托盘"),
            s.local(
                "Keep Kephal running in the background tray when closing the window. Exits directly if no StatusNotifier tray host is active.",
                "关闭主窗口时最小化到系统托盘并在后台保持运行；若当前桌面没有 StatusNotifier 托盘宿主，将直接退出。",
            ),
            44,
            24,
            false,
        );
        if (try p.toggleAt(id("tray.close_to_tray"), tray_row, pref.CloseToTray)) |v| {
            pref.CloseToTray = v;
            try f.emit(.{ .set_close_to_tray = v });
        }
        if (pref.CloseToTray and !s.data.tray_available) {
            try l.banner(p, s.local(
                "No StatusNotifier system tray host detected — closing the window will exit directly.",
                "当前未检测到 StatusNotifier 系统托盘宿主，关闭窗口时将直接退出。",
            ), .info);
        }
    }
    try p.section(s.local("Workspace defaults", "工作区默认设置"));
    const diff = try p.flatRow(s.local("Diff view layout", "差异视图布局"), s.local("Choose inline or side-by-side diffs.", "选择行内显示或并排对照差异。"), 196, 30, false);
    if (try p.segmentAt(id("diff.split"), diff, &.{ s.local("Unified view", "统一视图"), s.local("Split view", "分栏视图") }, @intFromBool(pref.DiffSplit))) |i| {
        pref.DiffSplit = i == 1;
        try f.emit(.{ .set_diff_split = pref.DiffSplit });
    }
}

fn titleGeneration(p: *Pane) !void {
    const f = p.f;
    const s = f.s;
    const cfg = &s.data.settings.title_generator;
    try p.section(s.local("Session title generation", "会话标题生成"));
    const enabled = try p.flatRow(s.local("Auto-generate session title", "自动生成任务标题"), s.local("Automatically summarize the first message into a concise session title.", "根据首条消息自动生成简洁的任务标题。"), 44, 24, true);
    if (try p.toggleAt(id("title.enabled"), enabled, !cfg.disabled)) |v| {
        cfg.disabled = !v;
        try f.emit(.{ .set_title_generator = cfg.* });
    }
    const area = try p.flatRow(s.local("Title generation model", "标题生成模型"), s.local("Choose which agent and model generate session titles. Defaults to a fast lightweight model.", "选择用于生成会话标题的 Agent 与模型，默认自动挑选轻量快速模型。"), 256, 30, false);
    if (area.intersect(p.view).isEmpty()) return;
    const custom = cfg.runtime.len > 0 or cfg.model.len > 0;
    if (custom and try l.pickerReset(f.c, id("title.reset"), rect(area.right() - 66, area.y + 2, 66, 26), s.local("Reset", "重置"))) {
        cfg.runtime = "";
        cfg.model = "";
        try f.emit(.{ .set_title_generator = cfg.* });
    }
    if (try l.modelPicker(p, id("title.model"), area.inset(.{ .right = if (custom) 72 else 0 }), .{ .provider = cfg.runtime, .model = cfg.model }, s.local("Auto (fast model)", "自动选择轻量模型"), false)) |choice| {
        cfg.runtime = choice.provider;
        cfg.model = choice.model;
        try f.emit(.{ .set_title_generator = cfg.* });
    }
}

fn notifications(p: *Pane) !void {
    const f = p.f;
    const s = f.s;
    const cfg = &s.data.notifications;
    try p.section(s.local("Desktop notifications", "桌面通知"));
    const row = try p.flatRow(
        s.local("Enable desktop notifications", "启用桌面通知"),
        s.local("Notify via system notifications when Agent tasks complete, wait for input, or hit errors while Kephal is in the background or on another session.", "当 Kephal 处于后台或正在查看其他会话时，通过系统通知提醒 Agent 任务完成、等待输入或执行出错。"),
        if (cfg.disable_all) 44 else 188,
        28,
        !cfg.disable_all or s.data.notification_permission_denied,
    );
    if (!cfg.disable_all and try l.settingsGlassButton(f.c, id("notify.test"), row.inset(.{ .right = 56 }), s.local("Send test", "发送测试"), .bell_ring, true)) try f.emit(.test_notification);
    if (try p.toggleAt(id("notify.enabled"), row, !cfg.disable_all)) |v| {
        cfg.disable_all = !v;
        try f.emit(.{ .set_notifications = cfg.* });
    }
    if (s.data.notification_permission_denied) try l.banner(p, s.local("System notifications are disabled for Kephal in OS settings. Task status still displays normally inside Kephal.", "操作系统已禁用 Kephal 的系统通知权限，任务状态仍会在 Kephal 界面中正常显示。"), .warning);
    const fraction = try f.c.tween(id("notify.disclosure"), if (cfg.disable_all) 0 else 1, if (cfg.disable_all) 0.19 else 0.24, if (cfg.disable_all) .easeInOut else .disclosureOpen);
    if (fraction <= 0) return;
    const start = p.y;
    const mem = try f.c.memory(id("notify.height"));
    const old_clip = f.c.layer.clip;
    const clip = rect(p.body.x, start, p.body.w, if (fraction >= 1) 2000 else @max(1, mem.scalar) * fraction);
    f.c.layer.clip = old_clip.intersect(clip);
    try f.c.scene.pushClip(f.c.pixels(clip), 0);
    defer {
        f.c.scene.popClip() catch unreachable;
        f.c.layer.clip = old_clip;
    }
    const descriptions = [_]m.Str{ s.local("Notify when an agent completes a task.", "智能体完成任务时通知。"), s.local("Notify when an agent pauses for approval, confirmation, or additional input.", "智能体等待审批、确认或输入时通知。"), s.local("Notify when an agent run fails, is blocked, or needs attention.", "智能体出错、受阻或需要关注时通知。"), s.local("Play the system alert sound when a desktop notification arrives.", "收到桌面通知时播放系统提示音。") };

    const labels = [_]m.Str{ s.local("Task completed", "任务完成"), s.local("Waiting for input", "等待输入"), s.local("Errors and failures", "错误与失败"), s.local("Notification sound", "通知声音") };
    for (labels, [_]*bool{ &cfg.disable_completed, &cfg.disable_waiting_input, &cfg.disable_error, &cfg.mute_sound }, 0..) |label, disabled, i| {
        if (try p.toggleAt(w.childId(id("notifications"), i), try p.flatRow(label, descriptions[i], 32, 18, i + 1 < labels.len), !disabled.*)) |v| {
            disabled.* = !v;
            try f.emit(.{ .set_notifications = cfg.* });
        }
    }
    const height = p.y - start;
    (try f.c.memory(id("notify.height"))).scalar = height;
    p.y = start + height * fraction;
}
fn shortVersion(raw: m.Str) m.Str {
    var words = std.mem.tokenizeAny(u8, raw, " ()\t\r\n");
    while (words.next()) |word| {
        const version = std.mem.trimStart(u8, word, "vV");
        if (version.len > 0 and std.ascii.isDigit(version[0]) and std.mem.indexOfScalar(u8, version, '.') != null)
            return version;
    }
    return std.mem.trim(u8, raw, " \t\r\n");
}

fn unavailableLabel(s: *const m.SettingsState, key: m.Str, rt: m.protocol.RuntimeInfo) m.Str {
    if (m.equal(key, "opencode") and std.mem.startsWith(u8, shortVersion(rt.Version), "1."))
        return s.local("Requires v2", "需要 v2");
    return s.local("Not installed", "未安装");
}

fn agentDisplayName(ridx: usize) m.Str {
    const names = [_]m.Str{ "Codex", "AGY", "Claude Code", "DimAgent", "Pi", "OpenCode 2" };
    return names[ridx];
}

// Visual order on the Agent Providers tab: Codex | Claude Code | AGY | Pi | DimAgent | OpenCode
// while preserving `runtime_ids` indices for widget IDs (`agents[0]=codex`, `agents[1]=agy`, ...).
const agent_display_order = [_]usize{ 0, 2, 1, 4, 3, 5 };

const perm_mode_values = [_]m.Str{ "approval-required", "auto-accept-edits", "auto", "full-access" };

fn normalizePermModeIndex(raw: m.Str) usize {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return 3;
    if (std.ascii.eqlIgnoreCase(trimmed, "approval-required") or
        std.ascii.eqlIgnoreCase(trimmed, "default") or
        std.ascii.eqlIgnoreCase(trimmed, "ask") or
        std.ascii.eqlIgnoreCase(trimmed, "supervised") or
        std.ascii.eqlIgnoreCase(trimmed, "plan")) return 0;
    if (std.ascii.eqlIgnoreCase(trimmed, "auto-accept-edits") or
        std.ascii.eqlIgnoreCase(trimmed, "acceptedits") or
        std.ascii.eqlIgnoreCase(trimmed, "accept-edits") or
        std.ascii.eqlIgnoreCase(trimmed, "auto_edit")) return 1;
    if (std.ascii.eqlIgnoreCase(trimmed, "auto") or
        std.ascii.eqlIgnoreCase(trimmed, "auto-review")) return 2;
    return 3;
}

fn permModeShortLabel(s: *const m.SettingsState, idx: usize) m.Str {
    return switch (idx) {
        0 => s.local("Supervised", "需审批"),
        1 => s.local("Accept edits", "允许编辑"),
        2 => s.local("Auto", "自动审批"),
        else => s.local("Full access", "完全访问"),
    };
}

fn permModeDesc(s: *const m.SettingsState, key: m.Str, idx: usize) m.Str {
    if (m.equal(key, "codex")) return switch (idx) {
        0 => s.local("Read-only sandbox: Codex asks before editing files or running commands.", "只读沙箱：Codex 在编辑文件或执行命令前请求审批。"),
        1 => s.local("Workspace-write sandbox: auto-approves edits inside project; asks before commands.", "工作区可写沙箱：自动批准项目内文件编辑，执行命令前确认。"),
        2 => s.local("Workspace-write sandbox: Codex auto-review approves routine actions and asks when unsure.", "工作区可写沙箱：自动审查常规操作，不确定时询问确认。"),
        else => s.local("No sandbox: Codex runs commands and file edits without asking.", "无沙箱限制：Codex 无提示运行命令并修改文件。"),
    };
    if (m.equal(key, "claude")) return switch (idx) {
        0 => s.local("Read-only plan mode: inspects code without editing files.", "只读规划模式：仅检查代码而不修改文件。"),
        1 => s.local("Auto-approves workspace file edits (acceptEdits); other actions remain restricted.", "自动批准工作区文件编辑，其他操作仍受限。"),
        2 => s.local("Claude auto mode: a classifier approves routine actions automatically.", "Claude 自动模式：自动批准常规开发操作。"),
        else => s.local("Runs commands and edits without prompts. Independent code reviewers stay read-only.", "无提示执行命令与文件编辑，独立审查器仍保持只读。"),
    };
    if (m.equal(key, "pi")) return switch (idx) {
        0 => s.local("Asks before file edits, shell commands, and external tool executions.", "在文件编辑、Shell 命令与外部工具执行前请求审批。"),
        1 => s.local("Auto-approves workspace file edits; asks before running bash/powershell commands.", "自动批准工作区文件编辑；运行 bash/powershell 命令前确认。"),
        2 => s.local("Auto-approves routine edits and safe commands; confirms destructive shell commands.", "自动批准常规编辑与安全命令，破坏性命令仍需确认。"),
        else => s.local("Runs Pi's full toolset (read, edit, write, bash/powershell) without confirmation prompts.", "无提示运行 Pi 完整工具集（read、edit、write、bash/powershell）。"),
    };
    return switch (idx) {
        0 => s.local("Follows CLI default policy without auto-approval.", "遵循 CLI 默认策略，不自动批准操作。"),
        1 => s.local("Auto-approves file edits; other actions follow policy.", "自动批准文件编辑，其他操作遵循默认策略。"),
        2 => s.local("Auto mode: approves routine workspace edits and safe commands.", "自动审批模式：自动批准常规工作区编辑与安全命令。"),
        else => s.local("Allows commands and edits without confirmation prompts.", "无提示允许执行命令和文件编辑。"),
    };
}

fn runtimeSupportsSpeed(key: m.Str) bool {
    return m.equal(key, "codex") or m.equal(key, "pi") or m.equal(key, "dim");
}

fn normalizeSpeedTierIndex(raw: m.Str) usize {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (std.ascii.eqlIgnoreCase(trimmed, "fast") or std.ascii.eqlIgnoreCase(trimmed, "priority")) return 1;
    if (std.ascii.eqlIgnoreCase(trimmed, "ultrafast") or std.ascii.eqlIgnoreCase(trimmed, "ultra") or std.ascii.eqlIgnoreCase(trimmed, "turbo")) return 2;
    return 0;
}

fn runtimeArgsPlaceholder(key: m.Str) m.Str {
    if (m.equal(key, "codex")) return "--enable web_search_request";
    if (m.equal(key, "claude")) return "--max-budget-usd 5";
    if (m.equal(key, "pi")) return "--tools +codemode";
    if (m.equal(key, "dim")) return "--model anthropic/claude-sonnet-4-6";
    return "--verbose";
}

const IconChoice = struct {
    label: m.Str,
    icon: ?w.IconId = null,
    icon_color: ?w.Color = null,
    tint_fill: ?w.Color = null,
    tint_rim: ?w.Color = null,
};

fn measureIconChoices(c: *w.UiContext, items: []const IconChoice) !f32 {
    var total: f32 = 5 + (if (items.len > 1) @as(f32, 2) * l.num(items.len - 1) else 0);
    for (items) |item| {
        const m_sz = try c.text.measure(item.label, .{ .px = 12 * c.scale, .weight = w.numericWeight(540) }, 0);
        const icon_w: f32 = if (item.icon != null) 18 else 0;
        total += @ceil(m_sz.width / c.scale) + icon_w + 20;
    }
    return total;
}

fn iconSegmentedControl(p: *Pane, key: u64, r: w.Rect, items: []const IconChoice, active: usize) !?usize {
    if (items.len == 0 or r.intersect(p.view).isEmpty()) return null;
    const c = p.f.c;
    const pal = c.palette;
    const track_h: f32 = 31;
    const track = rect(r.x, r.y + (r.h - track_h) / 2, r.w, track_h);
    const inner = track.inset(.all(2.5));
    const gap: f32 = if (items.len > 1) 2 else 0;
    const avail_w = @max(1, inner.w - gap * l.num(items.len - 1));
    const tiles = try c.temp().alloc(w.Rect, items.len);
    var natural: f32 = 0;
    for (items, tiles) |item, *tile| {
        const m_sz = try c.text.measure(item.label, .{ .px = 12 * c.scale, .weight = w.numericWeight(540) }, 0);
        const icon_w: f32 = if (item.icon != null) 18 else 0;
        tile.* = inner;
        tile.w = @ceil(m_sz.width / c.scale) + icon_w + 20;
        natural += tile.w;
    }
    const extra = @max(0, avail_w - natural) / l.num(items.len);
    const shrink = @min(1, avail_w / @max(1, natural));
    var x = inner.x;
    for (tiles) |*tile| {
        tile.x = x;
        tile.w = tile.w * shrink + extra;
        x = tile.right() + gap;
    }

    var next = @min(active, items.len - 1);
    for (tiles, 0..) |tile, i| {
        const seg_id = w.childId(key, i);
        const v = try c.control(seg_id, tile, true);
        if (v.clicked) next = i;
        for (c.events.items) |ev| if (ev.target == seg_id and ev.input == .key) {
            const code = ev.input.key.code;
            next = switch (code) {
                .right => (i + 1) % items.len,
                .left => (i + items.len - 1) % items.len,
                .home => 0,
                .end => items.len - 1,
                else => continue,
            };
            _ = c.layout.setFocus(w.childId(key, next));
        };
    }

    const sel = tiles[next];
    var pill = try c.elasticPillFor(key, next, rect(sel.x - inner.x, sel.y - inner.y, sel.w, sel.h), true, 0.15, c.focus_visible);
    pill.x += inner.x;
    pill.y += inner.y;

    const trk = ui.glass.choiceTrackColors(pal);
    try c.border(track, track.h / 2, trk.bg, trk.rim, 1);
    try ui.glass.paintLiquidActivePill(c, pill, inner.h / 2, 1);
    if (items[next].tint_fill != null or items[next].tint_rim != null) {
        try c.border(pill, inner.h / 2, items[next].tint_fill orelse @as(w.Color, @splat(0)), items[next].tint_rim orelse @as(w.Color, @splat(0)), 1);
    }

    for (items, tiles, 0..) |item, tile, i| {
        const seg_id = w.childId(key, i);
        const sel_i = i == next;
        const hovered = c.hovered == seg_id;
        if (!sel_i and hovered) {
            try c.box(tile, tile.h / 2, ui.glass.glassHoverBg(pal));
        }
        if (c.layout.focused == seg_id and c.focus_visible) try c.border(tile, tile.h / 2, @splat(0), pal.focus, 1 / c.scale);
        const text_ink = if (sel_i) (item.icon_color orelse pal.text) else if (hovered) pal.text else pal.text_muted;
        const icon_ink = if (sel_i) (item.icon_color orelse pal.text) else if (item.icon_color) |col| ui.theme.withAlpha(col, 0.75) else pal.icon_muted;
        if (item.icon) |ic| {
            const m_sz = try c.text.measure(item.label, .{ .px = 12 * c.scale, .weight = w.numericWeight(540) }, 0);
            const lbl_w = @min(@max(0, tile.w - 22), @ceil(m_sz.width / c.scale));
            const content_w = 13 + 5 + lbl_w;
            const cx = tile.x + @max(4, (tile.w - content_w) / 2);
            try c.icon(ic, rect(cx, tile.y + (tile.h - 13) / 2, 13, 13), icon_ink);
            try c.labelWeight(rect(cx + 18, tile.y, @max(0, tile.right() - (cx + 18) - 3), tile.h), item.label, 12, w.numericWeight(540), text_ink, false);
        } else {
            try c.labelWeight(tile.inset(.symmetric(6, 0)), item.label, 12, w.numericWeight(540), text_ink, true);
        }
    }
    return if (next != active) next else null;
}

fn findAuthJob(data: *const m.SettingsData, key: m.Str) ?m.protocol.AuthJob {
    for (data.auth_jobs) |job| {
        const cid = m.fallback(m.protocol.canonicalRuntimeId(job.runtime), job.runtime);
        if (std.ascii.eqlIgnoreCase(cid, key)) return job;
    }
    return null;
}

fn findInstallJob(data: *const m.SettingsData, key: m.Str) ?m.protocol.InstallJob {
    const status = data.install_status orelse return null;
    const map = status.jobs orelse return null;
    return map.map.get(key);
}

fn oauthDisplayName(key: m.Str, provider_id: m.Str) m.Str {
    if (m.equal(key, "opencode")) {
        for (m.protocol.opencode_oauth) |op| if (m.equal(op.id, provider_id)) return op.name;
        return provider_id;
    }
    const names = [_]struct { id: m.Str, label: m.Str }{
        .{ .id = "google-ai-ultra", .label = "Google AI Ultra" },
        .{ .id = "openai-codex", .label = "OpenAI Codex" },
        .{ .id = "anthropic", .label = "Anthropic" },
        .{ .id = "github-copilot", .label = "GitHub Copilot" },
        .{ .id = "xai", .label = "xAI" },
        .{ .id = "kimi-coding", .label = "Kimi Coding" },
        .{ .id = "meta", .label = "Meta (Muse)" },
        .{ .id = "openrouter", .label = "OpenRouter" },
        .{ .id = "openai", .label = "OpenAI (ChatGPT)" },
    };
    for (names) |item| {
        if (std.ascii.eqlIgnoreCase(provider_id, item.id)) return item.label;
    }
    return provider_id;
}

const default_pi_oauth_providers = [_]m.protocol.OAuthProviderEntry{
    .{ .id = "google-ai-ultra", .name = "Google AI Ultra" },
    .{ .id = "openai-codex", .name = "OpenAI Codex" },
    .{ .id = "anthropic", .name = "Anthropic" },
    .{ .id = "github-copilot", .name = "GitHub Copilot" },
    .{ .id = "xai", .name = "xAI" },
    .{ .id = "kimi-coding", .name = "Kimi Coding" },
    .{ .id = "meta", .name = "Meta (Muse)" },
    .{ .id = "openrouter", .name = "OpenRouter" },
    .{ .id = "openai", .name = "OpenAI (ChatGPT)" },
};

const default_opencode_oauth_providers = blk: {
    var list: [m.protocol.opencode_oauth.len]m.protocol.OAuthProviderEntry = undefined;
    for (m.protocol.opencode_oauth, 0..) |op, i| list[i] = .{ .id = op.id, .name = op.name };
    break :blk list;
};

fn oauthAccountsCard(p: *Pane, key: m.Str, available: bool, account: m.protocol.AccountInfo, auth_job: ?m.protocol.AuthJob) !void {
    const f = p.f;
    const c = f.c;
    const s = f.s;
    const pal = c.palette;
    const is_pi = m.equal(key, "pi");
    const defaults: []const m.protocol.OAuthProviderEntry = if (is_pi) &default_pi_oauth_providers else &default_opencode_oauth_providers;
    const providers = if (account.oauth_providers) |list| (if (list.len > 0) list else defaults) else defaults;

    try p.section(s.local("OAuth accounts", "OAuth 供应商账号"));
    p.y += 12;

    const active_running = if (auth_job) |j| m.equal(j.state, "running") else false;
    const active_prov = if (auth_job) |j| j.provider else "";
    const active_is_logout = if (auth_job) |j| m.equal(j.action, "logout") else false;

    const cols: usize = if (p.body.w >= 480) 2 else 1;
    var row_r: w.Rect = undefined;
    for (providers, 0..) |op, idx| {
        if (idx % cols == 0) row_r = p.spacedRow(52, 8);
        const cell = l.column(row_r, idx % cols, cols, 10);
        if (cell.intersect(p.view).isEmpty()) continue;

        const is_busy = active_running and active_prov.len > 0 and std.ascii.eqlIgnoreCase(active_prov, op.id);
        const is_expired = op.isExpired();
        const is_connected = op.isUsable();
        const is_env = is_connected and std.ascii.eqlIgnoreCase(op.auth_type, "env");
        const border_col = if (is_busy)
            ui.theme.withAlpha(pal.accent, 0.45)
        else if (is_expired)
            ui.theme.withAlpha(pal.danger, 0.48)
        else if (is_connected)
            ui.theme.withAlpha(pal.success, 0.30)
        else
            ui.glass.glassCardBorder(pal);
        try c.border(cell, 10, if (is_expired) ui.theme.withAlpha(pal.danger, if (pal.dark) 0.08 else 0.05) else l.glassTint(pal, 0.42, 0.34), border_col, 1 / c.scale);

        const ci = cell.inset(.symmetric(11, 8));
        const dot_col = if (is_busy) pal.accent else if (is_expired) pal.danger else if (is_connected) pal.success else ui.theme.withAlpha(pal.text_subtle, 0.38);
        try c.box(rect(ci.x, ci.y + 5, 7, 7), 3.5, dot_col);

        const action_lbl = if (is_busy)
            (if (active_is_logout) s.local("Signing out…", "退出中…") else s.local("Signing in…", "登录中…"))
        else if (is_env)
            "ENV"
        else if (is_expired)
            s.local("Re-login", "重新登录")
        else if (is_connected)
            s.local("Sign out", "退出")
        else
            s.local("Sign in", "登录");
        const btn_w: f32 = if (is_env) 44 else @min(96, @max(58, try l.buttonWidth(c, action_lbl, null)));
        const btn_r = rect(ci.right() - btn_w, ci.y + (ci.h - 26) / 2, btn_w, 26);

        const tx = ci.x + 14;
        const tw = @max(40, btn_r.x - tx - 8);
        const title = m.fallback(op.name, oauthDisplayName(key, op.id));
        const sub = if (!available)
            s.local("Install OpenCode 2 to sign in", "安装 OpenCode 2 后可登录")
        else if (is_busy)
            (if (active_is_logout) s.local("Signing out…", "正在退出…") else s.local("Complete sign-in below…", "请在下方完成授权…"))
        else if (is_expired)
            m.fallback(op.status_message, s.local("Expired — sign in again", "登录已失效，请重新登录"))
        else if (is_connected)
            (if (op.email.len > 0)
                op.email
            else if (is_env)
                s.local("Environment", "环境变量")
            else
                s.local("Connected", "已连接"))
        else
            s.local("Not connected", "未连接");

        try c.labelWeight(rect(tx, ci.y, tw, 17), title, 12.5, w.numericWeight(580), pal.text, false);
        try c.labelStyled(rect(tx, ci.y + 18, tw, 15), sub, .{
            .px = 11,
            .color = if (is_busy) pal.accent else if (is_expired) pal.danger else if (is_connected) pal.success else pal.text_subtle,
            .ellipsis = true,
        });

        if (is_env) {
            const pill = rect(btn_r.x, btn_r.y + 4, btn_r.w, 18);
            try c.border(pill, 5, pal.surface, pal.border, 1 / c.scale);
            try c.labelStyled(pill, "ENV", .{ .px = 10.5, .mono = true, .weight = .medium, .align_x = .center, .color = pal.text_muted });
        } else if (is_busy) {
            try w.badge(c, rect(btn_r.x, btn_r.y + 3, btn_r.w, 20), action_lbl, .accent);
        } else if (is_connected) {
            if (try l.glassButton(c, m.keyed(if (is_pi) id("pi.oauth.logout") else id("opencode.oauth.logout"), if (op.credential_id.len > 0) op.credential_id else op.id), btn_r, action_lbl, null, available and !active_running)) {
                try f.emit(.{ .runtime_oauth_logout = .{ .runtime = key, .provider = op.id, .credential_id = op.credential_id } });
            }
        } else if (is_expired) {
            if (try l.accentButton(c, m.keyed(if (is_pi) id("pi.oauth.relogin") else id("opencode.oauth.relogin"), if (op.credential_id.len > 0) op.credential_id else op.id), btn_r, action_lbl, null, available and !active_running)) {
                try f.emit(.{ .runtime_oauth_login = .{ .runtime = key, .provider = op.id } });
            }
        } else {
            if (try l.glassButton(c, m.keyed(if (is_pi) id("pi.oauth.login") else id("opencode.oauth.login"), if (op.credential_id.len > 0) op.credential_id else op.id), btn_r, action_lbl, null, available and !active_running)) {
                try f.emit(.{ .runtime_oauth_login = .{ .runtime = key, .provider = op.id } });
            }
        }
    }
    p.y += 4;
    try p.endSection();
}

fn authFlowCard(p: *Pane, key: m.Str, job: m.protocol.AuthJob) !void {
    const f = p.f;
    const c = f.c;
    const s = f.s;
    const running = m.equal(job.state, "running");
    const succeeded = m.equal(job.state, "succeeded");
    const failed = m.equal(job.state, "failed");
    const tone: w.Tone = if (running) .accent else if (succeeded) .success else if (failed) .danger else .neutral;
    const state_lbl = if (running)
        (if (m.equal(job.action, "logout")) s.local("Signing out…", "正在退出…") else s.local("Signing in…", "正在登录…"))
    else if (succeeded)
        s.local("Authenticated", "已完成认证")
    else if (failed)
        s.local("Failed", "失败")
    else
        m.fallback(job.state, s.local("Pending", "等待中"));
    const title_lbl = if (job.provider.len > 0)
        try f.fmt("{s} · {s}", .{ s.local("Interactive OAuth", "交互式 OAuth 登录"), oauthDisplayName(key, job.provider) })
    else
        s.local("Interactive OAuth", "交互式 OAuth 登录");

    const message = if (failed and m.equal(job.message, "Could not sync the Codex login. Check file permissions and retry."))
        s.local(job.message, "无法同步 Codex 登录状态。请检查文件权限后重试。")
    else
        m.fallback(job.message, s.local("Follow the browser login prompt or paste callback below.", "请在浏览器中完成授权，或在下方粘贴回调码。"));
    const head = try p.flatRow(title_lbl, message, if (running or failed) 172 else 92, 28, running);
    if (!head.intersect(p.view).isEmpty()) {
        try w.badge(c, rect(head.x, head.y + 4, 86, 20), state_lbl, tone);
        if (running and try l.settingsGlassButton(c, m.keyed(id("runtime.auth.cancel"), key), head, s.tr(.cancel), .x, true)) {
            try f.emit(.{ .runtime_auth_cancel = key });
        } else if (failed and try l.settingsGlassButton(c, m.keyed(id("runtime.auth.cancel"), key), head, s.local("Dismiss", "关闭"), .x, true)) {
            try f.emit(.{ .runtime_auth_cancel = key });
        }
    }
    if (running and job.auth_url.len > 0) {
        const url_row = try p.flatRow(s.local("Authorization URL", "授权链接"), job.auth_url, 174, 28, true);
        if (!url_row.intersect(p.view).isEmpty()) {
            const half = (url_row.w - 6) / 2;
            if (try l.glassButton(c, m.keyed(id("runtime.auth.open"), key), rect(url_row.x, url_row.y, half, 28), s.local("Open", "打开"), .external_link, true)) {
                try f.emit(.{ .open_url = job.auth_url });
            }
            if (try l.glassButton(c, m.keyed(id("runtime.auth.copy_url"), key), rect(url_row.x + half + 6, url_row.y, half, 28), s.local("Copy", "复制"), .copy, true)) {
                try l.copyText(f, job.auth_url);
            }
        }
    }
    if (running and job.user_code.len > 0) {
        const code_row = try p.flatRow(s.local("Device code", "设备验证码"), s.local("Enter this one-time code in the browser.", "在浏览器页面中输入此一次性验证码。"), 186, 28, true);
        if (!code_row.intersect(p.view).isEmpty()) {
            const pill = rect(code_row.x, code_row.y, code_row.w - 76, 28);
            try c.border(pill, 7, c.palette.code_bg, c.palette.border, 1 / c.scale);
            try c.labelStyled(pill, job.user_code, .{ .px = 13, .weight = .bold, .mono = true, .align_x = .center, .color = c.palette.accent });
            if (try l.glassButton(c, m.keyed(id("runtime.auth.copy_code"), key), rect(pill.right() + 6, code_row.y, 70, 28), s.local("Copy", "复制"), .copy, true)) {
                try l.copyText(f, job.user_code);
            }
        }
    }
    if (running) {
        const input_key = m.keyed(id("runtime.auth.input"), key);
        const draft = try s.editor(input_key, "", false);
        const r = p.row(32);
        if (!r.intersect(p.view).isEmpty()) {
            const btn_w: f32 = 88;
            const res = try w.textInput(c, input_key, rect(r.x, r.y, @max(60, r.w - btn_w - 8), 32), draft, .{
                .placeholder = s.local("Paste callback URL or code…", "粘贴回调 URL 或验证码…"),
                .font = .{ .px = 12.5 },
            });
            const trimmed = std.mem.trim(u8, draft.text(), " \t\r\n");
            const clicked = try l.glassButton(c, m.keyed(id("runtime.auth.submit"), key), rect(r.right() - btn_w, r.y, btn_w, 32), s.local("Submit", "提交"), .arrow_right, trimmed.len > 0);
            if ((res.submitted or clicked) and trimmed.len > 0) {
                const payload = try c.temp().dupe(u8, trimmed);
                try draft.setText("");
                try f.emit(.{ .runtime_auth_input = .{ .runtime = key, .text = payload } });
            }
        }
    }
}

fn installUpgradeCard(p: *Pane, key: m.Str, idx: usize, rt: m.protocol.RuntimeInfo) !void {
    const f = p.f;
    const c = f.c;
    const s = f.s;
    const status = s.data.install_status orelse return;
    const job: ?m.protocol.InstallJob = if (status.jobs) |map| map.map.get(key) else null;
    const options: []const m.protocol.InstallOption = if (status.options) |map| (map.map.get(key) orelse null) orelse &.{} else &.{};
    const job_active = if (job) |j| (j.state.len > 0 and !m.equal(j.state, "idle")) else false;
    if (!job_active and (options.len == 0 or (rt.Available and !rt.UpdateAvailable))) return;
    if (job) |j| {
        if (m.equal(j.state, "succeeded")) {
            const label = if (m.equal(j.action, "update")) s.local("Updated", "已更新") else s.local("Installed", "已安装");
            try l.wrapNote(p, try f.fmt("{s}  {s}", .{ label, j.version }), c.palette.success);
            return;
        }
        if (m.equal(j.state, "cancelled")) {
            try l.wrapNote(p, s.local("Cancelled", "已取消"), c.palette.text_muted);
            return;
        }
    }

    try p.section(s.local("Install & upgrade", "安装与升级"));
    const running = if (job) |j| m.equal(j.state, "running") else false;
    var chosen_method: m.Str = "";
    if (options.len > 0) {
        const labels = try c.temp().alloc(m.Str, options.len);
        for (options, labels) |opt, *lbl| {
            lbl.* = if (opt.recommended)
                try f.fmt("{s} ({s})", .{ m.fallback(opt.label, opt.id), s.local("Recommended", "推荐") })
            else
                m.fallback(opt.label, opt.id);
        }
        const cur = @min(s.runtime_install_method[idx], options.len - 1);
        chosen_method = options[cur].id;
        if (try l.choice(f, m.keyed(id("runtime.install.opt"), key), try p.flatRow(s.local("Install method", "安装方式"), "", 220, 30, true), labels, cur)) |next| {
            s.runtime_install_method[idx] = next;
            chosen_method = options[next].id;
        }
    }

    const failed = if (job) |j| m.equal(j.state, "failed") else false;
    const ver_desc = if (failed)
        s.local("Command failed. Check the details below.", "执行失败，请查看下方原因。")
    else if (running)
        s.local("Installing or upgrading CLI…", "正在安装或升级 CLI…")
    else if (rt.UpdateAvailable and rt.LatestVersion.len > 0)
        try f.fmt("{s} v{s}", .{ s.local("Update available:", "发现新版本:"), std.mem.trimStart(u8, rt.LatestVersion, "vV") })
    else if (rt.Available)
        s.local("Installed and ready.", "已安装并就绪。")
    else
        s.local("Not installed on this machine.", "本机尚未安装该运行时。");
    const btn_label = if (failed) s.local("Retry", "重试") else if (rt.Available) s.local("Upgrade", "升级") else s.local("Install", "安装");
    const row = try p.flatRow(s.local("CLI binary", "CLI 程序"), ver_desc, if (running) 96 else 112, 28, job != null and job.?.output.len > 0);
    if (!row.intersect(p.view).isEmpty()) {
        if (running) {
            if (try l.dangerGlassButton(c, m.keyed(id("runtime.install.cancel"), key), row, s.tr(.cancel), .x, true)) {
                try f.emit(.{ .runtime_install_cancel = key });
            }
        } else if (try l.settingsGlassButton(c, m.keyed(id("runtime.install.method"), key), row, btn_label, .download, true)) {
            try f.emit(.{ .runtime_install_method = .{ .runtime = key, .method = chosen_method, .upgrade = rt.Available } });
        }
    }
    if (job) |j| {
        if (j.message.len > 0) {
            const message = if (m.equal(j.message, "VersionUnchanged"))
                s.local("The CLI version did not change. Check the installation path and update channel.", "CLI 版本未变化，请检查安装路径和更新渠道。")
            else if (m.equal(j.message, "RuntimeNotFound"))
                s.local("Could not find the CLI. Check its executable path.", "找不到 CLI，请检查可执行文件路径。")
            else if (m.equal(j.message, "VerificationFailed"))
                s.local("Could not verify the installed version.", "无法验证安装后的版本。")
            else if (m.equal(j.message, "OpenCode2Required"))
                s.local("Select an OpenCode 2 executable or clear the custom path and install again.", "请选择 OpenCode 2 程序，或清空自定义路径后重新安装。")
            else if (m.equal(j.message, "CustomExecutable"))
                s.local("Clear the custom executable path to use the native installer.", "请先清空自定义程序路径，再使用原生安装。")
            else if (m.equal(j.message, "InvalidChecksum"))
                s.local("The package checksum could not be verified. Installation stopped.", "安装包校验未通过，已停止安装。")
            else if (m.equal(j.message, "NoSupportedInstaller"))
                s.local("No native package is available for this platform.", "当前平台没有可用的原生安装包。")
            else if (m.equal(j.message, "ProxyAuthFailed"))
                s.local("Proxy authentication failed. Check your proxy credentials.", "代理认证失败，请检查代理账号和密码。")
            else if (std.mem.startsWith(u8, j.message, "Proxy"))
                s.local("Could not connect to the proxy. Check your proxy settings.", "无法连接代理，请检查代理设置。")
            else if (m.equal(j.message, "ReleaseUnavailable") or m.equal(j.message, "DownloadFailed") or std.mem.startsWith(u8, j.message, "Http"))
                s.local("Could not download the official release. Check the network and retry.", "无法下载官方版本，请检查网络后重试。")
            else if (m.equal(j.message, "Timeout"))
                s.local("Command timed out. Check your network connection.", "命令超时，请检查网络连接。")
            else if (m.equal(j.message, "NpmNotFound"))
                s.local("Install Node.js and npm first.", "请先安装 Node.js 和 npm。")
            else
                j.message;
            try l.wrapNote(p, message, if (failed) c.palette.danger else c.palette.text_muted);
        }
        if (j.output.len > 0) {
            const log_r = p.row(96);
            if (!log_r.intersect(p.view).isEmpty()) {
                try c.border(log_r, 8, c.palette.code_bg, c.palette.border_subtle, 1 / c.scale);
                const inner = log_r.inset(.all(8));
                var lines = try c.text.layoutLines(c.temp(), j.output, .{ .px = 11 * c.scale, .mono = true }, @max(1, inner.w * c.scale), .word, false);
                defer lines.deinit();
                try c.scene.pushClip(c.pixels(inner), 0);
                try lines.emitGlyphs(c.scene, inner.x * c.scale, inner.y * c.scale, c.palette.text_muted);
                try c.scene.popClip();
            }
        }
    }
    try p.endSection();
}

fn piSubtabContent(p: *Pane, subtab: usize) !void {
    const f = p.f;
    const c = f.c;
    const s = f.s;
    if (subtab == 1) {
        try p.section(s.local("Installed Pi plugins", "已安装的 Pi 插件"));
        var total_pi: usize = 0;
        for (s.data.extensions.plugins orelse &.{}) |pl| {
            const has_pi_extra = if (pl.pi_native_extra) |extra| extra.len > 0 else false;
            if (std.ascii.eqlIgnoreCase(pl.format, "pi") or has_pi_extra) total_pi += 1;
        }
        var found: usize = 0;
        for (s.data.extensions.plugins orelse &.{}) |pl| {
            const has_pi_extra = if (pl.pi_native_extra) |extra| extra.len > 0 else false;
            if (!std.ascii.eqlIgnoreCase(pl.format, "pi") and !has_pi_extra) continue;
            found += 1;
            const title = m.fallback(pl.name, pl.id);
            const desc = m.fallback(pl.description, m.fallback(pl.source, pl.path));
            const row = try p.flatRow(title, desc, 96, 26, found < total_pi);
            if (!row.intersect(p.view).isEmpty()) {
                try w.badge(c, rect(row.right() - 78, row.y + 3, 78, 20), if (pl.enabled) s.local("Enabled", "已启用") else s.local("Disabled", "已禁用"), if (pl.enabled) .success else .neutral);
            }
        }
        if (found == 0) {
            const empty_r = try p.flatRow(
                s.local("No Pi plugins installed", "尚未安装 Pi 插件"),
                s.local("Browse the Plugin Market or manage extensions in the Extensions tab.", "可在插件市场中浏览安装，或前往扩展能力页面管理插件。"),
                140,
                28,
                false,
            );
            if (!empty_r.intersect(p.view).isEmpty() and try l.settingsGlassButton(c, id("pi.plugins.open_ext"), empty_r, s.local("Open Extensions", "打开扩展能力"), .blocks, true)) {
                s.show(.extensions);
                try f.emit(.{ .select_tab = .extensions });
            }
        }
    } else {
        try @import("extensions_tab.zig").marketSection(p);
    }
}

fn friendlyAuthMethod(s: *const m.SettingsState, raw: m.Str) m.Str {
    const t = std.mem.trim(u8, raw, " \t\r\n");
    if (t.len == 0) return "";
    if (std.ascii.eqlIgnoreCase(t, "chatgpt") or std.ascii.eqlIgnoreCase(t, "openai")) return s.local("ChatGPT account", "ChatGPT 账号");
    if (std.ascii.eqlIgnoreCase(t, "oauth") or std.ascii.eqlIgnoreCase(t, "oauth_token")) return s.local("OAuth account", "OAuth 账号");
    if (std.ascii.eqlIgnoreCase(t, "google")) return s.local("Google account", "Google 账号");
    if (std.ascii.eqlIgnoreCase(t, "api_key") or std.ascii.eqlIgnoreCase(t, "apikey")) return "API Key";
    if (m.equal(t, "personal_access_token")) return s.local("Personal access token", "个人访问令牌");
    if (m.equal(t, "agent_identity")) return s.local("Agent identity", "智能体身份");
    if (m.equal(t, "bedrock_api_key")) return s.local("Bedrock API key", "Bedrock API 密钥");
    if (m.equal(t, "bedrock_access_keys")) return s.local("Bedrock access keys", "Bedrock 访问密钥");
    if (std.ascii.eqlIgnoreCase(t, "auth_token")) return "Auth Token";
    if (std.ascii.eqlIgnoreCase(t, "codex_bridge")) return s.local("Bridged via Codex", "复用 Codex 凭据");
    if (std.ascii.eqlIgnoreCase(t, "custom_providers")) return s.local("Custom provider", "自定义供应商");
    return t;
}

fn formatQuotaReset(f: *m.Frame, s: *const m.SettingsState, resets_at: i64) !m.Str {
    if (resets_at <= 0) return "";
    const stamp: i64 = if (resets_at >= 1_000_000_000_000) @divTrunc(resets_at, 1000) else resets_at;
    const now = std.Io.Clock.real.now(std.Io.Threaded.global_single_threaded.io()).toSeconds();
    const diff = stamp - now;
    if (diff <= 60) return s.local("Resets soon", "即将重置");
    const mins: u64 = @intCast(@divTrunc(diff, 60));
    if (mins < 60) return f.fmt("{s} {d}{s}", .{ s.local("Resets in", "约"), mins, s.local("m", " 分钟后重置") });
    const hours = mins / 60;
    const rem_mins = mins % 60;
    if (hours < 24) {
        return f.fmt("{s} {d}{s} {d:0>2}{s}", .{ s.local("Resets in", "约"), hours, s.local("h", " 小时"), rem_mins, s.local("m", " 分钟后重置") });
    }
    const days = hours / 24;
    const rem_hours = hours % 24;
    return f.fmt("{s} {d}{s} {d:0>2}{s}", .{ s.local("Resets in", "约"), days, s.local("d", " 天"), rem_hours, s.local("h", " 小时后重置") });
}

fn localizedSpeedLabel(s: *const m.SettingsState, tier_id: m.Str, raw_name: m.Str) m.Str {
    return switch (normalizeSpeedTierIndex(tier_id)) {
        0 => if (s.language() != .en) "标准" else m.fallback(raw_name, "Standard"),
        1 => if (s.language() != .en) "快速" else m.fallback(raw_name, "Fast"),
        2 => if (s.language() != .en) "极速" else m.fallback(raw_name, "Ultrafast"),
        else => m.fallback(raw_name, tier_id),
    };
}

fn localizedSpeedDesc(s: *const m.SettingsState, tier_id: m.Str, raw_desc: m.Str) m.Str {
    if (s.language() == .en and raw_desc.len > 0) return raw_desc;
    return switch (normalizeSpeedTierIndex(tier_id)) {
        0 => s.local("Balanced default inference speed.", "默认均衡响应速度。"),
        1 => s.local("Faster priority response speed.", "优先加速响应速度。"),
        2 => s.local("Ultra-fast low-latency inference.", "超快低延迟推理模式。"),
        else => m.fallback(raw_desc, s.local("Default speed", "默认速度")),
    };
}

fn agents(p: *Pane) !void {
    const f = p.f;
    const s = f.s;
    const c = f.c;
    const pal = c.palette;

    // ── 1. Top 5-Card Horizontal Runtime Selector ──
    const cols: usize = if (c.viewport.w < 840) @min(2, runtime_ids.len) else runtime_ids.len;
    var strip_row: w.Rect = undefined;
    const Card = struct { ridx: usize, tile: w.Rect, input: w.Interaction };
    var cards: [runtime_ids.len]?Card = @splat(null);
    for (agent_display_order, 0..) |ridx, slot| {
        if (slot % cols == 0) strip_row = p.row(56);
        const tile = l.column(strip_row, slot % cols, cols, 8);
        if (tile.intersect(p.view).isEmpty()) continue;
        const input = try c.control(w.childId(id("agents"), ridx), tile, true);
        cards[slot] = .{ .ridx = ridx, .tile = tile, .input = input };
        if (input.clicked) {
            if (s.runtime_index != ridx) {
                s.runtime_index = ridx;
                s.runtime_subtab = 0;
            }
            s.menu = null;
            c.requestFrame();
        }
    }
    var active_card_tile: ?w.Rect = null;
    for (cards) |maybe_card| {
        const card = maybe_card orelse continue;
        const selected = s.runtime_index == card.ridx;
        if (selected) {
            active_card_tile = card.tile;
        } else {
            const card_id = w.childId(id("agents"), card.ridx);
            const ht = try c.tween(w.childId(card_id, 777), if (card.input.hovered) 1.0 else 0.0, 0.15, .softEase);
            try l.glassCard(c, card.tile);
            if (ht > 0.005) try l.hoverGlassAlpha(c, card.tile, 12, ht);
        }
    }
    if (active_card_tile) |sel_tile| {
        const rel = rect(sel_tile.x - p.body.x, sel_tile.y - p.start, sel_tile.w, sel_tile.h);
        var pill_r = try c.elasticPillFor(id("agents.strip.pill"), s.runtime_index, rel, true, 0.06, c.focus_visible);
        pill_r.x += p.body.x;
        pill_r.y += p.start;
        if (!pill_r.intersect(p.view).isEmpty()) {
            try ui.glass.paintLiquidActivePill(c, pill_r, 12, 1);
            try c.border(pill_r, 12, ui.theme.withAlpha(pal.accent, if (pal.dark) 0.10 else 0.06), ui.theme.withAlpha(pal.accent, if (pal.dark) 0.42 else 0.32), 1 / c.scale);
        }
    }
    for (cards) |maybe_card| {
        const card = maybe_card orelse continue;
        const ridx = card.ridx;
        const key = runtime_ids[ridx];
        const name = agentDisplayName(ridx);
        const tile = card.tile;
        const input = card.input;
        const rt = runtime(&s.data, key) orelse m.protocol.RuntimeInfo{};
        const job = findInstallJob(&s.data, key);
        const job_running = if (job) |j| m.equal(j.state, "running") else false;
        const selected = s.runtime_index == ridx;
        if (input.focused and c.focus_visible) try c.border(tile, 12, @splat(0), pal.focus, 1 / c.scale);

        // Brand rounded square tile (26x26)
        try c.agentTile(key, rect(tile.x + 9, tile.y + 15, 26, 26), selected);

        const detail = tile.inset(.{ .left = 42, .right = 8 });
        const card_acct = rt.Account orelse m.protocol.AccountInfo{};
        const card_is_multi = m.equal(key, "pi") or m.equal(key, "opencode");
        const card_expired = rt.Available and (card_acct.isExpired() or (card_is_multi and card_acct.hasExpiredOAuthProvider()));
        // Top-right status indicator: expired dot, circled up-arrow badge when update available, else status dot
        const show_upd = rt.Available and rt.UpdateAvailable and !job_running and !card_expired;
        const ind_w: f32 = if (show_upd) 19 else 10;
        try c.labelWeight(rect(detail.x, tile.y + 10, @max(20, detail.w - ind_w), 18), name, 13, if (selected) .semibold else .medium, if (selected) pal.text else pal.text_muted, false);
        if (show_upd) {
            const up_r = rect(tile.right() - 22, tile.y + 11, 15, 15);
            try c.border(up_r, 7.5, pal.accent_surface, ui.theme.withAlpha(pal.accent, 0.30), 1 / c.scale);
            try c.icon(.arrow_up, l.centered(up_r, 9, 9), pal.accent);
        } else {
            const dot_col = if (job_running) pal.accent else if (card_expired) pal.danger else if (rt.Available) pal.success else ui.theme.withAlpha(pal.text_subtle, 0.42);
            try c.box(rect(tile.right() - 13, tile.y + 16.5, 6, 6), 3, dot_col);
        }

        // Second line: `{version} · {plan or permission label}`, expired notice, or `未安装`
        const sub_text = if (job_running)
            (if (m.equal(job.?.action, "update")) s.local("Updating…", "更新中…") else s.local("Installing…", "安装中…"))
        else if (!rt.Available)
            unavailableLabel(s, key, rt)
        else if (card_expired)
            (if (card_acct.isVerificationRequired()) s.local("Verify account", "需验证账号") else s.local("Sign in again", "登录已失效"))
        else blk: {
            const card_cfg = if (s.data.settings.runtimes) |map| map.map.get(key) orelse m.protocol.RuntimeConfig{} else m.protocol.RuntimeConfig{};
            const meta = if ((m.equal(key, "codex") or m.equal(key, "claude") or m.equal(key, "agy")) and card_acct.isUsable() and card_acct.plan.len > 0)
                card_acct.plan
            else
                permModeShortLabel(s, normalizePermModeIndex(card_cfg.mode));
            const ver = shortVersion(rt.Version);
            break :blk if (ver.len > 0) try f.fmt("{s} · {s}", .{ ver, meta }) else meta;
        };
        try c.labelStyled(rect(detail.x, tile.y + 30, detail.w, 16), sub_text, .{
            .px = 11.5,
            .color = if (job_running) pal.accent else if (card_expired) pal.danger else pal.text_subtle,
            .ellipsis = true,
        });
    }
    const slide = try l.PageSlide.begin(c, id("agents.detail.slide"), s.runtime_index, 16, 0.21);
    defer slide.finish(c);

    // Preserve a clean gap below the 5 runtime cards
    p.y += 4;

    const ridx = s.runtime_index;
    const key = runtime_ids[ridx];
    const display_name = agentDisplayName(ridx);
    const rt = runtime(&s.data, key) orelse m.protocol.RuntimeInfo{};
    const auth_job = findAuthJob(&s.data, key);
    const has_auth_flow = if (auth_job) |j| (m.equal(j.state, "running") or m.equal(j.state, "failed")) else false;
    const inst_job = findInstallJob(&s.data, key);
    const inst_running = if (inst_job) |j| m.equal(j.state, "running") else false;
    const account = rt.Account orelse m.protocol.AccountInfo{};
    const expired = account.isExpired();
    const logged = account.isUsable();
    const multi_oauth = m.equal(key, "pi") or m.equal(key, "opencode");
    const multi_has_expired = multi_oauth and account.hasExpiredOAuthProvider();
    const supports_oauth_card = rt.Available and !multi_oauth and (rt.Account != null or rt.Quota != null or m.equal(key, "codex") or m.equal(key, "claude") or m.equal(key, "agy") or m.equal(key, "dim"));
    const is_default_rt = m.equal(s.data.selected_model.provider, key);

    // ── 2. Hero Summary Card ──
    const hero_r = p.spacedRow(64, 10);
    if (!hero_r.intersect(p.view).isEmpty()) {
        try l.glassCard(c, hero_r);
        const inner = hero_r.inset(.symmetric(16, 11));
        try c.agentTile(key, rect(inner.x, inner.y, 42, 42), rt.Available);

        // Right-aligned hero action controls (built right-to-left)
        var right_edge = inner.right();
        const btn_y = inner.y + (inner.h - 28) / 2;

        const default_button = rect(right_edge - 28, btn_y, 28, 28);
        if ((try w.iconButton(c, id("runtime.default"), default_button, .star, .{
            .active = is_default_rt,
            .tooltip = if (is_default_rt) s.local("Default agent", "当前默认") else s.local("Set default", "设为默认"),
        })).clicked) {
            const current = if (s.data.settings.runtimes) |map| map.map.get(key) orelse m.protocol.RuntimeConfig{} else m.protocol.RuntimeConfig{};
            const effort = try s.editor(m.keyed(m.keyed(id("runtime.effort"), key), current.model), current.effort, false);
            try f.emit(.{ .runtime_set_default = .{ .runtime = key, .model = current.model, .effort = effort.text(), .make_default = true } });
        }
        right_edge = default_button.x - 6;
        if (rt.Path.len > 0) {
            const copy_r = rect(right_edge - 28, btn_y, 28, 28);
            if ((try w.iconButton(c, m.keyed(id("runtime.path.copy"), key), copy_r, .copy, .{
                .tooltip = s.local("Copy path", "复制路径"),
            })).clicked) {
                try l.copyText(f, rt.Path);
            }
            right_edge = copy_r.x - 8;
        }
        if (multi_oauth and rt.Available) {
            const chk_r = rect(right_edge - 28, btn_y, 28, 28);
            if ((try w.iconButton(c, m.keyed(id("runtime.acct.check"), key), chk_r, .refresh_cw, .{
                .tooltip = s.local("Check account status", "检查账号状态"),
            })).clicked) {
                try f.emit(.{ .runtime_check_status = key });
            }
            right_edge = chk_r.x - 8;
        }

        if (inst_running) {
            const label = if (m.equal(inst_job.?.action, "update")) s.local("Updating…", "更新中…") else s.local("Installing…", "安装中…");
            const btn = rect(right_edge - 112, btn_y, 112, 28);
            _ = try l.accentButton(c, m.keyed(id("runtime.busy"), key), btn, label, null, false);
            right_edge = btn.x - 8;
        } else if (!rt.Available) {
            const inst_lbl = s.local("Install", "安装");
            const inst_w = @min(96, try l.buttonWidth(c, inst_lbl, .download));
            const inst_r = rect(right_edge - inst_w, btn_y, inst_w, 28);
            if (try l.accentButton(c, id("runtime.install"), inst_r, inst_lbl, .download, true)) {
                try f.emit(.{ .runtime_install = key });
            }
            right_edge = inst_r.x - 8;
        } else if (rt.UpdateAvailable and rt.LatestVersion.len > 0) {
            const upd_lbl = try f.fmt("{s} v{s}", .{ s.local("Update to", "更新至"), std.mem.trimStart(u8, rt.LatestVersion, "vV") });
            const upd_w = @min(160, try l.buttonWidth(c, upd_lbl, .arrow_up_circle));
            const upd_r = rect(right_edge - upd_w, btn_y, upd_w, 28);
            if (try l.accentButton(c, m.keyed(id("runtime.upgrade"), key), upd_r, upd_lbl, .arrow_up_circle, true)) {
                try f.emit(.{ .runtime_install_method = .{ .runtime = key, .method = "", .upgrade = true } });
            }
            right_edge = upd_r.x - 8;
        }

        // Only place auth button on the hero card when the dedicated Account & quota / multi-OAuth card is absent.
        const show_hero_auth = !supports_oauth_card and rt.Available and !multi_oauth;
        if (show_hero_auth) {
            const auth_lbl = if (logged) s.local("Log out", "退出登录") else s.local("Log in", "登录");
            const auth_w = @min(108, try l.buttonWidth(c, auth_lbl, null));
            const auth_r = rect(right_edge - auth_w, btn_y, auth_w, 28);
            if (try l.glassButton(c, id("runtime.auth"), auth_r, auth_lbl, null, true)) {
                try f.emit(if (logged) .{ .runtime_logout = key } else .{ .runtime_login = key });
            }
            right_edge = auth_r.x - 8;
        }

        // Middle Hero Copy: Line 1 (Name + version + Ready pill + Up to date), Line 2 (mono path)
        const tx = inner.x + 56;
        const max_x = @max(tx + 40, right_edge);
        var cx = tx;

        const name_m = try c.text.measure(display_name, .{ .px = 16.5 * c.scale, .weight = w.numericWeight(660) }, 0);
        const name_w = @min(max_x - cx, @ceil(name_m.width / c.scale) + 2);
        try c.labelWeight(rect(cx, inner.y, name_w, 22), display_name, 16.5, w.numericWeight(660), pal.text, false);
        cx += name_w + 8;

        const ver = shortVersion(rt.Version);
        if (ver.len > 0 and cx + 40 < max_x) {
            const v_str = try f.fmt("v{s}", .{ver});
            const v_m = try c.text.measure(v_str, .{ .px = 11.5 * c.scale, .mono = true, .weight = .medium }, 0);
            const v_w = @min(max_x - cx, @ceil(v_m.width / c.scale) + 12);
            const v_r = rect(cx, inner.y + 2, v_w, 18);
            try c.box(v_r, 5, pal.surface);
            try c.labelStyled(v_r, v_str, .{ .px = 11.5, .mono = true, .weight = .medium, .align_x = .center, .color = pal.text_muted });
            cx += v_w + 7;
        }

        const state_str = if (!rt.Available)
            unavailableLabel(s, key, rt)
        else if (expired)
            (if (account.isVerificationRequired()) s.local("Verify required", "需要验证") else s.local("Auth expired", "登录已失效"))
        else if (multi_has_expired)
            s.local("Auth expired", "账号已失效")
        else
            s.local("Ready", "已就绪");
        const st_m = try c.text.measure(state_str, .{ .px = 11 * c.scale, .weight = .medium }, 0);
        const st_w = @min(@max(0, max_x - cx), @ceil(st_m.width / c.scale) + 14);
        if (st_w >= 26) {
            const st_r = rect(cx, inner.y + 2, st_w, 18);
            const st_bg = if (!rt.Available) pal.surface else if (expired or multi_has_expired) pal.danger_surface else pal.success_surface;
            const st_fg = if (!rt.Available) pal.text_subtle else if (expired or multi_has_expired) pal.danger else pal.success;
            try c.box(st_r, 9, st_bg);
            try c.labelWeight(st_r, state_str, 11, .medium, st_fg, true);
            cx += st_w + 8;
        }

        if (rt.Available and !rt.UpdateAvailable and !inst_running and rt.LatestVersion.len > 0 and cx + 60 < max_x) {
            try c.icon(.check, rect(cx, inner.y + 5.5, 11, 11), pal.text_subtle);
            cx += 14;
            const utd_str = s.local("Up to date", "已是最新");
            const utd_m = try c.text.measure(utd_str, .{ .px = 11.5 * c.scale }, 0);
            const utd_w = @min(max_x - cx, @ceil(utd_m.width / c.scale) + 4);
            try c.label(rect(cx, inner.y + 2, utd_w, 18), utd_str, 11.5, pal.text_subtle, false);
        }

        // Line 2: Monospace binary path
        const path_text = if (rt.Path.len > 0)
            rt.Path
        else
            s.local("Not detected on PATH — install or pick an executable below.", "未在 PATH 中检测到 — 可直接安装或在下方指定可执行文件路径。");
        try c.labelStyled(rect(tx, inner.y + 25, max_x - tx, 18), path_text, .{ .px = 12, .mono = true, .color = pal.text_subtle, .ellipsis = true });
    }

    // Keep the result and cancellation control next to the button that started the job.
    try installUpgradeCard(p, key, ridx, rt);

    if (supports_oauth_card) {
        try p.section(s.local("Account & quota", "账户与配额"));
        {
            const arow_outer = p.spacedRow(60, 0);
            const arow = arow_outer.inset(.symmetric(2, 14));
            const ink = if (expired) pal.danger else if (logged) pal.success else pal.warning;
            const tile_bg = if (expired) pal.danger_surface else if (logged) pal.success_surface else pal.warning_surface;
            const tile = rect(arow.x, arow.y, 32, 32);
            try c.border(tile, 8, tile_bg, ui.theme.withAlpha(ink, 0.28), 1 / c.scale);
            try c.icon(if (expired) .alert_triangle else if (logged) .user_check else .user_x, l.centered(tile, 15, 15), ink);

            const check_btn_w: f32 = 28;
            const act_lbl = if (expired)
                s.local("Sign in again", "重新登录")
            else if (logged)
                s.local("Sign out", "退出登录")
            else
                s.local("Sign in", "登录账号");
            const act_w = try l.buttonWidth(c, act_lbl, null);
            const sec_lbl = if (expired) s.local("Sign out", "退出登录") else s.local("Switch", "切换账号");
            const show_sec = logged or expired;
            const sec_w = if (show_sec) try l.buttonWidth(c, sec_lbl, null) else @as(f32, 0);
            const right_w = check_btn_w + 6 + act_w + (if (sec_w > 0) sec_w + 8 else 0);

            const title = if (logged or (expired and (account.email.len > 0 or account.workspace.len > 0)))
                m.fallback(account.email, m.fallback(account.workspace, display_name))
            else if (expired)
                s.local("Session expired", "登录已失效")
            else
                s.local("Signed out", "未登录");
            const method_lbl = friendlyAuthMethod(s, account.auth_method);
            const detail = if (expired)
                m.fallback(account.status_message, if (account.isVerificationRequired())
                    s.local("Account verification required. Sign in again to restore access and models.", "账号需要完成验证，请重新登录以恢复模型与服务。")
                else
                    s.local("Session expired or revoked. Sign in again to restore access and models.", "登录凭据已失效，请重新登录以恢复模型与服务。"))
            else if (!logged)
                s.local("Sign in with local CLI credentials.", "请使用本地 CLI 凭据登录。")
            else if (account.endpoint.len > 0 and method_lbl.len > 0)
                try f.fmt("{s} · {s}", .{ method_lbl, account.endpoint })
            else if (account.workspace.len > 0 and account.email.len > 0 and !std.ascii.eqlIgnoreCase(account.workspace, account.email))
                try f.fmt("{s} · {s}", .{ m.fallback(method_lbl, s.local("Signed in", "已登录")), account.workspace })
            else
                m.fallback(account.endpoint, m.fallback(method_lbl, s.local("Signed in via local CLI credentials.", "已通过本地 CLI 凭据登录。")));
            const text_left = tile.right() + 11;
            const text_max_w = @max(40, arow.w - 43 - right_w - 10);
            const badge_lbl: m.Str = if (expired)
                (if (account.isVerificationRequired()) s.local("Verify required", "需要验证") else s.local("Expired", "已失效"))
            else if (logged and account.plan.len > 0)
                account.plan
            else
                "";
            if (badge_lbl.len > 0) {
                const tm = try c.text.measure(title, .{ .px = 13.5 * c.scale, .weight = w.numericWeight(580) }, 0);
                const pm = try c.text.measure(badge_lbl, .{ .px = 11 * c.scale, .weight = .medium }, 0);
                const pw = @ceil(pm.width / c.scale) + 12;
                const tw = @min(@max(30, text_max_w - pw - 8), @ceil(tm.width / c.scale) + 2);
                try c.labelWeight(rect(text_left, arow.y, tw, 17), title, 13.5, w.numericWeight(580), pal.text, false);
                const pr = rect(text_left + tw + 6, arow.y, pw, 17);
                const b_bg = if (expired) pal.danger_surface else pal.accent_surface;
                const b_fg = if (expired) pal.danger else pal.accent;
                try c.border(pr, 5, b_bg, ui.theme.withAlpha(b_fg, 0.28), 1 / c.scale);
                try c.labelWeight(pr, badge_lbl, 11, .medium, b_fg, true);
            } else {
                try c.labelWeight(rect(text_left, arow.y, text_max_w, 17), title, 13.5, w.numericWeight(580), pal.text, false);
            }
            try c.labelStyled(rect(text_left, arow.y + 18, text_max_w, 15), detail, .{
                .px = 12,
                .color = if (expired) pal.danger else pal.text_muted,
                .ellipsis = true,
            });
            if (!arow.intersect(p.view).isEmpty()) {
                var rx = arow.right();
                const act_r = rect(rx - act_w, arow.y + 2, act_w, 28);
                rx = act_r.x - 8;
                if (expired) {
                    if (try l.accentButton(c, m.keyed(id("runtime.acct.relogin"), key), act_r, act_lbl, null, true)) try f.emit(.{ .runtime_login = key });
                } else if (logged) {
                    if (try l.glassButton(c, m.keyed(id("runtime.acct.logout"), key), act_r, act_lbl, null, true)) try f.emit(.{ .runtime_logout = key });
                } else {
                    if (try l.accentButton(c, m.keyed(id("runtime.acct.login"), key), act_r, act_lbl, null, true)) try f.emit(.{ .runtime_login = key });
                }
                if (sec_w > 0) {
                    const sec_r = rect(rx - sec_w, arow.y + 2, sec_w, 28);
                    rx = sec_r.x - 6;
                    if (expired) {
                        if (try l.glassButton(c, m.keyed(id("runtime.acct.logout"), key), sec_r, sec_lbl, null, true)) try f.emit(.{ .runtime_logout = key });
                    } else {
                        if (try l.glassButton(c, m.keyed(id("runtime.acct.switch"), key), sec_r, sec_lbl, null, true)) try f.emit(.{ .runtime_login = key });
                    }
                }
                const chk_r = rect(rx - check_btn_w, arow.y + 2, check_btn_w, 28);
                if ((try w.iconButton(c, m.keyed(id("runtime.acct.check"), key), chk_r, .refresh_cw, .{
                    .tooltip = s.local("Check account status", "检查账号状态"),
                })).clicked) {
                    try f.emit(.{ .runtime_check_status = key });
                }
            }
            if (logged and rt.Quota != null and !arow_outer.intersect(p.view).isEmpty()) {
                try c.box(rect(arow_outer.x - 16, arow_outer.bottom() - 1, arow_outer.w + 32, 1), 0, pal.border_subtle);
            }
        }
        if (if (logged) rt.Quota else null) |quota| {
            const buckets = quota.buckets orelse &.{};
            const has_header_val = quota.unlimited or quota.credits.len > 0;
            if (has_header_val or buckets.len > 0) {
                const qhdr = p.spacedRow(30, 4).inset(.{ .top = 8, .left = 2, .right = 2 });
                if (!qhdr.intersect(p.view).isEmpty()) {
                    try c.labelWeight(rect(qhdr.x, qhdr.y, qhdr.w * 0.45, 18), s.local("Quota", "配额"), 12.5, w.numericWeight(560), pal.text_muted, false);
                    if (has_header_val) {
                        const credit_val = if (quota.unlimited)
                            s.local("Unlimited", "无限制")
                        else
                            try f.fmt("{s} {s}", .{ quota.credits, s.local("credits", "额度") });
                        try c.labelStyled(rect(qhdr.x + qhdr.w * 0.45, qhdr.y, qhdr.w * 0.55, 18), credit_val, .{ .px = 12, .mono = true, .weight = .medium, .align_x = .right, .color = pal.text });
                    }
                }
            }
            if (buckets.len > 0) {
                const qcols: usize = if (p.body.w >= 460 and buckets.len >= 2) 2 else 1;
                var qrow: w.Rect = undefined;
                for (buckets, 0..) |bucket, bi| {
                    const reset_str = try formatQuotaReset(f, s, bucket.resets_at);
                    const sub_line = m.fallback(reset_str, bucket.description);
                    const card_h: f32 = if (sub_line.len > 0) 56 else 44;
                    if (bi % qcols == 0) qrow = p.spacedRow(card_h, 8);
                    const cell = l.column(qrow, bi % qcols, qcols, 10);
                    if (cell.intersect(p.view).isEmpty()) continue;
                    try c.border(cell, 10, l.glassTint(pal, 0.42, 0.34), ui.glass.glassCardBorder(pal), 1 / c.scale);
                    const ci = cell.inset(.symmetric(12, 9));
                    const used: f32 = std.math.clamp(@as(f32, @floatCast(bucket.used_percent)), 0, 100);
                    const rem: f32 = std.math.clamp(100 - used, 0, 100);
                    const rem_pct: u8 = @intFromFloat(@round(rem));
                    const exhausted = rem_pct == 0;
                    const tone: w.Tone = if (exhausted) .neutral else if (rem <= 20) .danger else if (rem <= 45) .warning else .success;
                    const pct_col = switch (tone) {
                        .neutral => pal.text_muted,
                        .danger => pal.danger,
                        .warning => pal.warning,
                        else => pal.success,
                    };
                    const pct_str = try f.fmt("{s} {d}%", .{ s.local("Remaining", "剩余"), rem_pct });
                    try c.labelWeight(rect(ci.x, ci.y, @max(40, ci.w - 84), 16), m.fallback(bucket.label, bucket.id), 12, w.numericWeight(580), if (exhausted) pal.text_muted else pal.text, false);
                    try c.labelStyled(rect(ci.right() - 82, ci.y, 82, 16), pct_str, .{ .px = 11.5, .mono = true, .weight = .medium, .align_x = .right, .color = pct_col });
                    const bar_r = rect(ci.x, ci.y + 21, ci.w, 6);
                    if (exhausted) {
                        try c.box(bar_r, bar_r.h / 2, ui.theme.withAlpha(pal.text_subtle, if (pal.dark) 0.34 else 0.30));
                    } else {
                        try w.progressBar(c, bar_r, rem / 100, tone);
                    }
                    if (sub_line.len > 0) {
                        try c.labelStyled(rect(ci.x, ci.y + 30, ci.w, 14), sub_line, .{ .px = 11, .color = pal.text_subtle, .ellipsis = true });
                    }
                }
                p.y += 4;
            }
            if (quota.note.len > 0) try p.note(quota.note);
        }
        try p.endSection();
    }

    if (multi_oauth and (rt.Available or m.equal(key, "opencode"))) {
        try oauthAccountsCard(p, key, rt.Available, account, auth_job);
    }

    // Interactive OAuth Flow Card (when running/present)
    if (has_auth_flow) {
        try p.beginSection();
        try authFlowCard(p, key, auth_job.?);
        try p.endSection();
    }

    // ── 3. Pi Sub-tabs Pill Bar (Overview & config | Plugins (N) | Plugin Market) ──
    if (m.equal(key, "pi")) {
        var pi_plugins: usize = 0;
        for (s.data.extensions.plugins orelse &.{}) |pl| {
            const has_pi_extra = if (pl.pi_native_extra) |extra| extra.len > 0 else false;
            if (std.ascii.eqlIgnoreCase(pl.format, "pi") or has_pi_extra) pi_plugins += 1;
        }
        const sub_labels = [_]m.Str{
            s.local("Overview & config", "概览与配置"),
            try f.fmt("{s} ({d})", .{ s.local("Plugins", "插件管理"), pi_plugins }),
            s.local("Plugin Market", "插件市场"),
        };
        var sub_w: f32 = 8;
        for (sub_labels) |lbl| {
            const sz = try c.text.measure(lbl, .{ .px = 13 * c.scale, .weight = .medium }, 0);
            sub_w += @ceil(sz.width / c.scale) + 22;
        }
        const sub_row = p.spacedRow(28, 10);
        const pill_r = rect(sub_row.x, sub_row.y, @min(sub_row.w, sub_w), 28);
        if (try p.segmentAt(id("pi.subtab"), pill_r, &sub_labels, @min(s.runtime_subtab, 2))) |next_tab| {
            s.runtime_subtab = next_tab;
            if (next_tab == 2 and s.data.market.len == 0 and !s.data.market_loading) try f.emit(.{ .extension_search_market = (try s.editor(id("market.query"), "", false)).text() });
            c.requestFrame();
        }
        if (s.runtime_subtab != 0) {
            try piSubtabContent(p, s.runtime_subtab);
            return;
        }
    }

    // ── 4. Section `默认配置` (Default configuration) ──
    try p.section(s.local("Default configuration", "默认配置"));
    var cfg = if (s.data.settings.runtimes) |map| map.map.get(key) orelse m.protocol.RuntimeConfig{} else m.protocol.RuntimeConfig{};

    // Row 1: Default permissions (4-segment icon pill)
    const perm_idx = normalizePermModeIndex(cfg.mode);
    const perm_choices = [_]IconChoice{
        .{ .label = permModeShortLabel(s, 0), .icon = .lock },
        .{ .label = permModeShortLabel(s, 1), .icon = .pen_line },
        .{ .label = permModeShortLabel(s, 2), .icon = .shield_check },
        .{ .label = permModeShortLabel(s, 3), .icon = .shield_off },
    };
    const perm_w = @min(p.body.w, try measureIconChoices(c, &perm_choices));
    const perm_row = try p.flatRow(
        s.local("Default permissions", "默认权限"),
        permModeDesc(s, key, perm_idx),
        perm_w,
        30,
        true,
    );
    if (try iconSegmentedControl(p, m.keyed(id("runtime.mode"), key), perm_row, &perm_choices, perm_idx)) |next_pi| {
        cfg.mode = perm_mode_values[next_pi];
        try f.emit(.{ .runtime_save_config = .{ .runtime = key, .config = cfg } });
    }

    // Row 2: Default model (standard Model Picker with search, provider rail, custom & shared providers)
    const models = rt.Models orelse &.{};
    const active_meta = try m.model_picker.resolveRuntimeModelMeta(s, c.temp(), key, cfg.model);
    const model_field = try p.flatRow(
        s.local("Default model", "默认模型"),
        s.local("Used when a new session leaves the model blank; leave empty to use CLI default.", "新建会话未指定模型时默认使用此值，留空则沿用 CLI 默认配置。"),
        @min(290, @max(220, p.body.w * 0.44)),
        30,
        true,
    );
    if (try m.model_picker.paint(p, m.keyed(id("runtime.model"), key), model_field, .{
        .provider = key,
        .model = cfg.model,
        .effort = cfg.effort,
    }, .{
        .scoped_runtime = key,
        .allow_cli_default = true,
        .allow_effort = false,
        .empty_label = s.local("CLI default", "CLI 默认模型"),
        .show_add_provider = true,
    })) |picked| {
        try f.emit(.{ .runtime_set_default = .{ .runtime = key, .model = picked.model, .effort = "" } });
    }

    // Row 3: Speed tier (3-segment icon pill for speed-capable runtimes)
    const advertised_tiers = active_meta.service_tiers;
    if (advertised_tiers.len > 0 or runtimeSupportsSpeed(key)) {
        var tier_ids: std.ArrayList(m.Str) = .empty;
        var tier_descs: std.ArrayList(m.Str) = .empty;
        var tier_choices: std.ArrayList(IconChoice) = .empty;
        const ultra_purple = ui.theme.hex(if (pal.dark) 0xc084fc else 0x8b5cf6);
        if (advertised_tiers.len > 0) {
            for (advertised_tiers) |opt| {
                const idx_kind = normalizeSpeedTierIndex(opt.tier);
                const ic: w.IconId = if (idx_kind == 1) .zap else if (idx_kind == 2) .rocket else .gauge;
                const ic_col: ?w.Color = if (idx_kind == 1) pal.accent else if (idx_kind == 2) ultra_purple else null;
                const t_fill: ?w.Color = if (ic_col) |col| ui.theme.withAlpha(col, 0.14) else null;
                const t_rim: ?w.Color = if (ic_col) |col| ui.theme.withAlpha(col, 0.36) else null;
                try tier_ids.append(c.temp(), opt.tier);
                try tier_descs.append(c.temp(), localizedSpeedDesc(s, opt.tier, opt.description));
                try tier_choices.append(c.temp(), .{ .label = localizedSpeedLabel(s, opt.tier, opt.name), .icon = ic, .icon_color = ic_col, .tint_fill = t_fill, .tint_rim = t_rim });
            }
        } else {
            try tier_ids.append(c.temp(), "standard");
            try tier_descs.append(c.temp(), localizedSpeedDesc(s, "standard", ""));
            try tier_choices.append(c.temp(), .{ .label = localizedSpeedLabel(s, "standard", "Standard"), .icon = .gauge });

            try tier_ids.append(c.temp(), "fast");
            try tier_descs.append(c.temp(), localizedSpeedDesc(s, "fast", ""));
            try tier_choices.append(c.temp(), .{ .label = localizedSpeedLabel(s, "fast", "Fast"), .icon = .zap, .icon_color = pal.accent, .tint_fill = ui.theme.withAlpha(pal.accent, 0.14), .tint_rim = ui.theme.withAlpha(pal.accent, 0.36) });

            try tier_ids.append(c.temp(), "ultrafast");
            try tier_descs.append(c.temp(), localizedSpeedDesc(s, "ultrafast", ""));
            try tier_choices.append(c.temp(), .{ .label = localizedSpeedLabel(s, "ultrafast", "Ultrafast"), .icon = .rocket, .icon_color = ultra_purple, .tint_fill = ui.theme.withAlpha(ultra_purple, 0.14), .tint_rim = ui.theme.withAlpha(ultra_purple, 0.38) });
        }
        const cur_ti: usize = if (advertised_tiers.len > 0)
            l.selected(tier_ids.items, cfg.service_tier)
        else
            normalizeSpeedTierIndex(cfg.service_tier);
        const safe_ti = @min(cur_ti, tier_choices.items.len - 1);
        const tier_w = @min(p.body.w, try measureIconChoices(c, tier_choices.items));
        const tier_row = try p.flatRow(s.local("Speed tier", "响应速度"), tier_descs.items[safe_ti], tier_w, 30, true);
        if (try iconSegmentedControl(p, m.keyed(id("runtime.tier"), key), tier_row, tier_choices.items, safe_ti)) |next_ti| {
            cfg.service_tier = tier_ids.items[next_ti];
            try f.emit(.{ .runtime_save_config = .{ .runtime = key, .config = cfg } });
        }
    }

    // Row 4: Thinking level segmented control (replaced by Orchestrator when model is orchestrator)
    const orch_opts = active_meta.orchestrator;
    const is_orch = m.equal(key, "agy") and orch_opts != null;
    if (!is_orch) {
        const track = m.keyed(id("runtime.effort"), key);
        const draft = try s.editor(m.keyed(track, cfg.model), cfg.effort, false);
        const advertised = active_meta.efforts;
        const fallback_levels = [_]m.Str{ "low", "medium", "high", "xhigh", if (m.equal(cfg.effort, "persistent")) "" else cfg.effort };
        const efforts = if (advertised.len == 0) &fallback_levels else advertised;
        if (advertised.len > 0 or models.len == 0) {
            if (try @import("thinking_level.zig").controlResolved(p, track, efforts, draft.text(), active_meta.default_effort)) |value| {
                try draft.setText(value);
                try f.emit(.{ .runtime_set_default = .{ .runtime = key, .model = cfg.model, .effort = draft.text() } });
            }
        }
    }

    // Optional AGY Orchestrator planner/executor rows inside Default configuration card
    if (m.equal(key, "agy") and (orch_opts != null or cfg.orchestrator != null)) {
        var orch = cfg.orchestrator orelse m.protocol.OrchestratorConfig{};
        const planners = if (orch_opts) |o| o.planners orelse &.{} else &.{};
        const executors = if (orch_opts) |o| o.executors orelse &.{} else &.{};
        if (planners.len > 0) {
            const p_opts = try c.temp().alloc(m.Str, planners.len + 1);
            p_opts[0] = s.local("Default", "默认");
            for (planners, 1..) |pid, idx_p| p_opts[idx_p] = try m.model_name.resolveDisplayName(c.temp(), "", pid);
            const cur_p = if (orch.planner_model.len == 0) 0 else l.selected(planners, orch.planner_model) + 1;
            if (try l.choice(f, id("agy.orch.planner"), try p.flatRow(s.local("Orchestrator planner", "编排规划模型"), "", 220, 30, executors.len > 0), p_opts, @min(cur_p, p_opts.len - 1))) |pi| {
                orch.planner_model = if (pi == 0) "" else planners[pi - 1];
                cfg.orchestrator = orch;
                try f.emit(.{ .runtime_save_config = .{ .runtime = key, .config = cfg } });
            }
        }
        if (executors.len > 0) {
            const e_opts = try c.temp().alloc(m.Str, executors.len + 1);
            e_opts[0] = s.local("Default", "默认");
            for (executors, 1..) |eid, idx_e| e_opts[idx_e] = try m.model_name.resolveDisplayName(c.temp(), "", eid);
            const cur_e = if (orch.executor_model.len == 0) 0 else l.selected(executors, orch.executor_model) + 1;
            if (try l.choice(f, id("agy.orch.executor"), try p.flatRow(s.local("Orchestrator executor", "编排执行模型"), "", 220, 30, false), e_opts, @min(cur_e, e_opts.len - 1))) |ei| {
                orch.executor_model = if (ei == 0) "" else executors[ei - 1];
                cfg.orchestrator = orch;
                try f.emit(.{ .runtime_save_config = .{ .runtime = key, .config = cfg } });
            }
        }
    }

    // ── 5. Section `运行时` (Runtime) ──
    try p.section(s.local("Runtime", "运行时"));
    const rt_field_w = @min(460, @max(280, p.body.w * 0.64));
    const exe_key = m.keyed(id("runtime.exe"), key);
    const exe_ed = try s.editor(exe_key, cfg.executable, false);
    const exe_placeholder = if (rt.Path.len > 0)
        try f.fmt("{s}: {s}", .{ s.local("Auto-detected", "已自动检测"), rt.Path })
    else
        try f.fmt("{s} ({s})", .{ s.local("Auto-detect from PATH", "从 PATH 自动检测"), key });
    const exe_area = try p.flatRow(
        s.local("Executable path", "可执行文件路径"),
        s.local("Leave empty to auto-detect from PATH.", "留空时自动从 PATH 检测。"),
        rt_field_w,
        30,
        true,
    );
    if (!exe_area.intersect(p.view).isEmpty()) {
        const browse_lbl = s.local("Browse…", "浏览…");
        const bw_browse = @min(96, try l.buttonWidth(c, browse_lbl, .folder_open));
        const has_exe = std.mem.trim(u8, exe_ed.text(), " \t").len > 0;
        const clear_w: f32 = if (has_exe) 32 else 0;
        const input_w = @max(60, exe_area.w - bw_browse - clear_w - 8);
        _ = try w.textInput(c, exe_key, rect(exe_area.x, exe_area.y, input_w, 30), exe_ed, .{
            .placeholder = exe_placeholder,
            .font = .{ .px = 12, .mono = true },
        });
        const browse_x = exe_area.x + input_w + 8;
        if (try l.glassButton(c, m.keyed(id("runtime.browse"), key), rect(browse_x, exe_area.y, bw_browse, 30), browse_lbl, .folder_open, true)) {
            try f.emit(.{ .runtime_browse_executable = key });
        }
        if (has_exe) {
            const clr_r = rect(exe_area.right() - 30, exe_area.y, 30, 30);
            if ((try w.iconButton(c, m.keyed(id("runtime.exe.clear"), key), clr_r, .rotate_ccw, .{})).clicked) {
                try exe_ed.setText("");
                c.requestFrame();
            }
        }
    }

    const args_key = m.keyed(id("runtime.args"), key);
    const args_ed = try s.editor(args_key, cfg.extra_args, false);
    const args_area = try p.flatRow(
        s.local("Extra CLI arguments", "附加启动参数"),
        s.local("Parsed safely into argv tokens without a shell.", "安全拆分为 argv 参数数组直接传递，不经过 shell 解释执行。"),
        rt_field_w,
        30,
        true,
    );
    if (!args_area.intersect(p.view).isEmpty()) {
        _ = try w.textInput(c, args_key, args_area, args_ed, .{
            .placeholder = runtimeArgsPlaceholder(key),
            .font = .{ .px = 12, .mono = true },
        });
    }

    // Row 3: Custom environment variables toggle + expandable KEY=VALUE editor
    const saved_env = cfg.env orelse &.{};
    const env_sig = m.keyed(id("runtime.env.sig"), try f.fmt("{s}:{d}", .{ key, saved_env.len }));
    if (s.runtime_env_synced[ridx] != env_sig) {
        s.runtime_env_synced[ridx] = env_sig;
        s.runtime_env_rows[ridx] = saved_env.len;
        s.runtime_env_expanded[ridx] = saved_env.len > 0;
    }
    const env_open = s.runtime_env_expanded[ridx];
    const env_desc = if (s.runtime_env_rows[ridx] > 0)
        try f.fmt("{d} {s}", .{ s.runtime_env_rows[ridx], s.local("variables", "项") })
    else
        s.local("Optional", "可选");
    const env_row = try p.flatRow(s.local("Custom environment variables", "自定义环境变量"), env_desc, 44, 24, false);
    if (try p.toggleAt(m.keyed(id("runtime.env.toggle"), key), env_row, env_open)) |next_open| {
        s.runtime_env_expanded[ridx] = next_open;
        if (next_open and s.runtime_env_rows[ridx] == 0) s.runtime_env_rows[ridx] = 1;
        c.requestFrame();
    }
    if (s.runtime_env_expanded[ridx]) {
        const row_count = s.runtime_env_rows[ridx];
        var remove_idx: ?usize = null;
        for (0..row_count) |ei| {
            const init_k = if (ei < saved_env.len) saved_env[ei].key else "";
            const init_v = if (ei < saved_env.len) saved_env[ei].value else "";
            const k_id = w.childId(m.keyed(id("runtime.env.k"), key), ei);
            const v_id = w.childId(m.keyed(id("runtime.env.v"), key), ei);
            const k_ed = try s.editor(k_id, init_k, false);
            const v_ed = try s.editor(v_id, init_v, false);
            const er = p.row(30);
            if (er.intersect(p.view).isEmpty()) continue;
            const del_w: f32 = 28;
            const field_w = @max(40, (er.w - del_w - 12) / 2);
            _ = try w.textInput(c, k_id, rect(er.x, er.y, field_w, 30), k_ed, .{ .placeholder = "KEY", .font = .{ .px = 12, .mono = true } });
            _ = try w.textInput(c, v_id, rect(er.x + field_w + 6, er.y, field_w, 30), v_ed, .{ .placeholder = "VALUE", .font = .{ .px = 12, .mono = true } });
            if ((try w.iconButton(c, w.childId(m.keyed(id("runtime.env.rm"), key), ei), rect(er.right() - del_w, er.y, del_w, 30), .trash, .{})).clicked) {
                remove_idx = ei;
            }
        }
        if (remove_idx) |rm| {
            for (rm..row_count - 1) |ei| {
                const next_k = (try s.editor(w.childId(m.keyed(id("runtime.env.k"), key), ei + 1), "", false)).text();
                const next_v = (try s.editor(w.childId(m.keyed(id("runtime.env.v"), key), ei + 1), "", false)).text();
                const dup_k = try c.temp().dupe(u8, next_k);
                const dup_v = try c.temp().dupe(u8, next_v);
                try (try s.editor(w.childId(m.keyed(id("runtime.env.k"), key), ei), "", false)).setText(dup_k);
                try (try s.editor(w.childId(m.keyed(id("runtime.env.v"), key), ei), "", false)).setText(dup_v);
            }
            try (try s.editor(w.childId(m.keyed(id("runtime.env.k"), key), row_count - 1), "", false)).setText("");
            try (try s.editor(w.childId(m.keyed(id("runtime.env.v"), key), row_count - 1), "", false)).setText("");
            s.runtime_env_rows[ridx] -= 1;
            c.requestFrame();
        }
        const add_row = p.row(28);
        const add_lbl = s.local("Add variable", "添加变量");
        const add_w = @min(add_row.w, try l.buttonWidth(c, add_lbl, .plus));
        if (!add_row.intersect(p.view).isEmpty() and try l.glassButton(c, m.keyed(id("runtime.env.add"), key), rect(add_row.x, add_row.y, add_w, 28), add_lbl, .plus, true)) {
            s.runtime_env_rows[ridx] += 1;
            c.requestFrame();
        }
    }

    try p.endSection();
    var env: std.ArrayList(m.protocol.EnvVar) = .empty;
    if (s.runtime_env_expanded[ridx]) {
        for (0..s.runtime_env_rows[ridx]) |i| {
            const k = try s.editor(w.childId(m.keyed(id("runtime.env.k"), key), i), if (i < saved_env.len) saved_env[i].key else "", false);
            const v = try s.editor(w.childId(m.keyed(id("runtime.env.v"), key), i), if (i < saved_env.len) saved_env[i].value else "", false);
            const name = std.mem.trim(u8, k.text(), " \t");
            if (name.len > 0) try env.append(c.temp(), .{ .key = name, .value = v.text() });
        }
    }
    const same_env = env.items.len == saved_env.len and for (env.items, saved_env) |a, b| {
        if (!m.equal(a.key, b.key) or !m.equal(a.value, b.value)) break false;
    } else true;
    if (m.equal(exe_ed.text(), cfg.executable) and m.equal(args_ed.text(), cfg.extra_args) and same_env) return;
    switch (try l.draftFooter(p, m.keyed(id("runtime.footer"), key), m.keyed(id("runtime.reset"), key), m.keyed(id("runtime.save"), key), s.local("Reset", "重置"), false)) {
        .reset => {
            try exe_ed.setText(cfg.executable);
            try args_ed.setText(cfg.extra_args);
            for (0..@max(saved_env.len, s.runtime_env_rows[ridx])) |i| {
                const k = if (i < saved_env.len) saved_env[i].key else "";
                const v = if (i < saved_env.len) saved_env[i].value else "";
                try (try s.editor(w.childId(m.keyed(id("runtime.env.k"), key), i), k, false)).setText(k);
                try (try s.editor(w.childId(m.keyed(id("runtime.env.v"), key), i), v, false)).setText(v);
            }
            s.runtime_env_rows[ridx] = saved_env.len;
            s.runtime_env_expanded[ridx] = saved_env.len > 0;
            c.requestFrame();
        },
        .save => {
            cfg.executable = std.mem.trim(u8, exe_ed.text(), " \t");
            cfg.extra_args = std.mem.trim(u8, args_ed.text(), " \t");
            cfg.env = env.items;
            try f.emit(.{ .runtime_save_config = .{ .runtime = key, .config = cfg } });
        },
        .none => {},
    }
}

pub fn compactEditDivider(p: *Pane, key: u64, label: m.Str, initial: m.Str, placeholder: m.Str, divider: bool) !*m.Editor {
    const ed = try p.f.s.editor(key, initial, false);
    const area = try p.flatRow(label, "", @min(280, p.body.w * 0.60), 30, divider);
    if (!area.intersect(p.view).isEmpty()) _ = try w.textInput(p.f.c, key, area, ed, .{ .placeholder = placeholder, .font = .{ .px = 12.5 } });
    return ed;
}

pub fn compactEdit(p: *Pane, key: u64, label: m.Str, initial: m.Str, placeholder: m.Str) !*m.Editor {
    return compactEditDivider(p, key, label, initial, placeholder, true);
}

fn detailLine(p: *Pane, title: m.Str, value_width: f32) !w.Rect {
    const c = p.f.c;
    const row = p.spacedRow(36, 0);
    const area = row.inset(.{ .left = @max(0, row.w - value_width) });
    if (!row.intersect(p.view).isEmpty()) {
        if (p.group) |group| {
            if (row.y > group.outer.y + 6) try w.divider(c, rect(row.x, row.y, row.w, 1 / c.scale), false);
        }
        try c.label(rect(row.x, row.y, @max(0, area.x - row.x - 8), row.h), title, 13, c.palette.text, false);
    }
    return area;
}

pub fn detailPair(p: *Pane, title: m.Str, value: m.Str) !void {
    const area = try detailLine(p, title, p.body.w * 0.58);
    if (!area.intersect(p.view).isEmpty()) try p.f.c.labelStyled(area, value, .{ .px = 12.5, .mono = true, .align_x = .right, .color = p.f.c.palette.text_muted });
}

fn shortcuts(p: *Pane) !void {
    const s = p.f.s;
    const c = p.f.c;
    const rows = [_][5]m.Str{
        .{ "Command palette", "命令面板", "Jump to any session or run quick commands", "跳转会话或执行快捷命令", "K" },
        .{ "New session", "新建会话", "Create a new session in the current project", "在当前项目中新建会话", "N" },
        .{ "Toggle sidebar", "切换侧边栏", "Show or hide the left session list", "显示或隐藏左侧会话列表", "B" },
        .{ "Settings", "设置", "Open or close this settings page", "打开或关闭设置", "," },
        .{ "Send", "发送", "Send or queue the current message in composer", "发送当前消息或加入队列", "Enter" },
        .{ "Model picker", "选择模型", "Open or close the agent and model picker", "打开或关闭智能体和模型选择器", "M" },
        .{ "Toggle workspace panel", "切换工作区", "Show or hide Files, Changes, and Handoffs", "显示或隐藏文件、更改与交接", "\\" },
        .{ "Toggle Git log", "切换 Git 日志", "Open or collapse the Git branch commit log", "打开或收起 Git 分支提交日志", "J" },
        .{ "Archive session", "归档会话", "Archive or unarchive the active session", "归档当前会话或取消归档", "E" },
    };
    for (rows, 0..) |entry, i| {
        if (i == 0 or i == 4) try p.section(if (i == 0) s.local("Navigation", "导航") else s.local("Conversation & Workspace", "对话与工作区"));
        const r = try p.flatRow(s.local(entry[0], entry[1]), s.local(entry[2], entry[3]), 102, 24, i != 3 and i != 8);
        if (r.intersect(p.view).isEmpty()) continue;
        var right = r.right();
        for ([_]m.Str{ entry[4], if (@import("builtin").os.tag == .macos) "⌘" else "Ctrl" }) |key| {
            const measured = try c.text.measure(key, .{ .px = 11 * c.scale, .weight = .medium, .mono = true }, 0);
            const width = @max(22, @ceil(measured.width / c.scale) + 12);
            try w.keycap(c, rect(right - width, r.y + 1, width, 22), key);
            right -= width + 4;
        }
    }
}

fn storage(p: *Pane) !void {
    const f = p.f;
    const s = f.s;
    const c = f.c;
    const data = &s.data;

    // Storage & Environment summary
    try p.section(s.local("Storage & environment", "存储与运行环境"));
    var ready_agents: usize = 0;
    for (runtime_ids) |rid| {
        if (runtime(data, rid)) |rt| if (rt.Available) {
            ready_agents += 1;
        };
    }
    const agent_summary = try f.fmt("{d} / {d} {s}", .{ ready_agents, runtime_ids.len, s.local("ready", "就绪") });
    const agents_row = try p.flatRow(s.local("Detected agents", "已检测的智能体"), s.local("Local agent CLIs detected on this machine.", "本机已检测到的智能体 CLI。"), 200, 28, true);
    const manage_lbl = s.local("Manage", "管理");
    const manage_w = @min(agents_row.w * 0.55, try l.buttonWidth(c, manage_lbl, .chevron_right));
    try c.labelStyled(agents_row.inset(.{ .right = manage_w + 10 }), agent_summary, .{ .px = 12.5, .mono = true, .align_x = .right, .color = c.palette.text_subtle });
    if (!agents_row.intersect(p.view).isEmpty()) {
        const mr = rect(agents_row.right() - manage_w, agents_row.y, manage_w, 28);
        const minput = try c.control(id("storage.manage_agents"), mr, true);
        try c.border(mr, 8, ui.glass.glassControlBg(c.palette, minput.hovered), if (minput.hovered) c.palette.border_strong else ui.glass.glassCardBorder(c.palette), 1 / c.scale);
        try c.labelWeight(mr.inset(.{ .left = 10, .right = 22 }), manage_lbl, 12, w.numericWeight(540), c.palette.text, false);
        try c.icon(.chevron_right, rect(mr.right() - 18, mr.y + 8, 12, 12), if (minput.hovered) c.palette.accent else c.palette.icon_muted);
        if (minput.clicked) {
            s.show(.agents);
            try f.emit(.{ .select_tab = .agents });
        }
    }
    const dir_display = m.fallback(data.data_dir, m.fallback(data.extensions.data_dir, "—"));
    const dir_has_path = data.data_dir.len > 0 or data.extensions.data_dir.len > 0;
    const copy_lbl = s.local("Copy", "复制");
    const reveal_lbl = s.local("Open in file manager", "在文件管理器中打开");
    const copy_w = try l.buttonWidth(c, copy_lbl, .copy);
    const reveal_w = try l.buttonWidth(c, reveal_lbl, .folder_open);
    const wrap_actions = p.body.w < copy_w + 8 + reveal_w;
    const dir_row = try p.flatRow(s.tr(.data_directory), s.local("Stores SQLite state, isolated Git worktrees, logs, and settings.", "保存 SQLite 数据、独立 Git 工作树、日志和设置。"), @min(p.body.w, 280 + copy_w + reveal_w + 16), if (wrap_actions) 62 else 28, true);
    if (!wrap_actions) try c.labelStyled(dir_row.inset(.{ .right = copy_w + reveal_w + 16 }), dir_display, .{ .px = 12, .mono = true, .align_x = .right, .color = c.palette.text_muted });
    if (!dir_row.intersect(p.view).isEmpty()) {
        if (try l.glassButton(c, id("storage.copy_dir"), rect(if (wrap_actions) dir_row.right() - copy_w else dir_row.right() - copy_w - reveal_w - 8, dir_row.y, copy_w, 28), copy_lbl, .copy, dir_has_path)) {
            try l.copyText(f, m.fallback(data.data_dir, data.extensions.data_dir));
        }
        if (try l.glassButton(c, id("storage.reveal_dir"), rect(dir_row.right() - reveal_w, if (wrap_actions) dir_row.y + 34 else dir_row.y, reveal_w, 28), reveal_lbl, .folder_open, true)) {
            try f.emit(.reveal_data_dir);
        }
    }

    const settings_file = if (dir_has_path) try std.fs.path.join(c.temp(), &.{ dir_display, "settings.json" }) else "—";
    const file_row = try p.flatRow(s.local("Main settings file", "主配置文件"), s.local("Global settings and references to provider, runtime and sandbox files in config/.", "保存全局设置，关联 config/ 下的供应商、运行时和沙箱配置。"), @min(p.body.w, 280 + 8 + copy_w), 28, false);
    if (!file_row.intersect(p.view).isEmpty()) {
        try c.labelStyled(file_row.inset(.{ .right = copy_w + 8 }), settings_file, .{ .px = 12, .mono = true, .align_x = .right, .color = c.palette.text_muted });
        if (try l.glassButton(c, id("storage.copy.settings"), rect(file_row.right() - copy_w, file_row.y, copy_w, 28), copy_lbl, .copy, dir_has_path)) try l.copyText(f, settings_file);
    }
    try proxySettings(p);
    try p.section(s.local("Backend daemon", "后端服务"));
    const daemon = data.daemon orelse m.protocol.ConnectInfo{};
    const active_runs = @max(@as(i64, @intCast(data.snapshot_active_runs)), daemon.ActiveRuns) +| @max(0, daemon.ActiveDAGRuns);
    const active_terms = @max(0, daemon.ActiveTerminals);
    const active_jobs = @max(0, data.active_jobs);
    const row = try p.flatRow(s.local("Daemon updates", "后端服务更新"), s.local("Restart the daemon to apply runtime updates.", "重启后端服务以应用运行时更新。"), @min(p.body.w, 260), 30, false);
    try restartControls(p, row, active_runs, active_terms, active_jobs);

    try p.section(s.tr(.storage_used));
    const stats = data.storage orelse m.protocol.StorageStats{};
    const fields = [_]m.Str{ s.local("Database", "数据库"), "WAL", s.local("Archives", "归档"), s.local("Artifacts", "产物"), s.local("Backups", "备份"), s.local("Attachments", "附件"), s.local("Runtime caches", "运行时缓存"), s.local("Total managed", "管理的总空间") };
    var cache: i64 = 0;
    if (stats.runtime_profile_bytes) |map| for (map.map.values()) |bytes| {
        cache += bytes;
    };
    for (fields, [_]i64{ stats.store.db_bytes, stats.store.wal_bytes, stats.store.archives_bytes, stats.store.artifacts_bytes, stats.store.backups_bytes, stats.attachments_bytes, cache, stats.total_managed_bytes }) |label, bytes| try detailPair(p, label, if (data.storage != null) try f.fmt("{Bi:.1}", .{@as(u64, @intCast(@max(0, bytes)))}) else "—");
    if (data.storage != null and stats.store.reclaimable_bytes >= (1 << 20)) {
        const rec_val = try f.fmt("{Bi:.1} · {s}", .{
            @as(u64, @intCast(stats.store.reclaimable_bytes)),
            s.local("auto-compacts when idle", "空闲时自动压缩"),
        });
        try detailPair(p, s.local("Reclaimable space", "可回收空间"), rec_val);
    }
    try p.cardDivider();
    const maint_busy = data.storage_maintaining;
    const maint_lbl = if (maint_busy)
        s.local("Compacting database…", "正在维护并压缩数据库…")
    else
        s.local("Maintain / Vacuum", "维护并压缩数据库");
    if (try l.settingsGlassButtonState(c, id("storage.maintain"), p.actionRow(28), maint_lbl, .database, !maint_busy, maint_busy)) {
        try f.emit(.storage_maintain);
    }
    if (maint_busy) {
        try l.indeterminateBar(c, p.spacedRow(3, 6), c.palette.accent);
    } else if (data.storage_maintain_status.len > 0) {
        const tone: w.Tone = if (data.storage_maintain_ok == true) .success else if (data.storage_maintain_ok == false) .danger else .info;
        try l.banner(p, data.storage_maintain_status, tone);
    }

    // Danger Zone: explicit Stop daemon & quit
    try p.section(s.local("Danger zone", "危险操作"));
    const stop_row = try p.flatRow(s.local("Stop daemon & quit", "停止后端服务并退出"), s.local("Stop all active runs, terminals, and close the background daemon.", "停止所有运行中的任务与终端并彻底关闭后台服务。"), 184, 30, false);
    if (!stop_row.intersect(p.view).isEmpty()) {
        if (try l.dangerGlassButton(c, id("daemon.shutdown"), stop_row, s.local("Stop daemon & quit", "停止服务并退出"), .power, s.data.connected)) {
            s.confirm_shutdown = true;
            s.open = false;
            c.requestFrame();
        }
    }
}

/// Index of a settings.proxy mode in the mode segment: inherit, manual, direct.
fn proxyModeIndex(mode: m.Str) usize {
    if (std.ascii.eqlIgnoreCase(mode, "manual")) return 1;
    if (std.ascii.eqlIgnoreCase(mode, "direct")) return 2;
    return 0;
}

/// Application proxy. One setting covers the browser engine, daemon HTTP
/// requests and agent child processes. The daemon resolves it and reports the
/// result as proxy_status in settings.get.
fn proxySettings(p: *Pane) !void {
    const f = p.f;
    const s = f.s;
    const c = f.c;
    const cfg = s.data.settings.proxy;
    const mode_idx = proxyModeIndex(cfg.mode);
    const modes = [_]m.Str{ "inherit", "manual", "direct" };
    try p.section(s.local("Network proxy", "网络代理"));

    const url_ed = try s.editor(id("proxy.url"), cfg.url, false);
    const bypass_ed = try s.editor(id("proxy.no_proxy"), cfg.no_proxy, false);
    const pac_ed = try s.editor(id("proxy.pac_url"), cfg.pac_url, false);
    var draft: m.protocol.ProxyConfig = .{
        .mode = modes[mode_idx],
        .url = std.mem.trim(u8, url_ed.text(), " \t"),
        .no_proxy = std.mem.trim(u8, bypass_ed.text(), " \t"),
        .pac_url = std.mem.trim(u8, pac_ed.text(), " \t"),
    };

    const mode_row = try p.flatRow(s.local("Proxy mode", "代理模式"), s.local(
        "Inherit reads HTTP_PROXY, HTTPS_PROXY and NO_PROXY. Manual uses the URL below. Direct uses no proxy. Applies to the built-in browser, daemon requests and agents.",
        "继承：读取 HTTP_PROXY、HTTPS_PROXY 和 NO_PROXY。手动：使用下方地址。直连：不使用代理。设置作用于内置浏览器、后端请求和智能体。",
    ), 260, 30, true);
    if (try p.segmentAt(id("proxy.mode"), mode_row, &.{ s.local("Inherit", "继承"), s.local("Manual", "手动"), s.local("Direct", "直连") }, mode_idx)) |i| {
        if (i != mode_idx) {
            draft.mode = modes[i];
            try f.emit(.{ .set_proxy_config = draft });
        }
    }

    if (mode_idx == 1) {
        _ = try compactEditDivider(p, id("proxy.url"), s.local("Proxy URL", "代理地址"), cfg.url, "http://127.0.0.1:7890", true);
        _ = try compactEditDivider(p, id("proxy.no_proxy"), s.local("Bypass hosts", "直连主机"), cfg.no_proxy, "corp.example, .internal", true);
        _ = try compactEditDivider(p, id("proxy.pac_url"), s.local("PAC URL (browser only)", "PAC 地址（仅浏览器）"), cfg.pac_url, "http://host/proxy.pac", false);
        const save_lbl = s.local("Save proxy", "保存代理");
        const save_w = try l.buttonWidth(c, save_lbl, null);
        const save_row = try p.flatRow(s.local("Apply", "应用"), s.local("Saves the proxy settings. Loopback hosts always go direct.", "保存代理设置。本机回环地址始终直连。"), save_w, 28, false);
        if (!save_row.intersect(p.view).isEmpty()) {
            if (try l.settingsGlassButton(c, id("proxy.save"), rect(save_row.right() - save_w, save_row.y, save_w, 28), save_lbl, null, true)) {
                try f.emit(.{ .set_proxy_config = draft });
            }
        }
    }

    const st = s.data.proxy_status orelse return;
    if (st.problem.len > 0) {
        try l.banner(p, st.problem, .warning);
        return;
    }
    const active = if (std.mem.eql(u8, st.mode, "direct") or st.source.len == 0 or std.mem.eql(u8, st.source, "none") or std.mem.eql(u8, st.source, "direct"))
        s.local("Direct (no proxy)", "直连（无代理）")
    else if (st.pac_url.len > 0 and st.http.len == 0)
        try f.fmt("PAC {s}", .{st.pac_url})
    else if (std.mem.eql(u8, st.http, st.https))
        st.http
    else
        try f.fmt("http {s} · https {s}", .{ m.fallback(st.http, "-"), m.fallback(st.https, "-") });
    try detailPair(p, s.local("Active proxy", "当前代理"), active);
    if (st.browser_restart_required) {
        try l.banner(p, s.local(
            "The built-in browser still uses the old proxy. Restart the daemon to apply the new proxy.",
            "内置浏览器仍在使用旧代理。重启后端服务后新代理生效。",
        ), .warning);
    }
}

fn restartControls(p: *Pane, area: w.Rect, active_runs: i64, active_terms: i64, active_jobs: i64) !void {
    const f = p.f;
    const s = f.s;
    const c = f.c;
    const busy = active_runs > 0 or active_terms > 0 or active_jobs > 0;
    if (try l.settingsGlassButtonState(c, id("daemon.restart"), area, if (s.data.restarting) s.tr(.restarting) else s.tr(.restart_backend), .refresh, !s.data.restarting, s.data.restarting)) {
        if (busy) {
            s.confirm_restart = true;
            c.requestFrame();
        } else try f.emit(.restart_backend_daemon);
    }
    if (s.data.restarting) {
        try l.indeterminateBar(c, p.spacedRow(3, 6), c.palette.accent);
    }
    if (s.confirm_restart) {
        const msg = try f.fmt("{s} ({s}: {d}, {s}: {d}, {s}: {d})", .{
            s.local("Restarting interrupts active work.", "重启会中断运行中的任务和终端。"),
            s.local("Runs", "任务"),
            active_runs,
            s.local("Terminals", "终端"),
            active_terms,
            s.local("Jobs", "作业"),
            active_jobs,
        });
        try l.banner(p, msg, .warning);
        const action = p.row(32);
        if (try l.dangerGlassButton(c, id("restart.confirm"), l.column(action, 0, 2, 8), s.tr(.restart_now), null, true)) {
            try f.emit(.restart_backend_daemon);
            s.confirm_restart = false;
        }
        if (try l.glassButton(c, id("restart.cancel"), l.column(action, 1, 2, 8), s.tr(.cancel), null, true)) {
            s.confirm_restart = false;
            c.requestFrame();
        }
    }
}

fn formatMB(f: *m.Frame, bytes: i64) !m.Str {
    const mb = @as(f64, @floatFromInt(@max(0, bytes))) / (1024.0 * 1024.0);
    return f.fmt("{d:.1} MB", .{mb});
}

fn rgbBytes(color: w.Color) [3]u8 {
    var out: [3]u8 = undefined;
    for (&out, color[0..3]) |*byte, ch| byte.* = @intFromFloat(@round(std.math.clamp(ch, 0, 1) * 255));
    return out;
}
fn appIcon(f: *m.Frame, r: w.Rect) !void {
    const rich = @import("rich");
    const brand = rich.kephal_brand;
    const c = f.c;
    const pal = c.palette;
    const brand_col = if (pal.preset == .spring_missive)
        (if (pal.dark) pal.primary else pal.primary_fill)
    else if (pal.primary_fill[3] > 0)
        pal.primary_fill
    else if (pal.primary[3] > 0)
        pal.primary
    else
        pal.accent;
    const acc = rgbBytes(brand_col);
    const bg = rgbBytes(pal.canvas);
    const bg2 = rgbBytes(pal.bg2);
    const size: u16 = @intFromFloat(@ceil(r.w * c.scale));
    const key = std.hash.Wyhash.hash(m.id("about.icon"), &(@as([2]u8, @bitCast(size)) ++ acc ++ bg ++ bg2 ++ [1]u8{@intFromBool(pal.dark)}));
    const s = f.s;
    const engine = @intFromPtr(&c.text);
    if (engine != s.wp_thumb_engine) {
        s.wp_thumb_engine = engine;
        s.wp_thumb_cache.clearRetainingCapacity();
    }
    const uv = s.wp_thumb_cache.get(key) orelse blk: {
        const pixels = try brand.rasterizeAppIcon(c.temp(), size, acc, bg, bg2, pal.dark, false);
        const cached = try c.text.cacheColorRect(size, size, pixels);
        try s.wp_thumb_cache.put(s.allocator, key, cached);
        break :blk cached;
    };
    try c.scene.glyph(c.pixels(r), uv, @splat(1), true);
}

fn formatIsoShort(f: *m.Frame, raw: m.Str) !m.Str {
    if (raw.len >= 16 and raw[4] == '-' and raw[7] == '-' and (raw[10] == 'T' or raw[10] == ' ')) {
        return f.fmt("{s} {s}", .{ raw[0..10], raw[11..16] });
    }
    return raw;
}

fn about(p: *Pane) !void {
    const f = p.f;
    const s = f.s;
    const c = f.c;
    const d = s.data.daemon orelse m.protocol.ConnectInfo{};
    const upd = s.data.updater;
    const check_info = if (upd) |u| u.check else m.protocol.AppUpdateCheckInfo{};
    const job = if (upd) |u| u.job else m.protocol.AppUpdateJob{};
    const downloading = m.equal(job.status, "downloading") or m.equal(job.status, "verifying") or m.equal(job.status, "installing");
    const ready_restart = m.equal(job.status, "ready_to_restart") or job.can_restart;
    const downloaded = m.equal(job.status, "downloaded") or job.downloaded_path.len > 0;
    const show_restart_hero = upd == null or m.equal(check_info.status, "unsupported");

    try p.section(s.local("Application", "应用程序"));
    _ = p.spacedRow(12, 0);
    const app_name = "Kephal Desktop";
    const tw = @ceil((try c.text.measure(app_name, .{ .px = 15 * c.scale, .weight = w.numericWeight(650) }, 0)).width / c.scale);
    const version = m.fallback(check_info.current_version, m.fallback(d.Version, "—"));
    const vw = @ceil((try c.text.measure(version, .{ .px = 11.5 * c.scale, .mono = true }, 0)).width / c.scale) + 12;
    const check_lbl = s.local("Check for updates", "检查更新");
    const restart_lbl = if (s.data.restarting) s.tr(.restarting) else s.tr(.restart_backend);
    const check_width = try l.buttonWidth(c, check_lbl, .refresh);
    const restart_width = if (show_restart_hero) try l.buttonWidth(c, restart_lbl, .refresh) else @as(f32, 0);
    const inline_actions_w = check_width + (if (restart_width > 0) 8 + restart_width else 0);
    const inline_actions = p.body.w >= 60 + tw + 8 + vw + 16 + inline_actions_w;

    const hero = p.spacedRow(48, 0);
    const icon = rect(hero.x, hero.y + (hero.h - 46) / 2, 46, 46);
    try appIcon(f, icon);
    const body = rect(hero.x + 60, hero.y, @max(40, hero.w - 60 - (if (inline_actions) inline_actions_w + 12 else 0)), hero.h);
    try c.labelWeight(rect(body.x, body.y + 4, @min(tw, body.w), 22), app_name, 15, w.numericWeight(650), c.palette.text, false);
    if (tw + 8 + vw <= body.w) {
        const pill = rect(body.x + tw + 8, body.y + 5, vw, 20);
        try c.border(pill, 6, c.palette.code_bg, c.palette.border_subtle, 1);
        try c.labelStyled(pill, version, .{ .px = 11.5, .weight = w.numericWeight(560), .mono = true, .align_x = .center });
    }
    try c.label(rect(body.x, body.y + 26, body.w, 18), try f.fmt("{s} · {s}", .{ m.fallback(check_info.channel, "stable"), m.fallback(check_info.platform, @tagName(@import("builtin").os.tag)) }), 11.5, c.palette.text_muted, false);

    const active_runs = @max(@as(i64, @intCast(s.data.snapshot_active_runs)), d.ActiveRuns) +| @max(0, d.ActiveDAGRuns);
    const active_terms = @max(0, d.ActiveTerminals);
    const active_jobs = @max(0, s.data.active_jobs);
    if (inline_actions) {
        if (try l.settingsGlassButton(c, id("about.check"), rect(hero.right() - inline_actions_w, hero.y, check_width, hero.h), check_lbl, .refresh, !downloading)) try f.emit(.check_updates);
        if (show_restart_hero) {
            const busy = active_runs > 0 or active_terms > 0 or active_jobs > 0;
            if (try l.settingsGlassButtonState(c, id("daemon.restart"), rect(hero.right() - restart_width, hero.y, restart_width, hero.h), restart_lbl, .refresh, !s.data.restarting, s.data.restarting)) {
                if (busy) {
                    s.confirm_restart = true;
                    c.requestFrame();
                } else try f.emit(.restart_backend_daemon);
            }
        }
        if (s.data.restarting) {
            try l.indeterminateBar(c, p.spacedRow(3, 8), c.palette.accent);
        }
        if (s.confirm_restart) {
            _ = p.spacedRow(10, 0);
            const msg = try f.fmt("{s} ({s}: {d}, {s}: {d}, {s}: {d})", .{
                s.local("Restarting interrupts active work.", "重启会中断运行中的任务和终端。"),
                s.local("Runs", "任务"),
                active_runs,
                s.local("Terminals", "终端"),
                active_terms,
                s.local("Jobs", "作业"),
                active_jobs,
            });
            try l.banner(p, msg, .warning);
            const confirm_row = p.spacedRow(30, 0);
            if (try l.dangerGlassButton(c, id("restart.confirm"), l.column(confirm_row, 0, 2, 8), s.tr(.restart_now), null, true)) {
                try f.emit(.restart_backend_daemon);
                s.confirm_restart = false;
            }
            if (try l.glassButton(c, id("restart.cancel"), l.column(confirm_row, 1, 2, 8), s.tr(.cancel), null, true)) {
                s.confirm_restart = false;
                c.requestFrame();
            }
        }
    }

    const has_updater_status = upd != null and (check_info.@"error".len > 0 or job.@"error".len > 0 or ready_restart or check_info.update_available or m.equal(check_info.status, "up_to_date"));
    const has_progress = downloading or downloaded or ready_restart or job.total_bytes > 0;
    const has_update_actions = check_info.update_available or downloading or downloaded or ready_restart;
    if (check_info.checked_at.len > 0 or has_updater_status or has_progress or !inline_actions or has_update_actions) {
        _ = p.spacedRow(10, 0);
    }
    if (check_info.checked_at.len > 0) try detailPair(p, s.local("Last checked", "上次检查"), try formatIsoShort(f, check_info.checked_at));

    // Live Updater status banner
    if (upd != null) {
        if (check_info.@"error".len > 0) {
            try l.banner(p, check_info.@"error", .danger);
        } else if (job.@"error".len > 0) {
            try l.banner(p, job.@"error", .danger);
        } else if (ready_restart) {
            try l.banner(p, try f.fmt("{s} {s}", .{ m.fallback(job.target_version, ""), s.local("installed — restart Kephal to apply.", "已安装，重启即可切换至新版本。") }), .success);
        } else if (check_info.update_available) {
            const ver = if (check_info.latest) |rel| m.fallback(rel.version, rel.tag_name) else "";
            try l.banner(p, try f.fmt("{s} v{s}", .{ s.local("New update available:", "发现新版本:"), std.mem.trimStart(u8, ver, "vV") }), .accent);
        } else if (m.equal(check_info.status, "up_to_date")) {
            try l.banner(p, s.local("You are on the latest version.", "当前已是最新版本。"), .success);
        }
    }

    // Download progress bar + MB + SHA-256 verified badge
    if (has_progress) {
        const prog_r = p.row(44);
        if (!prog_r.intersect(p.view).isEmpty()) {
            const frac: f32 = if (job.total_bytes > 0)
                @floatCast(std.math.clamp(@as(f64, @floatFromInt(job.downloaded_bytes)) / @as(f64, @floatFromInt(job.total_bytes)), 0, 1))
            else
                @floatCast(std.math.clamp(job.progress, 0, 1));
            const pct: u8 = @intFromFloat(@round(frac * 100));
            const summary = if (job.total_bytes > 0)
                try f.fmt("{s} / {s} ({d}%)", .{ try formatMB(f, job.downloaded_bytes), try formatMB(f, job.total_bytes), pct })
            else
                try f.fmt("{s} ({d}%)", .{ m.fallback(job.message, job.status), pct });
            try c.label(rect(prog_r.x, prog_r.y, prog_r.w - 130, 20), summary, 12, c.palette.text, false);
            if (job.sha256_verified) {
                try w.badge(c, rect(prog_r.right() - 122, prog_r.y, 122, 20), s.local("SHA-256 verified", "SHA-256 已校验"), .success);
            }
            try w.progressBar(c, rect(prog_r.x, prog_r.y + 26, prog_r.w, 6), frac, if (ready_restart) .success else .accent);
        }
    }

    // Narrow fallback: stack Updater + Daemon action buttons cleanly below hero
    if (!inline_actions) {
        const stacked = p.body.w < restart_width + 8 + check_width;
        const actions = p.spacedRow(30, if (stacked or has_update_actions) @as(f32, 8) else 0);
        if (try l.settingsGlassButton(c, id("about.check"), if (stacked) actions else actions.inset(.{ .right = restart_width + 8 }), check_lbl, .refresh, !downloading)) try f.emit(.check_updates);
        try restartControls(p, if (stacked) p.spacedRow(30, if (has_update_actions) @as(f32, 8) else 0) else actions, active_runs, active_terms, active_jobs);
    }

    // Download / Cancel / Open / Reveal / Restart & Install row
    if (has_update_actions) {
        const up_r = p.spacedRow(30, 0);
        if (!up_r.intersect(p.view).isEmpty()) {
            var x = up_r.x;
            if (downloading) {
                const lbl = s.local("Cancel download", "取消下载");
                const bw = @min(up_r.w, try l.buttonWidth(c, lbl, .x));
                if (try l.dangerGlassButton(c, id("about.cancel"), rect(x, up_r.y, bw, 28), lbl, .x, true)) try f.emit(.updater_cancel);
                x += bw + 8;
            } else if (check_info.update_available and !ready_restart) {
                const target_ver = if (check_info.latest) |rel| m.fallback(rel.version, rel.tag_name) else "";
                const lbl = s.local("Download update", "下载更新");
                const bw = @min(up_r.w, try l.buttonWidth(c, lbl, .download));
                if (try l.glassButton(c, id("about.download"), rect(x, up_r.y, bw, 28), lbl, .download, true)) try f.emit(.{ .updater_download = target_ver });
                x += bw + 8;
            }
            if (downloaded) {
                const open_lbl = s.local("Open installer", "打开安装包");
                const ow = @min(up_r.right() - x, try l.buttonWidth(c, open_lbl, .external_link));
                if (ow > 36 and try l.glassButton(c, id("about.open"), rect(x, up_r.y, ow, 28), open_lbl, .external_link, true)) try f.emit(.{ .updater_open_downloaded = .{ .reveal = false } });
                x += ow + 8;
                const rev_lbl = s.local("Reveal", "在文件夹中显示");
                const rw = @min(up_r.right() - x, try l.buttonWidth(c, rev_lbl, .folder_open));
                if (rw > 36 and try l.glassButton(c, id("about.reveal"), rect(x, up_r.y, rw, 28), rev_lbl, .folder_open, true)) try f.emit(.{ .updater_open_downloaded = .{ .reveal = true } });
                x += rw + 8;
            }
            if (ready_restart) {
                const ri_lbl = if (s.data.restarting) s.tr(.restarting) else s.local("Restart & install", "重启并安装");
                const riw = @min(up_r.right() - x, try l.buttonWidth(c, ri_lbl, .rotate_cw));
                if (riw > 40 and try l.accentButtonState(c, id("about.restart_install"), rect(x, up_r.y, riw, 28), ri_lbl, .rotate_cw, !s.data.restarting, s.data.restarting)) {
                    try f.emit(.restart_backend_daemon);
                }
            }
        }
    }
    _ = p.spacedRow(12, 0);

    // Release notes Markdown viewer
    if (check_info.latest) |rel| if (rel.body.len > 0) {
        const title = try f.fmt("{s} · {s}", .{ s.local("Release notes", "更新日志"), m.fallback(rel.name, m.fallback(rel.tag_name, rel.version)) });
        try p.section(title);
        if (rel.published_at.len > 0) {
            try detailPair(p, s.local("Published", "发布时间"), try formatIsoShort(f, rel.published_at));
        } else {
            _ = p.spacedRow(12, 0);
        }
        try @import("release_notes.zig").paint(p, rel.body);
        _ = p.spacedRow(4, 0);
    };

    // Update preferences (including merged Release source row)
    try p.section(s.local("Update preferences", "更新偏好"));
    var ucfg = s.data.settings.updater;
    const is_dev_build = std.ascii.findIgnoreCase(version, "dev") != null;
    const auto_row = try p.flatRow(s.local("Check for updates on startup", "启动时自动检查更新"), s.local("Automatically query GitHub Releases in the background.", "在后台自动检查 GitHub Releases 更新。"), 44, 24, true);
    if (try p.toggleAt(id("updater.auto_check"), auto_row, !ucfg.disable_auto_check)) |v| {
        ucfg.disable_auto_check = !v;
        s.data.settings.updater = ucfg;
        try f.emit(.{ .set_updater_config = ucfg });
    }
    const pre_desc = if (is_dev_build)
        s.local("Locked on development builds.", "开发构建中默认锁定。")
    else
        s.local("Receive beta and release candidate builds.", "接收测试版与候选发布版本。");
    const pre_row = try p.flatRow(s.local("Include pre-releases", "包含预发布版本"), pre_desc, 44, 24, check_info.releases_url.len > 0);
    if (!is_dev_build) {
        if (try p.toggleAt(id("updater.prerelease"), pre_row, ucfg.include_prerelease)) |v| {
            ucfg.include_prerelease = v;
            s.data.settings.updater = ucfg;
            try f.emit(.{ .set_updater_config = ucfg });
        }
    } else if (!pre_row.intersect(p.view).isEmpty()) {
        try w.badge(c, rect(pre_row.right() - 44, pre_row.y + 2, 44, 20), "DEV", .neutral);
    }

    if (check_info.releases_url.len > 0) {
        const source = m.fallback(check_info.repo, check_info.releases_url);
        const copy_lbl = s.local("Copy", "复制");
        const open_lbl = s.local("Release page", "发布页面");
        const open_w = try l.buttonWidth(c, open_lbl, .external_link);
        const copy_w = try l.buttonWidth(c, copy_lbl, .copy);
        const buttons_w = copy_w + 8 + open_w;
        const r = try p.flatRow(s.local("Release source", "发布来源"), source, buttons_w, 28, false);
        if (!r.intersect(p.view).isEmpty()) {
            if (try l.glassButton(c, id("about.source.copy"), rect(r.x, r.y, copy_w, 28), copy_lbl, .copy, true)) try l.copyText(f, source);
            if (try l.glassButton(c, id("about.source.open"), rect(r.right() - open_w, r.y, open_w, 28), open_lbl, .external_link, true)) try f.emit(.{ .open_url = check_info.releases_url });
        }
    }
}
