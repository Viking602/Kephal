const std = @import("std");
const ui = @import("ui");
const w = ui.widgets;
const m = @import("mod.zig");
const l = @import("controls.zig");
const usage_tab = @import("usage_tab.zig");
const Pane = l.Pane;
const rect = w.rect;
const id = m.id;
pub const presets = [_]m.Theme{ .spring_missive, .nebula, .graphite };
pub const theme_names = [_]m.Str{ "spring-missive", "nebula-glass", "graphite" };
pub const runtime_ids = [_]m.Str{ "codex", "agy", "claude", "dim", "pi" };
pub const runtime_names = [_]m.Str{ "Codex", "AGY", "Claude Code", "DimAgent", "pi" };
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
    const motion = try p.flatRow(
        s.local("Reduce motion", "减少动效"),
        s.local("Disable shimmer, animated status icons, and spring animations (follows system Reduce Motion).", "关闭流光、动态状态图标与面板弹性动画（跟随系统「减少动态效果」）。"),
        44,
        24,
        true,
    );
    if (try p.toggleAt(id("reduce.motion"), motion, pref.ReduceMotion)) |v| {
        pref.ReduceMotion = v;
        c.scheduler.reduce_motion = v;
        try f.emit(.{ .set_reduce_motion = v });
    }
    const rt_row = try p.flatRow(
        s.local("Reduce transparency", "降低透明度"),
        s.local("Use solid surfaces instead of translucent glass layers.", "使用纯实心表面替代半透明毛玻璃材质。"),
        44,
        24,
        false,
    );
    if (try p.toggleAt(id("reduce.transparency"), rt_row, s.reduceTransparency())) |v| {
        s.reduce_transparency_override = v;
        try f.emit(.{ .set_reduce_transparency = v });
    }

    try p.section(s.local("Wallpaper", "壁纸"));
    try previews.wallpaperSection(p);

    try p.section(s.local("Typography", "字体与排版"));
    try previews.fontPickerRow(
        p,
        id("ui.font"),
        s.tr(.ui_font),
        s.local("Used for chat messages, headings, and interface controls. Defaults to the system font.", "用于聊天正文、标题与界面控件；默认跟随系统字体。"),
        false,
        true,
    );
    try previews.fontPickerRow(
        p,
        id("code.font"),
        s.tr(.code_font),
        s.local("Used for code blocks, inline code, terminal, editor, and file paths. Defaults to system monospace.", "用于代码块、行内代码、终端、编辑器与文件路径；默认使用系统等宽字体。"),
        true,
        true,
    );
    const chat_sizes = [_]u8{ 13, 14, 15, 16 };
    const chat_labels = [_]m.Str{ "13px", "14px", "15px", "16px" };
    const cur_sz = pref.chatFontSize();
    const sz_idx: usize = for (chat_sizes, 0..) |sz, i| {
        if (cur_sz == sz) break i;
    } else if (cur_sz < 13) 0 else if (cur_sz > 16) 3 else 1;
    const size_r = try p.flatRow(
        s.local("Message font size", "正文字号"),
        s.local("Adjust reading size for chat messages and composer (default 14px).", "调整对话正文与输入框的阅读字号（默认 14px）。"),
        204,
        30,
        true,
    );
    if (try p.segmentAt(id("chat.size"), size_r, &chat_labels, sz_idx)) |i| {
        pref.ChatFontSize = chat_sizes[i];
        try f.emit(.{ .set_chat_font_size = chat_sizes[i] });
    }
    try previews.typographyPreview(p);

    try p.section(s.local("Workspace defaults", "工作区默认设置"));
    const diff = try p.flatRow(s.local("Diff view layout", "差异视图布局"), s.local("Choose inline or side-by-side diffs.", "选择行内显示或并排对照差异。"), 196, 30, false);
    if (try p.segmentAt(id("diff.split"), diff, &.{ s.local("Unified view", "统一视图"), s.local("Split view", "分栏视图") }, @intFromBool(pref.DiffSplit))) |i| {
        pref.DiffSplit = i == 1;
        try f.emit(.{ .set_diff_split = pref.DiffSplit });
    }
    try titleGeneration(p);
    try notifications(p);
}

fn titleGeneration(p: *Pane) !void {
    const f = p.f;
    const s = f.s;
    const cfg = &s.data.settings.title_generator;
    try p.section(s.local("Session title generation", "会话标题生成"));
    const enabled = try p.flatRow(s.local("Auto-generate session titles", "自动生成会话标题"), s.local("Summarize the first message into a short title.", "根据首条消息生成简洁的会话标题。"), 44, 24, true);
    if (try p.toggleAt(id("title.enabled"), enabled, !cfg.disabled)) |v| {
        cfg.disabled = !v;
        try f.emit(.{ .set_title_generator = cfg.* });
    }
    const area = try p.flatRow(s.local("Title generation model", "标题生成模型"), "", 200, 30, false);
    if (area.intersect(p.view).isEmpty()) return;
    var labels: std.ArrayList(m.Str) = .empty;
    var models: std.ArrayList(m.ModelChoice) = .empty;
    try labels.append(f.c.temp(), s.local("Auto (fast model)", "自动（快速模型）"));
    try models.append(f.c.temp(), .{ .provider = "", .model = "" });
    var selected: usize = 0;
    for (s.data.runtimes) |rt| {
        const rid = m.protocol.canonicalRuntimeId(m.fallback(rt.ID, rt.Name));
        for (rt.Models orelse &.{}) |model| {
            if (m.equal(cfg.runtime, rid) and m.equal(cfg.model, model.id)) selected = labels.items.len;
            try labels.append(f.c.temp(), try f.fmt("{s} · {s}", .{ m.fallback(rt.Name, rid), m.fallback(model.name, model.id) }));
            try models.append(f.c.temp(), .{ .provider = rid, .model = model.id });
        }
    }
    if (selected == 0 and (cfg.runtime.len > 0 or cfg.model.len > 0)) {
        selected = labels.items.len;
        try labels.append(f.c.temp(), m.fallback(cfg.model, cfg.runtime));
        try models.append(f.c.temp(), .{ .provider = cfg.runtime, .model = cfg.model });
    }
    if (try l.choice(f, id("title.model"), area, labels.items, selected)) |i| {
        cfg.runtime = models.items[i].provider;
        cfg.model = models.items[i].model;
        try f.emit(.{ .set_title_generator = cfg.* });
    }
}

