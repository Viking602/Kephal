const std = @import("std");
const ui = @import("ui");
const w = ui.widgets;
const m = @import("mod.zig");
const l = @import("controls.zig");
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
        .usage => try usage(p),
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
    try p.heading(s.local("Appearance mode", "外观模式"), null);
    try previews.modes(p);
    try p.heading(s.local("Theme", "主题"), null);
    try previews.themes(p);
    p.y += 8;
    try p.section(s.local("Interface", "界面"));
    const language = try p.flatRow(s.tr(.language), s.local("Choose the display language.", "选择界面显示语言。"), 170, 30, true);
    if (try p.segmentAt(id("language"), language, &.{ "简体中文", "English" }, @intFromBool(s.language() == .en))) |i| {
        pref.Language = if (i == 1) "en" else "zh-Hans";
        try f.emit(.{ .set_language = s.language() });
    }
    if (try previews.sliderRow(p, id("glass"), s.local("Glass transparency", "液态玻璃通透度"), s.local("Adjust how much of the backdrop shows through glass surfaces.", "调整玻璃表面透出背景的程度。"), .glass, pref.GlassTransparency orelse 60, true)) |v| {
        pref.GlassTransparency = v;
        try f.emit(.{ .set_glass_transparency = v });
    }
    const motion = try p.flatRow(s.tr(.reduce_motion), s.local("Reduce animations and transitions.", "减弱界面动画与过渡效果。"), 44, 24, false);
    if (try p.toggleAt(id("reduce.motion"), motion, pref.ReduceMotion)) |v| {
        pref.ReduceMotion = v;
        c.scheduler.reduce_motion = v;
        try f.emit(.{ .set_reduce_motion = v });
    }
    try p.section(s.local("Wallpaper & background", "壁纸与背景"));
    p.y += 7;
    try previews.wallpaper(p);
    if (try previews.sliderRow(p, id("blur"), s.tr(.wallpaper_blur), s.local("Soften the wallpaper behind the workspace.", "柔化工作区背景中的壁纸细节。"), .blur, pref.WallpaperBlur orelse 25, true)) |v| {
        pref.WallpaperBlur = v;
        try f.emit(.{ .set_wallpaper_blur = v });
    }
    if (try previews.sliderRow(p, id("clarity"), s.tr(.wallpaper_text_clarity), s.local("Adjust contrast behind text.", "调整文字与壁纸之间的对比度。"), .clarity, pref.WallpaperTextClarity orelse 50, true)) |v| {
        pref.WallpaperTextClarity = v;
        try f.emit(.{ .set_wallpaper_clarity = v });
    }
    if (try p.segmentAt(id("wallpaper.fit"), try p.flatRow(s.local("Wallpaper fit", "壁纸适配"), "", 156, 30, false), &.{ s.local("Cover", "填充"), s.local("Contain", "适应") }, @intFromBool(m.equal(pref.WallpaperFit, "contain")))) |i| {
        pref.WallpaperFit = if (i == 0) "cover" else "contain";
        try f.emit(.{ .set_wallpaper_fit = pref.WallpaperFit });
    }
    try p.section(s.local("Typography", "字体与排版"));
    for ([_]bool{ false, true }) |code| {
        const fonts = if (code) s.data.code_fonts else s.data.ui_fonts;
        const current = if (code) pref.CodeFont else pref.UIFont;
        const options = try c.temp().alloc(m.Str, fonts.len + 1);
        @memcpy(options[0..fonts.len], fonts);
        var len = fonts.len;
        if (fonts.len == 0 or !m.equal(fonts[l.selected(fonts, current)], current)) {
            options[len] = current;
            len += 1;
        }
        const names = try c.temp().dupe(m.Str, options[0..len]);
        for (names) |*entry| if (entry.len == 0) {
            entry.* = s.tr(.system);
        };
        if (try l.choice(f, if (code) id("code.font") else id("ui.font"), try p.flatRow(if (code) s.tr(.code_font) else s.tr(.ui_font), "", 200, 30, true), names, l.selected(options[0..len], current))) |i| {
            if (code) {
                pref.CodeFont = options[i];
                try f.emit(.{ .set_code_font = pref.CodeFont });
            } else {
                pref.UIFont = options[i];
                try f.emit(.{ .set_ui_font = pref.UIFont });
            }
        }
    }
    const sizes = [_]m.Str{ "12", "13", "14", "15", "16", "17", "18", "19", "20", "21", "22", "23", "24" };
    if (try l.choice(f, id("chat.size"), try p.flatRow(s.tr(.chat_font_size), "", 110, 30, false), &sizes, @intCast(pref.chatFontSize() - 12))) |i| {
        pref.ChatFontSize = @intCast(12 + i);
        try f.emit(.{ .set_chat_font_size = @intCast(pref.ChatFontSize) });
    }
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
fn versionLabel(f: *m.Frame, raw: m.Str) !m.Str {
    var words = std.mem.tokenizeAny(u8, raw, " ()\t\r\n");
    while (words.next()) |word| {
        const version = std.mem.trimStart(u8, word, "vV");
        if (version.len > 0 and std.ascii.isDigit(version[0]) and std.mem.indexOfScalar(u8, version, '.') != null)
            return f.fmt("v{s}", .{version});
    }
    return raw;
}

fn agents(p: *Pane) !void {
    const f = p.f;
    const s = f.s;
    const c = f.c;
    const cols: usize = @intFromFloat(std.math.clamp(@floor((p.body.w + 8) / 144), 1, 5));
    var row: w.Rect = undefined;
    const Card = struct { tile: w.Rect, input: w.Interaction };
    var cards: [runtime_ids.len]?Card = @splat(null);
    for (&cards, 0..) |*card, i| {
        if (i % cols == 0) row = p.row(56);
        const tile = l.column(row, i % cols, cols, 8);
        if (tile.intersect(p.view).isEmpty()) continue;
        card.* = .{ .tile = tile, .input = try c.control(w.childId(id("agents"), i), tile, true) };
        if (card.*.?.input.clicked) {
            s.runtime_index = i;
            s.menu = null;
            c.requestFrame();
        }
    }
    for (runtime_ids, runtime_names, cards, 0..) |key, name, maybe_card, i| {
        const card = maybe_card orelse continue;
        const tile = card.tile;
        const input = card.input;
        const rt = runtime(&s.data, key) orelse m.protocol.RuntimeInfo{};
        if (s.runtime_index == i) try ui.glass.paintLiquidActivePill(c, tile, 12, 1) else if (input.hovered) try l.hoverGlass(c, tile, 12) else try l.glassCard(c, tile);
        if (input.focused and c.focus_visible) try c.border(tile, 12, @splat(0), c.palette.focus, 1 / c.scale);
        try c.runtimeBrand(key, rect(tile.x + 10, tile.y + 15, 26, 26), null);
        const detail = tile.inset(.{ .left = 44, .right = 6 });
        try c.labelWeight(rect(detail.x, tile.y + 7, detail.w, 20), name, 13.5, .semibold, c.palette.text, false);
        try c.box(rect(detail.x, tile.y + 36, 6, 6), 3, if (rt.Available) c.palette.success else c.palette.text_subtle);
        const status = if (!rt.Available) s.local("Not installed", "未安装") else if (rt.Version.len == 0) s.local("Installed", "已安装") else try f.fmt("{s} · {s}", .{ s.local("Installed", "已安装"), try versionLabel(f, rt.Version) });
        try c.label(rect(detail.x + 10, tile.y + 29, detail.w - 10, 19), status, 11.5, c.palette.text_muted, false);
    }
    p.y += 8;
    const key = runtime_ids[s.runtime_index];
    const rt = runtime(&s.data, key) orelse m.protocol.RuntimeInfo{};
    try p.section(s.local("Status & account", "状态与账户"));
    const path = try p.flatRow(s.local("Executable path", "可执行文件路径"), "", @min(430, p.body.w * 0.60), 28, true);
    try c.labelStyled(path, m.fallback(rt.Path, "—"), .{ .px = 12, .mono = true, .color = c.palette.text_muted, .align_x = .right });
    const account = rt.Account orelse m.protocol.AccountInfo{};
    const logged = account.logged_in;
    const status = if (logged) s.local("Signed in", "已登录") else s.local("Signed out", "未登录");
    var details: std.ArrayList(m.Str) = .empty;
    for ([_]m.Str{ account.email, account.plan, account.auth_method }) |item| if (item.len > 0) try details.append(c.temp(), item);
    const desc = if (logged and details.items.len > 0) try std.mem.join(c.temp(), " · ", details.items) else status;
    const action = if (!rt.Available) s.local("Install", "安装") else if (logged) s.local("Log out", "退出登录") else s.local("Log in", "登录");
    const bw = try l.buttonWidth(c, action, null);
    const account_row = try p.flatRow(s.local("Account status", "账户状态"), desc, 80 + bw, 28, false);
    try w.badge(c, rect(account_row.x, account_row.y + 4, 71, 20), status, if (logged) .success else .neutral);
    if (try l.settingsGlassButton(c, if (!rt.Available) id("runtime.install") else id("runtime.auth"), account_row, action, null, true))
        try f.emit(if (!rt.Available) .{ .runtime_install = key } else if (logged) .{ .runtime_logout = key } else .{ .runtime_login = key });
    try p.section(s.local("Default behavior", "默认行为"));
    const cfg = if (s.data.settings.runtimes) |map| map.map.get(key) orelse m.protocol.RuntimeConfig{} else m.protocol.RuntimeConfig{};
    const models = rt.Models orelse &.{};
    const ids = try c.temp().alloc(m.Str, models.len + 2);
    const names = try c.temp().alloc(m.Str, ids.len);
    ids[0] = "";
    names[0] = s.local("Runtime default", "运行时默认值");
    var model_count = models.len + 1;
    var active_model: ?m.protocol.ModelInfo = if (cfg.model.len == 0 and models.len > 0) models[0] else null;
    for (models, 1..) |model, i| {
        ids[i] = model.id;
        names[i] = m.fallback(model.name, model.id);
        if (m.equal(model.id, cfg.model) or (cfg.model.len == 0 and model.is_default)) active_model = model;
    }
    var model_index = l.selected(ids[0..model_count], cfg.model);
    if (model_index == 0 and cfg.model.len > 0) {
        model_index = model_count;
        ids[model_count] = cfg.model;
        names[model_count] = cfg.model;
        model_count += 1;
    }
    const field = try p.flatRow(s.local("Default model", "默认模型"), s.local("Used for new sessions with this agent.", "用于此智能体的新会话。"), 240, 30, true);
    if (try l.choiceWithIcons(f, m.keyed(id("runtime.model"), key), field, names[0..model_count], model_index, .{ .models = .{ .runtime = key, .ids = ids[0..model_count] } })) |i| try f.emit(.{ .runtime_set_default = .{ .runtime = key, .model = ids[i], .effort = "" } });
    const track = m.keyed(id("runtime.effort"), key);
    const draft = try s.editor(m.keyed(track, cfg.model), cfg.effort, false);
    const advertised = if (active_model) |model| model.efforts orelse &.{} else &.{};
    const fallback_levels = [_]m.Str{ "low", "medium", "high", "xhigh", "max", "ultra", cfg.effort };
    const efforts = if (advertised.len == 0) &fallback_levels else advertised;
    if (try @import("thinking_level.zig").control(p, track, efforts, draft.text())) |value| {
        try draft.setText(value);
        try f.emit(.{ .runtime_set_default = .{ .runtime = key, .model = cfg.model, .effort = draft.text() } });
    }
    try p.endSection();
    if (try l.settingsGlassButton(c, id("runtime.default"), p.row(30), s.local("Set as default agent", "设为默认智能体"), null, true))
        try f.emit(.{ .runtime_set_default = .{ .runtime = key, .model = cfg.model, .effort = draft.text(), .make_default = true } });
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
    const data = &s.data;
    try p.section(s.local("Backend daemon", "后端服务"));
    const daemon = data.daemon orelse m.protocol.ConnectInfo{};
    const active_runs = @max(@as(i64, @intCast(data.snapshot_active_runs)), daemon.ActiveRuns) +| @max(0, daemon.ActiveDAGRuns);
    const row = p.row(102);
    const c = f.c;
    try c.border(row, 12, c.palette.surface, c.palette.border_subtle, 1);
    const box = row.inset(.all(12));
    try c.label(rect(box.x, box.y, box.w, 24), try f.fmt("PID  {s}     ·     {s}  {s}", .{ if (data.daemon_pid) |pid| try f.fmt("{d}", .{pid}) else "—", s.local("Version", "版本"), m.fallback(daemon.Version, "—") }), 15, c.palette.text, false);
    try c.label(rect(box.x, box.y + 26, box.w, 24), try f.fmt("Build  {s}", .{m.fallback(daemon.BuildID, "—")}), 13, c.palette.text_muted, false);
    try c.label(rect(box.x, box.y + 52, box.w, 24), try f.fmt("{s}  {s}", .{ s.local("Active runs", "运行中的任务"), if (data.daemon != null or active_runs > 0) try f.fmt("{d}", .{active_runs}) else "—" }), 13, c.palette.text_muted, false);
    try restartControls(p, p.row(30), active_runs);
    try p.section(s.tr(.storage_used));
    const stats = data.storage orelse m.protocol.StorageStats{};
    const fields = [_]m.Str{ s.local("Database", "数据库"), "WAL", s.local("Archives", "归档"), s.local("Artifacts", "产物"), s.local("Backups", "备份"), s.local("Attachments", "附件"), s.local("Runtime caches", "运行时缓存"), s.local("Total managed", "管理的总空间") };
    var cache: i64 = 0;
    if (stats.runtime_profile_bytes) |map| for (map.map.values()) |bytes| {
        cache += bytes;
    };
    for (fields, [_]i64{ stats.store.db_bytes, stats.store.wal_bytes, stats.store.archives_bytes, stats.store.artifacts_bytes, stats.store.backups_bytes, stats.attachments_bytes, cache, stats.total_managed_bytes }) |label, bytes| try p.pair(label, if (data.storage != null) try f.fmt("{Bi}", .{@as(u64, @intCast(@max(0, bytes)))}) else "—");
    try l.button(f, id("storage.maintain"), p.row(34), s.local("Maintain / Vacuum", "维护并压缩数据库"), .secondary, .storage_maintain);
}
fn restartControls(p: *Pane, area: w.Rect, active_runs: i64) !void {
    const f = p.f;
    const s = f.s;
    const c = f.c;
    if (try l.settingsGlassButton(c, id("daemon.restart"), area, if (s.data.restarting) s.tr(.restarting) else s.tr(.restart_backend), .refresh, !s.data.restarting)) {
        if (active_runs > 0) {
            s.confirm_restart = true;
            c.requestFrame();
        } else try f.emit(.restart_backend_daemon);
    }
    if (s.confirm_restart) {
        try p.note(s.local("Restarting interrupts active runs.", "重启会中断运行中的任务。"));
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

fn about(p: *Pane) !void {
    const f = p.f;
    const s = f.s;
    const c = f.c;
    const d = s.data.daemon orelse m.protocol.ConnectInfo{};
    try p.section(s.local("Application", "应用程序"));
    const hero = p.row(64);
    try c.kephalMark(rect(hero.x, hero.y + 20, 46, 23));
    const body = hero.inset(.{ .left = 60 });
    try c.labelWeight(rect(body.x, body.y + 5, body.w, 26), "Kephal Desktop", 19, .semibold, c.palette.text, false);
    try c.label(rect(body.x, body.y + 33, body.w, 23), s.local("Native Zig desktop · ZUI Vulkan 1.3", "纯 Zig + ZUI Vulkan 1.3 原生桌面端"), 12, c.palette.text_muted, false);
    try p.pair(s.local("Version", "版本"), m.fallback(d.Version, "—"));
    const check = s.local("Check for updates", "检查更新");
    const restart_width = try l.buttonWidth(c, if (s.data.restarting) s.tr(.restarting) else s.tr(.restart_backend), .refresh);
    const stacked = p.body.w < restart_width + 8 + try l.buttonWidth(c, check, .refresh);
    const actions = p.row(30);
    if (try l.settingsGlassButton(c, id("about.check"), if (stacked) actions else actions.inset(.{ .right = restart_width + 8 }), check, .refresh, true)) try f.emit(.check_updates);
    try restartControls(p, if (stacked) p.row(30) else actions, @max(@as(i64, @intCast(s.data.snapshot_active_runs)), d.ActiveRuns) +| @max(0, d.ActiveDAGRuns));
    try p.section(s.local("Runtime environment", "运行环境"));
    try p.pair(s.local("Renderer", "渲染器"), "ZUI · Vulkan 1.3");
    try p.pair(s.local("Platform", "平台"), @tagName(@import("builtin").os.tag) ++ " · " ++ @tagName(@import("builtin").cpu.arch));
    try p.pair(s.local("Build fingerprint", "构建指纹"), m.fallback(d.BuildID, "—"));
}

fn tokenCount(f: *m.Frame, count: i64) !m.Str {
    const n: f64 = @floatFromInt(count);
    for ([_]f64{ 1e9, 1e6, 1e3 }, [_]m.Str{ "B", "M", "K" }) |unit, suffix| {
        if (n >= unit) return f.fmt("{d:.1}{s}", .{ n / unit, suffix });
    }
    return f.fmt("{d}", .{count});
}

const CockpitCard = struct {
    provider: m.protocol.ProviderQuotaInfo,
    builtin: bool,

    fn hasData(card: CockpitCard) bool {
        const p = card.provider;
        if (p.balance.len > 0 or p.balance_sub.len > 0 or p.@"error".len > 0) return true;
        const q = p.quota orelse return false;
        const buckets = q.buckets orelse &.{};
        return buckets.len > 0 or q.unlimited or q.note.len > 0 or
            (card.builtin and m.equal(p.provider_id, "codex") and q.reset_credits > 0);
    }

    fn merge(card: *CockpitCard, incoming: m.protocol.ProviderQuotaInfo) void {
        const p = &card.provider;
        p.plan = m.fallback(incoming.plan, p.plan);
        p.balance = m.fallback(incoming.balance, p.balance);
        p.balance_sub = m.fallback(incoming.balance_sub, p.balance_sub);
        p.@"error" = m.fallback(incoming.@"error", p.@"error");
        var q = incoming.quota orelse return;
        if (p.quota) |previous| {
            const buckets = q.buckets orelse &.{};
            if (buckets.len == 0) q.buckets = previous.buckets;
            q.unlimited = q.unlimited or previous.unlimited;
            q.note = m.fallback(q.note, previous.note);
            if (!q.reset_credits_known and q.reset_credits == 0) {
                q.reset_credits = previous.reset_credits;
                q.reset_credits_known = previous.reset_credits_known;
                q.reset_cards = previous.reset_cards;
            }
        }
        p.quota = q;
    }
};

fn quotaProviderKey(raw: m.Str) m.Str {
    return m.fallback(m.protocol.canonicalRuntimeId(raw), raw);
}

fn cockpitCards(allocator: std.mem.Allocator, data: *const m.SettingsData) ![]const CockpitCard {
    var cards: std.ArrayList(CockpitCard) = .empty;
    for (runtime_ids, runtime_names) |key, name| {
        const rt = runtime(data, key) orelse continue;
        const account = rt.Account orelse m.protocol.AccountInfo{};
        if (rt.Quota == null and !account.logged_in) continue;
        try cards.append(allocator, .{ .builtin = true, .provider = .{ .provider_id = key, .provider_name = name, .quota = rt.Quota, .plan = account.plan } });
    }
    for (data.quotas) |provider| {
        const key = quotaProviderKey(provider.provider_id);
        for (cards.items) |*card| {
            if (key.len == 0 or !std.ascii.eqlIgnoreCase(key, quotaProviderKey(card.provider.provider_id))) continue;
            card.merge(provider);
            break;
        } else try cards.append(allocator, .{ .builtin = false, .provider = provider });
    }

    for (cards.items) |card| {
        if (card.hasData()) break;
    } else return cards.items;

    var visible: usize = 0;
    for (cards.items) |card| {
        if (card.builtin and !card.hasData()) continue;
        cards.items[visible] = card;
        visible += 1;
    }
    return cards.items[0..visible];
}

fn usage(p: *Pane) !void {
    const f = p.f;
    const s = f.s;
    const c = f.c;
    try p.heading(s.local("Provider quotas", "提供方配额"), null);
    const cockpit = try cockpitCards(c.temp(), &s.data);
    if (cockpit.len == 0) try p.note(s.local("Quota data unavailable", "暂无配额数据"));
    const cols: usize = if (p.body.w >= 1060) 3 else if (p.body.w >= 560) 2 else 1;
    var i: usize = 0;
    while (i < cockpit.len) : (i += cols) {
        var bottom = p.y;
        for (cockpit[i..@min(i + cols, cockpit.len)], 0..) |entry, j| {
            var card = p.*;
            card.body = l.column(p.body, j, cols, 12);
            try quotaCard(&card, entry.provider, entry.builtin);
            try card.endSection();
            bottom = @max(bottom, card.y);
        }
        p.y = bottom;
    }
    try p.heading(s.local("Usage telemetry", "用量统计"), null);
    const stats = s.data.usage_stats;
    const values = if (stats) |v| [4]m.Str{
        try tokenCount(f, v.total_tokens),
        try f.fmt("{s} · {s}", .{ try tokenCount(f, v.input_tokens), try tokenCount(f, v.output_tokens) }),
        try tokenCount(f, v.cache_read_tokens),
        try f.fmt("{d} · {d}", .{ v.threads, v.completed_runs }),
    } else [4]m.Str{ "—", "—", "—", "—" };
    const labels = [_]m.Str{ s.local("Total tokens", "总 Token"), s.local("Input · Output", "输入 · 输出"), s.local("Cache reads", "缓存读取"), s.local("Sessions · Turns", "会话与轮次") };
    const kpi_cols: usize = if (p.body.w >= 620) 4 else if (p.body.w >= 280) 2 else 1;
    var row: w.Rect = undefined;
    for (labels, values, [_]w.IconId{ .coins, .activity, .database, .message_square }, 0..) |label, value, icon, j| {
        if (j % kpi_cols == 0) row = p.row(84);
        const tile = l.column(row, j % kpi_cols, kpi_cols, 10);
        try l.glassCard(c, tile);
        const inner = tile.inset(.symmetric(14, 9));
        const emblem = rect(inner.right() - 26, inner.y, 26, 26);
        try c.border(emblem, 8, c.palette.accent_surface, ui.theme.withAlpha(c.palette.accent, 0.2), 1 / c.scale);
        try c.icon(icon, l.centered(emblem, 13, 13), c.palette.accent);
        try c.labelWeight(rect(inner.x, inner.y, inner.w - 30, 26), label, 12, .medium, c.palette.text_muted, false);
        try c.labelWeight(rect(inner.x, inner.y + 29, inner.w, 32), value, 22, .semibold, c.palette.text, false);
    }
    var windows: std.ArrayList(m.Str) = .empty;
    for (s.data.usage, [_]m.Str{ s.local("Today", "今日"), s.local("7 days", "近 7 天"), s.local("30 days", "近 30 天") }) |summary, period| {
        if (summary) |v| try windows.append(c.temp(), try f.fmt("{s}  {d} tokens{s}", .{ period, v.tokens, if (v.cost_usd) |cost| try f.fmt(" · ${d:.2}", .{cost}) else "" }));
    }
    if (windows.items.len > 0) try p.note(try std.mem.join(c.temp(), "     ·     ", windows.items));
    if (stats) |v| if (v.by_runtime) |items| {
        if (items.len == 0) return;
        try p.section(s.local("By runtime", "按智能体"));
        var total: f32 = 0;
        for (items) |item| total += l.num(@max(0, item.total_tokens));
        for (items) |item| {
            const bar = try p.flatRow(item.runtime, "", @min(240, p.body.w * 0.5), 22, false);
            const track = bar.inset(.{ .right = 50, .top = 8, .bottom = 9 });
            const pct = l.num(@max(0, item.total_tokens)) / @max(total, 1);
            try c.box(track, 2.5, c.palette.border_subtle);
            try c.box(rect(track.x, track.y, track.w * pct, track.h), 2.5, c.palette.accent);
            try l.numericLabel(c, rect(bar.right() - 46, bar.y, 46, 22), try f.fmt("{d}%", .{@as(u8, @intFromFloat(@round(100 * pct)))}), 12, c.palette.text_muted);
        }
    };
}

fn remaining(bucket: m.protocol.QuotaBucket) f32 {
    return @floatCast(std.math.clamp(100 - bucket.used_percent, 0, 100));
}

fn quotaInk(pal: ui.theme.Palette, pct: f32) w.Color {
    return if (pct >= 50) pal.success else if (pct >= 20) pal.warning else pal.danger;
}

fn resetLabel(f: *m.Frame, stamp: i64) !m.Str {
    // Providers send either Unix seconds or milliseconds.
    const seconds = if (stamp > 1_000_000_000_000) @divTrunc(stamp, 1000) else stamp;
    if (seconds <= 0 or seconds > 253402300799) return "";
    const now = std.Io.Clock.real.now(std.Io.Threaded.global_single_threaded.io()).toSeconds();
    if (seconds <= now) return f.s.local("Reset due", "待重置");
    const minutes = @divTrunc(seconds - now + 59, 60);
    const prefix = f.s.local("Resets in", "距重置");
    if (minutes < 60) return f.fmt("{s} {d}m", .{ prefix, minutes });
    if (minutes < 1440) return f.fmt("{s} {d}h {d}m", .{ prefix, @divTrunc(minutes, 60), @rem(minutes, 60) });
    return f.fmt("{s} {d}d {d}h", .{ prefix, @divTrunc(minutes, 1440), @rem(@divTrunc(minutes, 60), 24) });
}

fn windowLabel(f: *m.Frame, b: m.protocol.QuotaBucket) !m.Str {
    if (b.window_minutes <= 0) return m.fallback(b.label, m.fallback(b.id, f.s.local("Quota", "配额")));
    const minutes = b.window_minutes;
    const span = if (@rem(minutes, 1440) == 0)
        try f.fmt("{d}d", .{@divTrunc(minutes, 1440)})
    else if (@rem(minutes, 60) == 0)
        try f.fmt("{d}h", .{@divTrunc(minutes, 60)})
    else
        try f.fmt("{d}m", .{minutes});
    if (b.label.len == 0 or m.equal(span, b.label)) return span;
    return f.fmt("{s} · {s}", .{ b.label, span });
}

fn quotaCard(p: *Pane, provider: m.protocol.ProviderQuotaInfo, builtin: bool) !void {
    const f = p.f;
    const c = f.c;
    const quota = provider.quota orelse m.protocol.QuotaInfo{};
    const buckets = quota.buckets orelse &.{};
    const pal = c.palette;
    const track = ui.theme.withAlpha(pal.text_subtle, 0.18);
    try p.beginSection();
    const header = p.row(52);
    if (!header.intersect(p.view).isEmpty()) {
        const gauge = rect(header.right() - 46, header.y + 3, 46, 46);
        var tightest: f32 = 100;
        for (buckets) |bucket| tightest = @min(tightest, remaining(bucket));
        const ink = if (buckets.len > 0) quotaInk(pal, tightest) else pal.text_muted;
        const center = if (buckets.len > 0) try f.fmt("{d}%", .{@as(u8, @intFromFloat(@round(tightest)))}) else if (quota.unlimited) "∞" else "—";
        try ui.kubai_motion.paintArcGauge(c, gauge, 4, if (buckets.len > 0) tightest else 0, ink, track);
        try l.numericLabel(c, gauge, center, 13, ink);
        const name = m.fallback(provider.provider_name, provider.provider_id);
        const key = m.fallback(provider.provider_id, name);
        try c.agentTile(key, rect(header.x, header.y + 13, 26, 26), false);
        const title = header.inset(.{ .left = 34, .right = 52 });
        try c.labelWeight(rect(title.x, title.y, title.w, if (provider.plan.len > 0) 27 else 52), name, 15, .semibold, pal.text, false);
        if (provider.plan.len > 0) {
            const size = try c.text.measure(provider.plan, .{ .px = 11 * c.scale }, 0);
            try w.badge(c, rect(title.x, title.y + 29, @min(title.w, 14 + size.width / c.scale), 19), provider.plan, .accent);
        }
    }
    if (builtin and m.equal(provider.provider_id, "codex") and quota.reset_credits > 0) {
        if (try l.settingsGlassButton(c, id("usage.reset"), p.row(28), f.s.local("Reset Codex quota", "重置 Codex 配额"), .refresh, true)) try f.emit(.reset_codex_quota);
    }
    for (buckets) |bucket| {
        const reset = try resetLabel(f, bucket.resets_at);
        const below = reset.len > 0 and p.body.w < 290;
        const row = p.row(if (below) 48 else 30);
        if (row.intersect(p.view).isEmpty()) continue;
        const pct = remaining(bucket);
        const ink = quotaInk(pal, pct);
        const meta: f32 = if (below or reset.len == 0) 0 else 102;
        try c.label(rect(row.x, row.y, row.w - meta - 48, 20), try windowLabel(f, bucket), 12, pal.text, false);
        if (reset.len > 0) try c.labelStyled(if (below) rect(row.x, row.y + 30, row.w, 18) else rect(row.right() - meta - 48, row.y, meta, 20), reset, .{ .px = 11, .color = pal.text_muted, .align_x = if (below) .left else .right });
        try l.numericLabel(c, rect(row.right() - 42, row.y, 42, 20), try f.fmt("{d}%", .{@as(u8, @intFromFloat(@round(pct)))}), 12, ink);
        const bar = rect(row.x, row.y + 23, row.w, 5);
        try c.box(bar, 2.5, track);
        try c.box(rect(bar.x, bar.y, bar.w * pct / 100, bar.h), 2.5, ink);
    }
    for ([_]m.Str{ provider.balance, provider.balance_sub, quota.note, provider.@"error" }) |note| if (note.len > 0) try p.note(note);
}