fn notifications(p: *Pane) !void {
    const f = p.f;
    const s = f.s;
    const cfg = &s.data.notifications;
    try p.section(s.local("Desktop notifications", "桌面通知"));
    const row = try p.flatRow(s.local("Enable desktop notifications", "启用桌面通知"), s.local("Receive task updates while working elsewhere.", "在后台或其他会话中接收任务通知。"), if (cfg.disable_all) 44 else 188, 28, !cfg.disable_all);
    if (!cfg.disable_all and try l.settingsGlassButton(f.c, id("notify.test"), row.inset(.{ .right = 56 }), s.local("Send test", "发送测试"), null, true)) try f.emit(.test_notification);
    if (try p.toggleAt(id("notify.enabled"), row, !cfg.disable_all)) |v| {
        cfg.disable_all = !v;
        try f.emit(.{ .set_notifications = cfg.* });
    }
    if (cfg.disable_all) return;
    const labels = [_]m.Str{ s.local("Task completed", "任务完成"), s.local("Waiting for input", "等待输入"), s.local("Errors and failures", "错误与失败"), s.local("Notification sound", "通知声音") };
    for (labels, [_]*bool{ &cfg.disable_completed, &cfg.disable_waiting_input, &cfg.disable_error, &cfg.mute_sound }, 0..) |label, disabled, i| {
        if (try p.toggleAt(w.childId(id("notifications"), i), try p.flatRow(label, "", 44, 24, i + 1 < labels.len), !disabled.*)) |v| {
            disabled.* = !v;
            try f.emit(.{ .set_notifications = cfg.* });
        }
    }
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

fn agentDisplayName(ridx: usize) m.Str {
    const names = [_]m.Str{ "Codex", "AGY", "Claude Code", "DimAgent", "Pi" };
    return names[ridx];
}

// Visual order on the Agent Providers tab: Codex | Claude Code | AGY | Pi | DimAgent
// while preserving `runtime_ids` indices for widget IDs (`agents[0]=codex`, `agents[1]=agy`, ...).
const agent_display_order = [_]usize{ 0, 2, 1, 4, 3 };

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
};

fn measureIconChoices(c: *w.UiContext, items: []const IconChoice) !f32 {
    var total: f32 = 6;
    for (items) |item| {
        const m_sz = try c.text.measure(item.label, .{ .px = 12 * c.scale, .weight = .medium }, 0);
        const icon_w: f32 = if (item.icon != null) 16 else 0;
        total += @ceil(m_sz.width / c.scale) + icon_w + 18;
    }
    return total;
}

fn iconSegmentedControl(p: *Pane, key: u64, r: w.Rect, items: []const IconChoice, active: usize) !?usize {
    if (items.len == 0 or r.intersect(p.view).isEmpty()) return null;
    const c = p.f.c;
    const pal = c.palette;
    const inner = r.inset(.all(3));
    const tiles = try c.temp().alloc(w.Rect, items.len);
    var natural: f32 = 0;
    for (items, tiles) |item, *tile| {
        const m_sz = try c.text.measure(item.label, .{ .px = 12 * c.scale, .weight = .medium }, 0);
        const icon_w: f32 = if (item.icon != null) 16 else 0;
        tile.* = inner;
        tile.w = @ceil(m_sz.width / c.scale) + icon_w + 18;
        natural += tile.w;
    }
    const extra = @max(0, inner.w - natural) / l.num(items.len);
    const shrink = @min(1, inner.w / @max(1, natural));
    var x = inner.x;
    for (tiles) |*tile| {
        tile.x = x;
        tile.w = tile.w * shrink + extra;
        x = tile.right();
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

    const t = std.math.clamp(try c.spring(key, @floatFromInt(next)), 0, l.num(items.len - 1));
    const first: usize = @intFromFloat(t);
    const from = tiles[first];
    const to = tiles[@min(first + 1, tiles.len - 1)];
    const frac = t - l.num(first);
    const pill = rect(std.math.lerp(from.x, to.x, frac), inner.y, std.math.lerp(from.w, to.w, frac), inner.h);

    const track_bg = ui.theme.withAlpha(pal.text_subtle, if (pal.dark) 0.14 else 0.08);
    try c.border(r, r.h / 2, track_bg, pal.border_subtle, 1 / c.scale);

    var sh = c.pixels(pill);
    sh[1] += 1 * c.scale;
    try c.scene.shadow(sh, (inner.h / 2) * c.scale, ui.theme.withAlpha(ui.theme.hex(0x0f172a), if (pal.dark) 0.28 else 0.08), 2 * c.scale, c.pixels(pill), false);
    const pill_bg = if (pal.dark) pal.surface_raised else ui.theme.hex(0xffffff);
    try c.border(pill, inner.h / 2, pill_bg, pal.border_subtle, 1 / c.scale);

    for (items, tiles, 0..) |item, tile, i| {
        const seg_id = w.childId(key, i);
        const sel = i == next;
        if (!sel and c.hovered == seg_id) try c.box(tile, tile.h / 2, pal.surface_hover);
        if (c.layout.focused == seg_id and c.focus_visible) try c.border(tile, tile.h / 2, @splat(0), pal.focus, 1 / c.scale);
        const text_ink = if (sel) pal.text else pal.text_muted;
        const icon_ink = item.icon_color orelse (if (sel) pal.text else pal.icon_muted);
        if (item.icon) |ic| {
            const m_sz = try c.text.measure(item.label, .{ .px = 12 * c.scale, .weight = .medium }, 0);
            const lbl_w = @min(@max(0, tile.w - 22), @ceil(m_sz.width / c.scale));
            const content_w = 12 + 4 + lbl_w;
            const cx = tile.x + @max(4, (tile.w - content_w) / 2);
            try c.icon(ic, rect(cx, tile.y + (tile.h - 12) / 2, 12, 12), icon_ink);
            try c.labelWeight(rect(cx + 16, tile.y, @max(0, tile.right() - (cx + 16) - 3), tile.h), item.label, 12, .medium, text_ink, false);
        } else {
            try c.labelWeight(tile.inset(.symmetric(6, 0)), item.label, 12, .medium, text_ink, true);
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

    const head = try p.flatRow(s.local("Interactive OAuth", "交互式 OAuth 登录"), m.fallback(job.message, s.local("Follow the browser login prompt or paste callback below.", "请在浏览器中完成授权，或在下方粘贴回调码。")), if (running) 172 else 92, 28, job.auth_url.len > 0 or job.user_code.len > 0 or running);
    if (!head.intersect(p.view).isEmpty()) {
        try w.badge(c, rect(head.x, head.y + 4, 86, 20), state_lbl, tone);
        if (running and try l.settingsGlassButton(c, m.keyed(id("runtime.auth.cancel"), key), head, s.tr(.cancel), .x, true)) {
            try f.emit(.{ .runtime_auth_cancel = key });
        }
    }
    if (job.auth_url.len > 0) {
        const url_row = try p.flatRow(s.local("Authorization URL", "授权链接"), job.auth_url, 174, 28, job.user_code.len > 0 or running);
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
    if (job.user_code.len > 0) {
        const code_row = try p.flatRow(s.local("Device code", "设备验证码"), s.local("Enter this one-time code in the browser.", "在浏览器页面中输入此一次性验证码。"), 186, 28, running);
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
            });
            const trimmed = std.mem.trim(u8, draft.text(), " \t\r\n");
            const clicked = try l.glassButton(c, m.keyed(id("runtime.auth.submit"), key), rect(r.right() - btn_w, r.y + 2, btn_w, 28), s.local("Submit", "提交"), .arrow_right, trimmed.len > 0);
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

    const ver_desc = if (running)
        s.local("Installing or upgrading CLI…", "正在安装或升级 CLI…")
    else if (rt.UpdateAvailable and rt.LatestVersion.len > 0)
        try f.fmt("{s} v{s}", .{ s.local("Update available:", "发现新版本:"), std.mem.trimStart(u8, rt.LatestVersion, "vV") })
    else if (rt.Available)
        s.local("Installed and ready.", "已安装并就绪。")
    else
        s.local("Not installed on this machine.", "本机尚未安装该运行时。");
    const btn_label = if (rt.Available) s.local("Upgrade", "升级") else s.local("Install", "安装");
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
        if (j.message.len > 0) try l.wrapNote(p, j.message, if (m.equal(j.state, "failed")) c.palette.danger else c.palette.text_muted);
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
        try p.section(s.local("Pi Plugin Market", "Pi 插件市场"));
        if (s.data.market.len == 0) {
            const empty_r = try p.flatRow(
                s.local("Discover Pi plugins", "探索 Pi 插件市场"),
                s.local("Search, inspect compatibility, and install community Pi extensions.", "搜索、检查兼容性并安装社区 Pi 扩展插件。"),
                140,
                28,
                false,
            );
            if (!empty_r.intersect(p.view).isEmpty() and try l.settingsGlassButton(c, id("pi.market.open_ext"), empty_r, s.local("Open Extensions", "打开扩展能力"), .puzzle, true)) {
                s.show(.extensions);
                try f.emit(.{ .select_tab = .extensions });
            }
        } else {
            for (s.data.market, 0..) |item, mi| {
                const target = m.fallback(item.source, item.name);
                const btn_lbl = if (item.installed and item.update_available)
                    s.local("Update", "更新")
                else if (item.installed)
                    s.local("Installed", "已安装")
                else
                    s.local("Install", "安装");
                const row = try p.flatRow(item.name, item.description, 108, 28, mi + 1 < s.data.market.len);
                if (!row.intersect(p.view).isEmpty() and try l.settingsGlassButton(c, w.childId(id("pi.market.item"), mi), row, btn_lbl, .download, !item.installed or item.update_available)) {
                    if (item.installed and item.update_available) {
                        try f.emit(.{ .extension_pi_update = target });
                    } else if (!item.installed) {
                        try f.emit(.{ .extension_pi_install = target });
                    }
                }
            }
        }
    }
}

fn agents(p: *Pane) !void {
    const f = p.f;
    const s = f.s;
    const c = f.c;
    const pal = c.palette;

    // ── 1. Top 5-Card Horizontal Runtime Selector ──
    const cols: usize = @intFromFloat(std.math.clamp(@floor((p.body.w + 8) / 136), 1, 5));
    var strip_row: w.Rect = undefined;
    const Card = struct { ridx: usize, tile: w.Rect, input: w.Interaction };
    var cards: [runtime_ids.len]?Card = @splat(null);
    for (agent_display_order, 0..) |ridx, slot| {
        if (slot % cols == 0) strip_row = p.row(52);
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

        const card_id = w.childId(id("agents"), ridx);
        const ht = try c.tweenFade(w.childId(card_id, 777), if (!selected and input.hovered) 1.0 else 0.0, 0.15, .softEase);
        if (selected) {
            try ui.glass.paintLiquidActivePill(c, tile, 12, 1);
            try c.border(tile, 12, @splat(0), ui.theme.withAlpha(pal.accent, 0.28), 1 / c.scale);
        } else {
            try l.glassCard(c, tile);
            if (ht > 0.005) try l.hoverGlassAlpha(c, tile, 12, ht);
        }
        if (input.focused and c.focus_visible) try c.border(tile, 12, @splat(0), pal.focus, 1 / c.scale);

        // Brand rounded square tile (26x26)
        try c.agentTile(key, rect(tile.x + 8, tile.y + 13, 26, 26), selected);

        const detail = tile.inset(.{ .left = 40, .right = 7 });
        // Top-right status indicator: circled up-arrow badge when update available, else status dot
        const show_upd = rt.Available and rt.UpdateAvailable and !job_running;
        const ind_w: f32 = if (show_upd) 19 else 10;
        try c.labelWeight(rect(detail.x, tile.y + 8, @max(20, detail.w - ind_w), 18), name, 12.5, .semibold, pal.text, false);
        if (show_upd) {
            const up_r = rect(tile.right() - 22, tile.y + 9, 15, 15);
            try c.border(up_r, 7.5, pal.accent_surface, ui.theme.withAlpha(pal.accent, 0.30), 1 / c.scale);
            try c.icon(.arrow_up, l.centered(up_r, 9, 9), pal.accent);
        } else {
            const dot_col = if (job_running) pal.accent else if (rt.Available) pal.success else ui.theme.withAlpha(pal.text_subtle, 0.42);
            try c.box(rect(tile.right() - 13, tile.y + 14.5, 6, 6), 3, dot_col);
        }

        // Second line: `{version} · {plan or permission label}` or `未安装`
        const sub_text = if (job_running)
            (if (m.equal(job.?.action, "update")) s.local("Updating…", "更新中…") else s.local("Installing…", "安装中…"))
        else if (!rt.Available)
            s.local("Not installed", "未安装")
        else blk: {
            const card_cfg = if (s.data.settings.runtimes) |map| map.map.get(key) orelse m.protocol.RuntimeConfig{} else m.protocol.RuntimeConfig{};
            const acct = rt.Account orelse m.protocol.AccountInfo{};
            const meta = if ((m.equal(key, "codex") or m.equal(key, "claude") or m.equal(key, "agy")) and acct.plan.len > 0)
                acct.plan
            else
                permModeShortLabel(s, normalizePermModeIndex(card_cfg.mode));
            const ver = shortVersion(rt.Version);
            break :blk if (ver.len > 0) try f.fmt("{s} · {s}", .{ ver, meta }) else meta;
        };
        try c.label(rect(detail.x, tile.y + 28, detail.w, 16), sub_text, 10.5, if (job_running) pal.accent else pal.text_subtle, false);
    }

    // Preserve a clean gap below the 5 runtime cards
    p.y += 4;

    const ridx = s.runtime_index;
    const key = runtime_ids[ridx];
    const display_name = agentDisplayName(ridx);
    const rt = runtime(&s.data, key) orelse m.protocol.RuntimeInfo{};
    const auth_job = findAuthJob(&s.data, key);
    const has_auth_flow = if (auth_job) |j| (j.state.len > 0 or j.auth_url.len > 0 or j.user_code.len > 0 or j.message.len > 0) else false;
    const inst_job = findInstallJob(&s.data, key);
    const inst_running = if (inst_job) |j| m.equal(j.state, "running") else false;
    const account = rt.Account orelse m.protocol.AccountInfo{};
    const logged = account.logged_in;

    // ── 2. Hero Summary Card ──
    const hero_r = p.spacedRow(64, 10);
    if (!hero_r.intersect(p.view).isEmpty()) {
        try l.glassCard(c, hero_r);
        const inner = hero_r.inset(.symmetric(16, 11));
        try c.agentTile(key, rect(inner.x, inner.y, 42, 42), rt.Available);

        // Right-aligned hero action controls (built right-to-left)
        var right_edge = inner.right();
        const btn_y = inner.y + (inner.h - 28) / 2;

        if (rt.Path.len > 0) {
            const copy_r = rect(right_edge - 28, btn_y, 28, 28);
            const copy_in = try c.control(m.keyed(id("runtime.path.copy"), key), copy_r, true);
            if (copy_in.hovered or copy_in.pressed) {
                try c.border(copy_r, 8, if (copy_in.pressed) pal.surface_pressed else pal.surface_hover, pal.border_subtle, 1 / c.scale);
            }
            if (copy_in.focused and c.focus_visible) try c.border(copy_r, 8, @splat(0), pal.focus, 1 / c.scale);
            try c.icon(.copy, l.centered(copy_r, 14, 14), if (copy_in.hovered) pal.accent else pal.icon_muted);
            if (copy_in.clicked) try l.copyText(f, rt.Path);
            right_edge = copy_r.x - 8;
        }

        if (!rt.Available and !inst_running) {
            const inst_lbl = s.local("Install", "安装");
            const inst_w = @min(96, try l.buttonWidth(c, inst_lbl, .download));
            const inst_r = rect(right_edge - inst_w, btn_y, inst_w, 28);
            if (try l.accentButton(c, id("runtime.install"), inst_r, inst_lbl, .download, true)) {
                try f.emit(.{ .runtime_install = key });
            }
            right_edge = inst_r.x - 8;
        } else if (rt.Available and rt.UpdateAvailable and rt.LatestVersion.len > 0 and !inst_running) {
            const upd_lbl = try f.fmt("{s} v{s}", .{ s.local("Update to", "更新至"), std.mem.trimStart(u8, rt.LatestVersion, "vV") });
            const upd_w = @min(160, try l.buttonWidth(c, upd_lbl, .arrow_up_circle));
            const upd_r = rect(right_edge - upd_w, btn_y, upd_w, 28);
            if (try l.accentButton(c, m.keyed(id("runtime.upgrade"), key), upd_r, upd_lbl, .arrow_up_circle, true)) {
                try f.emit(.{ .runtime_install_method = .{ .runtime = key, .method = "", .upgrade = true } });
            }
            right_edge = upd_r.x - 8;
        }

        const show_auth = rt.Available and (!m.equal(key, "pi") or rt.Account != null);
        if (show_auth) {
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

        const name_m = try c.text.measure(display_name, .{ .px = 16 * c.scale, .weight = .semibold }, 0);
        const name_w = @min(max_x - cx, @ceil(name_m.width / c.scale) + 2);
        try c.labelWeight(rect(cx, inner.y, name_w, 22), display_name, 16, .semibold, pal.text, false);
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

        const state_str = if (rt.Available) s.local("Ready", "已就绪") else s.local("Not installed", "未安装");
        const st_m = try c.text.measure(state_str, .{ .px = 11 * c.scale, .weight = .semibold }, 0);
        const st_w = @min(@max(0, max_x - cx), @ceil(st_m.width / c.scale) + 14);
        if (st_w >= 26) {
            const st_r = rect(cx, inner.y + 2, st_w, 18);
            const st_bg = if (rt.Available) pal.success_surface else pal.surface;
            const st_fg = if (rt.Available) pal.success else pal.text_subtle;
            try c.box(st_r, 9, st_bg);
            try c.labelWeight(st_r, state_str, 11, .semibold, st_fg, true);
            cx += st_w + 8;
        }

        if (rt.Available and !rt.UpdateAvailable and !inst_running and (rt.LatestVersion.len > 0 or ver.len > 0) and cx + 60 < max_x) {
            try c.icon(.check, rect(cx, inner.y + 5.5, 11, 11), pal.text_subtle);
            cx += 14;
            const utd_str = s.local("Up to date", "已是最新");
            const utd_m = try c.text.measure(utd_str, .{ .px = 11.5 * c.scale }, 0);
            const utd_w = @min(max_x - cx, @ceil(utd_m.width / c.scale) + 4);
            try c.label(rect(cx, inner.y + 2, utd_w, 18), utd_str, 11.5, pal.text_subtle, false);
        }

        // Line 2: Monospace binary path (plus account email/plan subtly if available and path empty)
        const path_text = if (rt.Path.len > 0)
            rt.Path
        else
            s.local("Not detected on PATH — install or pick an executable below.", "未在 PATH 中检测到 — 可直接安装或在下方指定可执行文件路径。");
        try c.labelStyled(rect(tx, inner.y + 25, max_x - tx, 18), path_text, .{ .px = 12, .mono = true, .color = pal.text_subtle });
    }

    // Interactive OAuth Flow Card (when running/present)
    if (has_auth_flow) {
        try p.beginSection();
        try authFlowCard(p, key, auth_job.?);
        try p.endSection();
    }

    // Active Install/Upgrade Job or Multi-method Installer Card
    try installUpgradeCard(p, key, ridx, rt);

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

    // Row 2: Default model dropdown
    const models = rt.Models orelse &.{};
    const ids = try c.temp().alloc(m.Str, models.len + 2);
    const names = try c.temp().alloc(m.Str, ids.len);
    var default_model: ?m.protocol.ModelInfo = if (models.len > 0) models[0] else null;
    var active_model: ?m.protocol.ModelInfo = if (cfg.model.len == 0 and models.len > 0) models[0] else null;
    for (models, 1..) |model, i| {
        ids[i] = model.id;
        names[i] = m.fallback(model.name, model.id);
        if (model.is_default) default_model = model;
        if (m.equal(model.id, cfg.model) or (cfg.model.len == 0 and model.is_default)) active_model = model;
    }
    ids[0] = "";
    names[0] = if (default_model) |dm|
        try f.fmt("{s} ({s})", .{ s.local("CLI default", "CLI 默认模型"), m.fallback(dm.name, dm.id) })
    else
        s.local("CLI default", "CLI 默认模型");
    var model_count = models.len + 1;
    var model_index = l.selected(ids[0..model_count], cfg.model);
    if (model_index == 0 and cfg.model.len > 0) {
        model_index = model_count;
        ids[model_count] = cfg.model;
        names[model_count] = cfg.model;
        model_count += 1;
    }
    const model_field = try p.flatRow(
        s.local("Default model", "默认模型"),
        s.local("Used when a new session leaves the model blank; leave empty to use CLI default.", "新建会话未指定模型时默认使用此值，留空则沿用 CLI 默认配置。"),
        244,
        30,
        true,
    );
    if (try l.choiceWithIcons(f, m.keyed(id("runtime.model"), key), model_field, names[0..model_count], model_index, .{ .models = .{ .runtime = key, .ids = ids[0..model_count] } })) |i| {
        try f.emit(.{ .runtime_set_default = .{ .runtime = key, .model = ids[i], .effort = "" } });
    }

    // Row 3: Speed tier (3-segment icon pill for speed-capable runtimes)
    const advertised_tiers = if (active_model) |model| model.service_tiers orelse &.{} else &.{};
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
                try tier_ids.append(c.temp(), opt.tier);
                try tier_descs.append(c.temp(), m.fallback(opt.description, s.local("Default speed", "默认速度")));
                try tier_choices.append(c.temp(), .{ .label = m.fallback(opt.name, opt.tier), .icon = ic, .icon_color = ic_col });
            }
        } else {
            try tier_ids.append(c.temp(), "default");
            try tier_descs.append(c.temp(), s.local("Default speed", "默认速度"));
            try tier_choices.append(c.temp(), .{ .label = s.local("Standard", "标准"), .icon = .gauge });

            try tier_ids.append(c.temp(), "fast");
            try tier_descs.append(c.temp(), s.local("Faster priority response speed.", "优先加速响应速度。"));
            try tier_choices.append(c.temp(), .{ .label = s.local("Fast", "快速"), .icon = .zap, .icon_color = pal.accent });

            try tier_ids.append(c.temp(), "ultrafast");
            try tier_descs.append(c.temp(), s.local("Ultra-fast low-latency inference.", "超快低延迟推理模式。"));
            try tier_choices.append(c.temp(), .{ .label = s.local("Ultrafast", "超快"), .icon = .rocket, .icon_color = ultra_purple });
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

    // Row 4: Thinking level segmented control (5 pills by default; full advertised ladder for AGY)
    const track = m.keyed(id("runtime.effort"), key);
    const draft = try s.editor(m.keyed(track, cfg.model), cfg.effort, false);
    const advertised = if (active_model) |model| model.efforts orelse &.{} else &.{};
    const fallback_levels = [_]m.Str{ "low", "medium", "high", "xhigh", cfg.effort };
    const efforts = if (advertised.len == 0) &fallback_levels else advertised;
    if (try @import("thinking_level.zig").control(p, track, efforts, draft.text())) |value| {
        try draft.setText(value);
        try f.emit(.{ .runtime_set_default = .{ .runtime = key, .model = cfg.model, .effort = draft.text() } });
    }

    // Optional AGY Orchestrator planner/executor rows inside Default configuration card
    const orch_opts = if (active_model) |model| model.orchestrator else null;
    if (m.equal(key, "agy") and (orch_opts != null or cfg.orchestrator != null)) {
        var orch = cfg.orchestrator orelse m.protocol.OrchestratorConfig{};
        const planners = if (orch_opts) |o| o.planners orelse &.{} else &.{};
        const executors = if (orch_opts) |o| o.executors orelse &.{} else &.{};
        if (planners.len > 0) {
            const p_opts = try c.temp().alloc(m.Str, planners.len + 1);
            p_opts[0] = s.local("Default", "默认");
            @memcpy(p_opts[1..], planners);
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
            @memcpy(e_opts[1..], executors);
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
    const exe_key = m.keyed(id("runtime.exe"), key);
    const exe_ed = try s.editor(exe_key, cfg.executable, false);
    const exe_placeholder = if (rt.Path.len > 0)
        try f.fmt("{s}: {s}", .{ s.local("Auto-detected", "已自动检测"), rt.Path })
    else
        try f.fmt("{s} ({s})", .{ s.local("Auto-detect from PATH", "从 PATH 自动检测"), key });
    const exe_area = try p.flatRow(s.local("Executable path", "可执行文件路径"), "", @min(380, p.body.w * 0.62), 30, true);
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
        if (try l.glassButton(c, m.keyed(id("runtime.browse"), key), rect(browse_x, exe_area.y + 1, bw_browse, 28), browse_lbl, .folder_open, true)) {
            try f.emit(.{ .runtime_browse_executable = key });
        }
        if (has_exe) {
            const clr_r = rect(exe_area.right() - 28, exe_area.y + 1, 28, 28);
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
        @min(264, p.body.w * 0.48),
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
            if ((try w.iconButton(c, w.childId(m.keyed(id("runtime.env.rm"), key), ei), rect(er.right() - del_w, er.y + 1, del_w, 28), .trash, .{})).clicked) {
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

    // ── 6. Bottom Footer Action Bar ──
    try p.endSection();
    const div_r = p.spacedRow(1 / c.scale, 12);
    if (!div_r.intersect(p.view).isEmpty()) try w.divider(c, div_r, false);

    const save_lbl = s.local("Save & apply", "保存并应用");
    const reset_lbl = s.local("Reset defaults", "恢复默认");
    const def_lbl = s.local("Set default", "设为默认");
    const save_w = try l.buttonWidth(c, save_lbl, .save);
    const reset_w = try l.buttonWidth(c, reset_lbl, .rotate_ccw);
    const def_w = try l.buttonWidth(c, def_lbl, .star);
    const btns_w = def_w + 8 + reset_w + 8 + save_w;
    const footer_note = s.local("Changes apply immediately to new turns after saving.", "保存后立即对新轮次生效。");
    const stacked_footer = p.body.w < btns_w + 180;
    const foot = p.spacedRow(if (stacked_footer) 58 else 32, 4);
    if (!foot.intersect(p.view).isEmpty()) {
        const note_r = if (stacked_footer)
            rect(foot.x, foot.y, foot.w, 20)
        else
            rect(foot.x, foot.y, @max(40, foot.w - btns_w - 12), foot.h);
        try c.label(note_r, footer_note, 12, pal.text_subtle, false);

        const by = if (stacked_footer) foot.y + 26 else foot.y + 1;
        const clamped_save_w = @min(foot.w, save_w);
        const save_r = rect(foot.right() - clamped_save_w, by, clamped_save_w, 30);
        const reset_r = rect(@max(foot.x, save_r.x - 8 - reset_w), by, @min(reset_w, @max(0, save_r.x - 8 - foot.x)), 30);
        const def_avail = @max(0, reset_r.x - 8 - foot.x);
        const def_r = rect(@max(foot.x, reset_r.x - 8 - def_w), by, @min(def_w, def_avail), 30);

        if (def_r.w >= 40 and try l.glassButton(c, id("runtime.default"), def_r, def_lbl, .star, true)) {
            try f.emit(.{ .runtime_set_default = .{ .runtime = key, .model = cfg.model, .effort = draft.text(), .make_default = true } });
        }
        if (reset_r.w >= 40 and try l.glassButton(c, m.keyed(id("runtime.reset"), key), reset_r, reset_lbl, .rotate_ccw, true)) {
            try exe_ed.setText("");
            try args_ed.setText("");
            try draft.setText("");
            for (0..s.runtime_env_rows[ridx]) |ei| {
                try (try s.editor(w.childId(m.keyed(id("runtime.env.k"), key), ei), "", false)).setText("");
                try (try s.editor(w.childId(m.keyed(id("runtime.env.v"), key), ei), "", false)).setText("");
            }
            s.runtime_env_rows[ridx] = 0;
            s.runtime_env_expanded[ridx] = false;
            try f.emit(.{ .runtime_save_config = .{ .runtime = key, .config = .{} } });
        }
        if (try l.accentButton(c, m.keyed(id("runtime.save"), key), save_r, save_lbl, .save, true)) {
            var env_list: std.ArrayList(m.protocol.EnvVar) = .empty;
            if (s.runtime_env_expanded[ridx]) {
                for (0..s.runtime_env_rows[ridx]) |ei| {
                    const k_txt = std.mem.trim(u8, (try s.editor(w.childId(m.keyed(id("runtime.env.k"), key), ei), "", false)).text(), " \t");
                    const v_txt = (try s.editor(w.childId(m.keyed(id("runtime.env.v"), key), ei), "", false)).text();
                    if (k_txt.len > 0) try env_list.append(c.temp(), .{ .key = k_txt, .value = v_txt });
                }
            } else {
                for (saved_env) |ev| try env_list.append(c.temp(), ev);
            }
            cfg.executable = std.mem.trim(u8, exe_ed.text(), " \t");
            cfg.extra_args = std.mem.trim(u8, args_ed.text(), " \t");
            cfg.effort = draft.text();
            cfg.env = env_list.items;
            try f.emit(.{ .runtime_save_config = .{ .runtime = key, .config = cfg } });
        }
    }
}

fn shortcuts(p: *Pane) !void {
    const s = p.f.s;
    const c = p.f.c;
    const rows = [_][4]m.Str{
        .{ "Command palette", "命令面板", "Ctrl", "K" },
        .{ "Settings", "设置", "Ctrl", "," },
        .{ "Toggle sidebar", "切换侧边栏", "Ctrl", "B" },
        .{ "Close dialog", "关闭弹窗", "", "Esc" },
        .{ "New session", "新建会话", "Ctrl", "N" },
        .{ "Send", "发送", "Ctrl", "Enter" },
        .{ "Insert line break", "插入换行", "Shift", "Enter" },
        .{ "Model picker", "选择模型", "Ctrl", "M" },
        .{ "Toggle workspace", "切换工作区", "Ctrl", "J" },
    };
    for (rows, 0..) |entry, i| {
        if (i == 0 or i == 4) try p.section(if (i == 0) s.local("Navigation", "导航") else s.local("Conversation & workspace", "对话与工作区"));
        const r = try p.field(s.local(entry[0], entry[1]));
        for (entry[2..], 0..) |key, k| {
            if (key.len == 0) continue;
            const tile = rect(r.right() - 98 + l.num(k) * 51, r.y + 4, 47, 26);
            try w.keycap(c, tile, key);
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
    const agents_row = try p.flatRow(s.local("Detected agents", "已检测的智能体"), agent_summary, 110, 28, true);
    if (!agents_row.intersect(p.view).isEmpty() and try l.settingsGlassButton(c, id("storage.manage_agents"), agents_row, s.local("Manage", "管理"), .chevron_right, true)) {
        s.show(.agents);
        try f.emit(.{ .select_tab = .agents });
    }
    const dir_display = m.fallback(data.data_dir, m.fallback(data.extensions.data_dir, "—"));
    const dir_has_path = data.data_dir.len > 0 or data.extensions.data_dir.len > 0;
    const dir_row = try p.flatRow(s.tr(.data_directory), dir_display, 180, 28, false);
    if (!dir_row.intersect(p.view).isEmpty()) {
        const half = (dir_row.w - 6) / 2;
        if (try l.glassButton(c, id("storage.copy_dir"), rect(dir_row.x, dir_row.y, half, 28), s.local("Copy", "复制"), .copy, dir_has_path)) {
            try l.copyText(f, m.fallback(data.data_dir, data.extensions.data_dir));
        }
        if (try l.glassButton(c, id("storage.reveal_dir"), rect(dir_row.x + half + 6, dir_row.y, half, 28), s.local("Reveal", "在文件夹中显示"), .folder_open, true)) {
            try f.emit(.reveal_data_dir);
        }
    }

    try p.section(s.local("Backend daemon", "后端服务"));
    const daemon = data.daemon orelse m.protocol.ConnectInfo{};
    const active_runs = @max(@as(i64, @intCast(data.snapshot_active_runs)), daemon.ActiveRuns) +| @max(0, daemon.ActiveDAGRuns);
    const active_terms = @max(0, daemon.ActiveTerminals);
    const active_jobs = @max(0, data.active_jobs);
    const row = p.row(102);
    try c.border(row, 12, c.palette.surface, c.palette.border_subtle, 1);
    const box = row.inset(.all(12));
    try c.label(rect(box.x, box.y, box.w, 24), try f.fmt("PID  {s}     ·     {s}  {s}", .{ if (data.daemon_pid) |pid| try f.fmt("{d}", .{pid}) else "—", s.local("Version", "版本"), m.fallback(daemon.Version, "—") }), 15, c.palette.text, false);
    try c.label(rect(box.x, box.y + 26, box.w, 24), try f.fmt("Build  {s}", .{m.fallback(daemon.BuildID, "—")}), 13, c.palette.text_muted, false);
    try c.label(rect(box.x, box.y + 52, box.w, 24), try f.fmt("{s} {s}  ·  {s} {d}  ·  {s} {d}", .{
        s.local("Active runs", "运行中任务"),
        if (data.daemon != null or active_runs > 0) try f.fmt("{d}", .{active_runs}) else "—",
        s.local("Terminals", "终端"),
        active_terms,
        s.local("Jobs", "后台作业"),
        active_jobs,
    }), 13, c.palette.text_muted, false);
    try restartControls(p, p.row(30), active_runs, active_terms, active_jobs);

    try p.section(s.tr(.storage_used));
    const stats = data.storage orelse m.protocol.StorageStats{};
    const fields = [_]m.Str{ s.local("Database", "数据库"), "WAL", s.local("Archives", "归档"), s.local("Artifacts", "产物"), s.local("Backups", "备份"), s.local("Attachments", "附件"), s.local("Runtime caches", "运行时缓存"), s.local("Total managed", "管理的总空间") };
    var cache: i64 = 0;
    if (stats.runtime_profile_bytes) |map| for (map.map.values()) |bytes| {
        cache += bytes;
    };
    for (fields, [_]i64{ stats.store.db_bytes, stats.store.wal_bytes, stats.store.archives_bytes, stats.store.artifacts_bytes, stats.store.backups_bytes, stats.attachments_bytes, cache, stats.total_managed_bytes }) |label, bytes| try p.pair(label, if (data.storage != null) try f.fmt("{Bi}", .{@as(u64, @intCast(@max(0, bytes)))}) else "—");
    try l.button(f, id("storage.maintain"), p.row(34), s.local("Maintain / Vacuum", "维护并压缩数据库"), .secondary, .storage_maintain);

    // Danger Zone: explicit Stop daemon & quit
    try p.section(s.local("Danger zone", "危险操作"));
    const stop_row = try p.flatRow(s.local("Stop daemon & quit", "停止后端服务并退出"), s.local("Stop all active runs, terminals, and close the background daemon.", "停止所有运行中的任务与终端并彻底关闭后台服务。"), 184, 30, false);
    if (!stop_row.intersect(p.view).isEmpty()) {
        if (try l.dangerGlassButton(c, id("daemon.shutdown"), stop_row, s.local("Stop daemon & quit", "停止服务并退出"), .power, true)) {
            s.confirm_shutdown = true;
            c.requestFrame();
        }
    }
    if (s.confirm_shutdown) {
        try l.banner(p, s.local("This will terminate the background daemon and close Kephal.", "此操作将终止后台守护进程并退出 Kephal。"), .danger);
        const confirm_r = p.row(32);
        if ((try w.button(c, id("shutdown.confirm"), l.column(confirm_r, 0, 2, 8), .{ .label = s.local("Confirm stop & quit", "确认停止并退出"), .variant = .danger })).clicked) {
            s.confirm_shutdown = false;
            try f.emit(.shutdown_daemon_and_quit);
        }
        if ((try w.button(c, id("shutdown.cancel"), l.column(confirm_r, 1, 2, 8), .{ .label = s.tr(.cancel), .variant = .secondary })).clicked) {
            s.confirm_shutdown = false;
            c.requestFrame();
        }
    }
}

fn restartControls(p: *Pane, area: w.Rect, active_runs: i64, active_terms: i64, active_jobs: i64) !void {
    const f = p.f;
    const s = f.s;
    const c = f.c;
    const busy = active_runs > 0 or active_terms > 0 or active_jobs > 0;
    if (try l.settingsGlassButton(c, id("daemon.restart"), area, if (s.data.restarting) s.tr(.restarting) else s.tr(.restart_backend), .refresh, !s.data.restarting)) {
        if (busy) {
            s.confirm_restart = true;
            c.requestFrame();
        } else try f.emit(.restart_backend_daemon);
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
        if ((try w.button(c, id("restart.confirm"), l.column(action, 0, 2, 8), .{ .label = s.tr(.restart_now), .variant = .danger })).clicked) {
            try f.emit(.restart_backend_daemon);
            s.confirm_restart = false;
        }
        if ((try w.button(c, id("restart.cancel"), l.column(action, 1, 2, 8), .{ .label = s.tr(.cancel) })).clicked) {
            s.confirm_restart = false;
            c.requestFrame();
        }
    }
}

fn formatMB(f: *m.Frame, bytes: i64) !m.Str {
    const mb = @as(f64, @floatFromInt(@max(0, bytes))) / (1024.0 * 1024.0);
    return f.fmt("{d:.1} MB", .{mb});
}

fn paintMarkdownNotes(p: *Pane, body: m.Str) !void {
    const f = p.f;
    const c = f.c;
    const s = f.s;
    const pal = c.palette;
    const box = p.row(176);
    if (box.intersect(p.view).isEmpty()) return;
    try c.border(box, 10, pal.surface, pal.border_subtle, 1 / c.scale);
    const inner = box.inset(.all(10));
    var pane = try l.Pane.begin(f, inner, inner.w, id("updater.notes.pane"), &s.updater_notes_scroll);
    defer pane.restore();
    var lines = std.mem.splitScalar(u8, body, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        const trimmed = std.mem.trim(u8, line, " \t");
        if (trimmed.len == 0) {
            pane.y += 6;
            continue;
        }
        var px: f32 = 12;
        var weight: w.FontWeight = .regular;
        var color = pal.text_muted;
        var text = trimmed;
        var indent: f32 = 0;
        if (std.mem.startsWith(u8, trimmed, "### ")) {
            px = 13;
            weight = .semibold;
            color = pal.text;
            text = trimmed[4..];
        } else if (std.mem.startsWith(u8, trimmed, "## ")) {
            px = 14;
            weight = .semibold;
            color = pal.text;
            text = trimmed[3..];
        } else if (std.mem.startsWith(u8, trimmed, "# ")) {
            px = 15;
            weight = .bold;
            color = pal.text;
            text = trimmed[2..];
        } else if (std.mem.startsWith(u8, trimmed, "- ") or std.mem.startsWith(u8, trimmed, "* ")) {
            indent = 12;
            text = try f.fmt("• {s}", .{trimmed[2..]});
        }
        var laid = try c.text.layoutLines(c.temp(), text, .{ .px = px * c.scale, .weight = weight }, @max(1, (pane.body.w - indent) * c.scale), .word, false);
        defer laid.deinit();
        const r = pane.spacedRow(@max(18, laid.metrics.height / c.scale), 3);
        if (!r.intersect(pane.view).isEmpty()) try laid.emitGlyphs(c.scene, (r.x + indent) * c.scale, r.y * c.scale, color);
    }
    try pane.finish();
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

    try p.section(s.local("Application", "应用程序"));
    const hero = p.row(64);
    try c.kephalMark(rect(hero.x, hero.y + 20, 46, 23));
    const body = hero.inset(.{ .left = 60 });
    try c.labelWeight(rect(body.x, body.y + 5, body.w, 26), "Kephal Desktop", 19, .semibold, c.palette.text, false);
    try c.label(rect(body.x, body.y + 33, body.w, 23), s.local("Native Zig desktop · ZUI Vulkan 1.3", "纯 Zig + ZUI Vulkan 1.3 原生桌面端"), 12, c.palette.text_muted, false);
    try p.pair(s.local("Version", "版本"), m.fallback(check_info.current_version, m.fallback(d.Version, "—")));
    if (check_info.channel.len > 0) try p.pair(s.local("Channel", "发布通道"), check_info.channel);
    if (check_info.checked_at.len > 0) try p.pair(s.local("Last checked", "上次检查"), check_info.checked_at);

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
    if (downloading or downloaded or ready_restart or job.total_bytes > 0) {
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
            try w.progressBar(c, rect(prog_r.x, prog_r.y + 26, prog_r.w, 8), frac, if (ready_restart) .success else .accent);
        }
    }

    // Updater + Daemon action buttons
    const check_lbl = s.local("Check for updates", "检查更新");
    const restart_lbl = if (s.data.restarting) s.tr(.restarting) else s.tr(.restart_backend);
    const restart_width = try l.buttonWidth(c, restart_lbl, .refresh);
    const stacked = p.body.w < restart_width + 8 + try l.buttonWidth(c, check_lbl, .refresh);
    const actions = p.row(30);
    if (try l.settingsGlassButton(c, id("about.check"), if (stacked) actions else actions.inset(.{ .right = restart_width + 8 }), check_lbl, .refresh, !downloading)) try f.emit(.check_updates);
    try restartControls(p, if (stacked) p.row(30) else actions, @max(@as(i64, @intCast(s.data.snapshot_active_runs)), d.ActiveRuns) +| @max(0, d.ActiveDAGRuns), @max(0, d.ActiveTerminals), @max(0, s.data.active_jobs));

    // Download / Cancel / Open / Reveal / Restart & Install row
    if (check_info.update_available or downloading or downloaded or ready_restart) {
        const up_r = p.row(30);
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
                const ri_lbl = s.local("Restart & install", "重启并安装");
                const riw = @min(up_r.right() - x, try l.buttonWidth(c, ri_lbl, .rotate_cw));
                if (riw > 40 and (try w.button(c, id("about.restart_install"), rect(x, up_r.y, riw, 28), .{ .label = ri_lbl, .variant = .primary })).clicked) {
                    try f.emit(.restart_backend_daemon);
                }
            }
        }
    }

    // Release notes Markdown viewer
    if (check_info.latest) |rel| if (rel.body.len > 0) {
        const title = try f.fmt("{s} · {s}", .{ s.local("Release notes", "更新日志"), m.fallback(rel.name, m.fallback(rel.tag_name, rel.version)) });
        try p.section(title);
        if (rel.published_at.len > 0) try p.pair(s.local("Published", "发布时间"), rel.published_at);
        try paintMarkdownNotes(p, rel.body);
    };

    // Update preferences
    try p.section(s.local("Update preferences", "更新偏好"));
    var ucfg = s.data.settings.updater;
    const auto_row = try p.flatRow(s.local("Check for updates on startup", "启动时自动检查更新"), s.local("Automatically query GitHub Releases in the background.", "在后台自动检查 GitHub Releases 更新。"), 44, 24, true);
    if (try p.toggleAt(id("updater.auto_check"), auto_row, !ucfg.disable_auto_check)) |v| {
        ucfg.disable_auto_check = !v;
        s.data.settings.updater = ucfg;
        try f.emit(.{ .set_updater_config = ucfg });
    }
    const pre_row = try p.flatRow(s.local("Include pre-releases", "包含预发布版本"), s.local("Receive beta and release candidate builds.", "接收测试版与候选发布版本。"), 44, 24, false);
    if (try p.toggleAt(id("updater.prerelease"), pre_row, ucfg.include_prerelease)) |v| {
        ucfg.include_prerelease = v;
        s.data.settings.updater = ucfg;
        try f.emit(.{ .set_updater_config = ucfg });
    }

    try p.section(s.local("Runtime environment", "运行环境"));
    try p.pair(s.local("Renderer", "渲染器"), "ZUI · Vulkan 1.3");
    try p.pair(s.local("Platform", "平台"), m.fallback(check_info.platform, @tagName(@import("builtin").os.tag) ++ " · " ++ @tagName(@import("builtin").cpu.arch)));
    try p.pair(s.local("Build fingerprint", "构建指纹"), m.fallback(d.BuildID, "—"));
}
