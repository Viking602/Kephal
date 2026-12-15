const std = @import("std");
const core = @import("core");
const g = @import("drawing.zig");
const studio = @import("mod.zig");
const tr = studio.tr;
const rect = g.rect;
const Rect = g.Rect;
const Point = g.Point;
const Editor = core.editor_core.EditorCore;

pub const Status = enum { running, idle, exited };
pub const Pane = struct {
    id: []const u8,
    parent_id: []const u8 = "",
    title: []const u8 = "",
    runtime: []const u8 = "",
    status: Status = .idle,
    capture: []const u8 = "",
    host_kind: []const u8 = "",
    portal_url: []const u8 = "",
    host_label: []const u8 = "",
    shell_label: []const u8 = "",
    cwd: []const u8 = "",
    command: []const u8 = "",
    pid: i64 = 0,
};

const runtimes = [_][]const u8{ "claude", "codex", "agy", "pi", "dim", "shell" };
pub const LaunchRequest = struct {
    agent_kind: []const u8,
    initial_prompt: []const u8,
    parent_id: ?[]const u8,
    extra_args: []const u8,
};

pub const State = struct {
    /// Supplied by the pane host. List order only breaks ties within a depth.
    panes: []const Pane = &.{},
    /// External terminal host metadata & active lead-agent DAG link.
    host_name: []const u8 = "",
    host_connected: bool = false,
    active_dag_run_id: []const u8 = "",
    active_dag_name: []const u8 = "",
    /// Request fresh scrollback. The host publishes the result in Pane.capture.
    capture_context: ?*anyopaque = null,
    request_capture: ?*const fn (?*anyopaque, []const u8) void = null,
    focused: ?u64 = null,
    preview: ?u64 = null,
    scroll_x: f32 = 0,
    scroll_y: f32 = 0,
    drag: ?Point = null,
    /// Same synchronous, borrowed-slice contract and context as StudioState.on_action.
    on_launch: ?*const fn (?*anyopaque, LaunchRequest) void = null,
    launch_runtime: usize = 0,
    tools_open: bool = false,
    pane_menu: bool = false,
    mounted: ?u64 = null,
    paint_portal: ?*const fn (?*anyopaque, *g.C, Rect, []const u8) anyerror!bool = null,
    runtime_menu: bool = false,
    initial_prompt: Editor,
    launch_args: Editor,
    send_input: Editor,

    pub fn init(a: std.mem.Allocator) !State {
        var launch_args = try Editor.init(a, .{ .multiline = false });
        errdefer launch_args.deinit();
        var prompt = try Editor.init(a, .{ .multiline = false });
        errdefer prompt.deinit();
        return .{
            .initial_prompt = prompt,
            .launch_args = launch_args,
            .send_input = try Editor.init(a, .{ .multiline = false }),
        };
    }

    pub fn deinit(t: *State, _: std.mem.Allocator) void {
        t.initial_prompt.deinit();
        t.launch_args.deinit();
        t.send_input.deinit();
    }

    fn lookup(t: *const State, key: ?u64) ?Pane {
        for (t.panes) |pane| if (paneId(pane.id) == key) return pane;
        return null;
    }

    fn targetPane(t: *const State) ?Pane {
        if (t.lookup(t.focused)) |pane| return pane;
        if (t.panes.len > 0) return t.panes[0];
        return null;
    }
};

pub fn paneId(id: []const u8) u64 {
    return g.itemId(g.id("tern.pane"), id);
}

const viewport_id = g.id("tern.viewport");

fn statusInk(c: *g.C, status: Status) g.Color {
    return switch (status) {
        .running => c.palette.success,
        .idle => c.palette.success,
        .exited => c.palette.text_subtle,
    };
}

fn statusLabel(lang: studio.Language, status: Status) []const u8 {
    return switch (status) {
        .running => tr(lang, "running", "运行中"),
        .idle => tr(lang, "idle", "空闲"),
        .exited => tr(lang, "exited", "已退出"),
    };
}

fn statusCard(c: *g.C, bar: Rect, s: *studio.StudioState) !void {
    const t = &s.tern;
    const lang = s.language;
    const p = c.palette;
    try g.panel(c, bar);
    const inner = rect(bar.x + 10, bar.y + 6, bar.w - 20, 30);

    // Left: host status dot + host name + pane count
    const running_count = blk: {
        var cnt: usize = 0;
        for (t.panes) |pane| if (pane.status == .running) {
            cnt += 1;
        };
        break :blk cnt;
    };
    const dot_col = if (t.host_connected or running_count > 0) p.success else p.text_subtle;
    try g.dot(c, .{ .x = inner.x + 6, .y = inner.y + inner.h * 0.5 }, 4, dot_col);
    const host = g.fallback(t.host_name, tr(lang, "Tern Host", "Tern 终端宿主"));
    const host_str = try std.fmt.allocPrint(c.temp(), "{s} · {d} {s}", .{ host, t.panes.len, tr(lang, "panes", "窗格") });
    const host_w = @min(210, inner.w * 0.25);
    try c.labelWeight(rect(inner.x + 16, inner.y, host_w, inner.h), host_str, 12.5, .semibold, p.text, false);

    // Custom launch args input + Launch / Attach / Focus / Relaunch / Close actions
    const target = t.targetPane();
    const target_id = if (target) |tp| tp.id else "";
    const has_target = target != null;
    const btn_h = inner.h;
    var rx = inner.right();
    if (has_target and inner.w >= 640) {
        if ((try g.w.iconButton(c, g.id("tern.bar.close"), rect(rx - 28, inner.y, 28, btn_h), .x, .{ .tooltip = tr(lang, "Close active pane", "关闭当前窗格") })).clicked)
            s.emit(.{ .tern_close = target_id });
        rx -= 32;
        if ((try g.w.iconButton(c, g.id("tern.bar.relaunch"), rect(rx - 28, inner.y, 28, btn_h), .rotate_cw, .{ .tooltip = tr(lang, "Relaunch active pane", "重启当前窗格") })).clicked)
            s.emit(.{ .tern_relaunch = target_id });
        rx -= 32;
        const att_w: f32 = if (lang == .zh_CN) 56 else 64;
        if (try g.button(c, g.id("tern.bar.attach"), rect(rx - att_w, inner.y, att_w, btn_h), tr(lang, "Attach", "附加"), .subtle))
            s.emit(.{ .tern_attach = target_id });
        rx -= att_w + 6;
        const foc_w: f32 = if (lang == .zh_CN) 56 else 60;
        if (try g.button(c, g.id("tern.bar.focus"), rect(rx - foc_w, inner.y, foc_w, btn_h), tr(lang, "Focus", "聚焦"), .secondary))
            s.emit(.{ .tern_focus = target_id });
        rx -= foc_w + 6;
    }

    const launch_w: f32 = if (lang == .zh_CN) 68 else 74;
    const launch_r = rect(rx - launch_w, inner.y, launch_w, btn_h);
    const launch_clicked = try g.button(c, g.id("tern.bar.launch"), launch_r, tr(lang, "Launch", "启动"), .primary);
    rx = launch_r.x - 6;

    const args_x = inner.x + 20 + host_w;
    const args_w = @max(0, rx - args_x);
    const args = try g.w.textInput(c, g.id("tern.launch.args"), rect(args_x, inner.y, args_w, btn_h), &t.launch_args, .{
        .placeholder = tr(lang, "Custom launch args", "自定义启动参数"),
        .font = .{ .px = 12 },
    });
    var submit = launch_clicked or args.submitted;
    if (t.on_launch != null) {
        const row_y = inner.bottom() + 6;
        const runtime_w = @min(155, inner.w * 0.32);
        const names = [_][]const u8{ "Claude Code", "OpenAI Codex", "Antigravity", "Pi", "DimAgent", tr(lang, "Local shell", "本地终端") };
        const pick = try g.w.dropdown(c, g.id("tern.launch.runtime"), rect(inner.x, row_y, runtime_w, 28), &names, t.launch_runtime, &t.runtime_menu);
        if (pick.changed) t.launch_runtime = pick.index;
        const prompt = try g.w.textInput(c, g.id("tern.launch.prompt"), rect(inner.x + runtime_w + 6, row_y, inner.w - runtime_w - 6, 28), &t.initial_prompt, .{
            .placeholder = tr(lang, "Initial prompt (optional)", "初始提示词（可选）"),
            .font = .{ .px = 12.5 },
        });
        submit = submit or prompt.submitted;
    }
    if (submit) {
        const parent = if (t.lookup(t.focused)) |pane| pane.id else null;
        const extra = std.mem.trim(u8, t.launch_args.text(), " \t\r\n");
        if (t.on_launch) |launch| {
            launch(s.action_context, .{
                .agent_kind = runtimes[t.launch_runtime],
                .initial_prompt = std.mem.trim(u8, t.initial_prompt.text(), " \t\r\n"),
                .parent_id = parent,
                .extra_args = extra,
            });
            try t.initial_prompt.setText("");
        } else {
            s.emit(.{ .tern_launch = .{ .agent_kind = "", .initial_prompt = "", .parent_id = parent, .extra_args = extra } });
        }
    }
}

fn quickSendStrip(c: *g.C, bar: Rect, s: *studio.StudioState) !void {
    const t = &s.tern;
    const lang = s.language;
    try g.panel(c, bar);
    const inner = bar.inset(.symmetric(10, 5));
    const target = t.targetPane();
    const target_id = if (target) |tp| tp.id else "";
    const disabled = target == null;

    var x = inner.x;
    const btn_h = inner.h;
    const app_w: f32 = if (lang == .zh_CN) 82 else 90;
    if ((try g.w.button(c, g.id("tern.send.approve"), rect(x, inner.y, app_w, btn_h), .{ .variant = .accent_pill, .label = tr(lang, "Approve y", "同意 y"), .disabled = disabled })).clicked and !disabled) {
        s.emit(.{ .tern_send = .{ .pane_id = target_id, .kind = "text", .value = "y\n" } });
    }
    x += app_w + 5;

    const int_w: f32 = if (lang == .zh_CN) 78 else 86;
    if ((try g.w.button(c, g.id("tern.send.ctrlc"), rect(x, inner.y, int_w, btn_h), .{ .variant = .danger, .label = "Ctrl+C", .disabled = disabled })).clicked and !disabled) {
        s.emit(.{ .tern_send = .{ .pane_id = target_id, .kind = "keys", .value = "ctrl+c" } });
    }
    x += int_w + 5;

    const sp_w: f32 = if (lang == .zh_CN) 62 else 68;
    if ((try g.w.button(c, g.id("tern.split.h"), rect(x, inner.y, sp_w, btn_h), .{ .variant = .subtle, .label = tr(lang, "Split H", "水平分屏"), .disabled = disabled })).clicked and !disabled) {
        s.emit(.{ .tern_split = .{ .pane_id = target_id, .vertical = false } });
    }
    x += sp_w + 5;

    if ((try g.w.button(c, g.id("tern.split.v"), rect(x, inner.y, sp_w, btn_h), .{ .variant = .subtle, .label = tr(lang, "Split V", "垂直分屏"), .disabled = disabled })).clicked and !disabled) {
        s.emit(.{ .tern_split = .{ .pane_id = target_id, .vertical = true } });
    }
    x += sp_w + 8;

    const send_w: f32 = if (lang == .zh_CN) 64 else 70;
    const in_w = @max(60, inner.right() - x - send_w - 6);
    const res = try g.w.textInput(c, g.id("tern.send.input"), rect(x, inner.y, in_w, btn_h), &t.send_input, .{
        .placeholder = tr(lang, "Send command to focused pane (tern.send)…", "向聚焦窗格发送命令 (tern.send)…"),
        .font = .{ .px = 12 },
    });
    const txt = std.mem.trim(u8, t.send_input.text(), "\r\n");
    const send_btn = try g.w.button(c, g.id("tern.send.btn"), rect(inner.right() - send_w, inner.y, send_w, btn_h), .{
        .variant = .primary,
        .label = tr(lang, "Send", "发送"),
        .disabled = disabled or txt.len == 0,
    });
    if ((send_btn.clicked or res.submitted) and !disabled and txt.len > 0) {
        const payload = try std.fmt.allocPrint(c.temp(), "{s}\n", .{txt});
        s.emit(.{ .tern_send = .{ .pane_id = target_id, .kind = "text", .value = payload } });
        try t.send_input.setText("");
        c.requestFrame();
    }
}

pub fn paint(c: *g.C, r: Rect, s: *studio.StudioState) !void {
    const t = &s.tern;
    const lang = s.language;
    const bar = rect(r.x, r.y, r.w, @min(r.h, 38));
    try c.box(bar, 0, c.palette.toolbar);
    try c.box(rect(r.x, bar.bottom() - 1, r.w, 1), 0, c.palette.border_subtle);
    const target = t.targetPane();
    const id = if (target) |pane| pane.id else "";
    const key = if (target != null) paneId(id) else null;
    const names = try c.temp().alloc([]const u8, t.panes.len);
    var current: usize = 0;
    for (t.panes, names, 0..) |pane, *name, i| {
        name.* = g.fallback(pane.title, pane.id);
        if (std.mem.eql(u8, pane.id, id)) current = i;
    }
    const tint = if (target) |pane| statusInk(c, pane.status) else c.palette.text_subtle;
    try g.dot(c, .{ .x = r.x + 15.25, .y = r.y + 19 }, 3.25, tint);
    if (target) |pane| {
        const mark = rect(r.x + 26, r.y + 12.25, 13.5, 13.5);
        if (pane.runtime.len > 0 and !std.ascii.eqlIgnoreCase(pane.runtime, "shell")) try c.runtimeBrand(pane.runtime, mark, null) else try c.icon(.terminal, mark, c.palette.icon_muted);
    }
    const dag = g.fallback(t.active_dag_run_id, s.dag.run_id);
    const show_dag = dag.len > 0 and r.w >= 440;
    const right_reserved: f32 = if (show_dag) 242 else 112;
    const picker = rect(r.x + 47, r.y + 5, @max(0, @min(216, r.w - 47 - right_reserved)), 28);
    if (names.len > 0) {
        const pick = try g.w.dropdown(c, g.id("tern.panes"), picker, names, current, &t.pane_menu);
        if (pick.changed) {
            const pane = t.panes[pick.index];
            t.focused = paneId(pane.id);
            s.emit(.{ .tern_focus = pane.id });
            c.requestFrame();
        }
    } else try c.labelWeight(picker, "Tern", 12.5, .semibold, c.palette.text, false);
    if (show_dag and try g.button(c, g.id("tern.dag.badge"), rect(r.right() - 235, r.y + 6, 123, 26), g.fallback(t.active_dag_name, "DAG"), .subtle)) {
        s.emit(.{ .tern_open_dag = dag });
        s.mode = .dag_canvas;
        c.requestFrame();
    }
    if (try g.iconButton(c, g.id("tern.spawn"), rect(r.right() - 98, r.y + 6, 26, 26), .plus, tr(lang, "New terminal", "新建终端"))) s.emit(.{ .tern_spawn = .{ .parent_id = if (target != null) id else null } });
    if (try g.iconButton(c, g.id("tern.capture"), rect(r.right() - 68, r.y + 6, 26, 26), .camera, tr(lang, "Capture", "捕获输出")) and target != null) {
        t.preview = key;
        if (t.request_capture) |capture| capture(t.capture_context, id);
    }
    if (try g.iconButton(c, g.id("tern.tools"), rect(r.right() - 38, r.y + 6, 26, 26), .ellipsis, tr(lang, "Terminal actions", "终端操作"))) {
        t.tools_open = !t.tools_open;
        c.requestFrame();
    }
    var viewport = r.inset(.{ .top = bar.h });
    if (t.tools_open) {
        const h: f32 = if (t.on_launch != null) 76 else 42;
        try statusCard(c, rect(viewport.x, viewport.y, viewport.w, h), s);
        try quickSendStrip(c, rect(viewport.x, viewport.y + h, viewport.w, 38), s);
        viewport = viewport.inset(.{ .top = h + 38 });
    }
    if (viewport.isEmpty()) return;
    const builtin = if (target) |pane| std.mem.eql(u8, pane.host_kind, "builtin") or std.mem.startsWith(u8, id, "vpty-") else false;
    const external = if (target) |pane| std.mem.eql(u8, pane.host_kind, "external") or std.mem.startsWith(u8, id, "ext-") else false;
    if (t.mounted != key) {
        t.mounted = key;
        t.scroll_y = 0;
        if (builtin) s.emit(.{ .tern_attach = id }) else if (target != null and !external) {
            if (t.request_capture) |capture| capture(t.capture_context, id);
        }
    }
    if (external) return externalViewport(c, viewport, s, target.?);
    if (builtin) {
        const pane = target.?;
        const bclip = try g.Clip.begin(c, viewport, viewport_id);
        defer bclip.end(c);
        try c.region(viewport_id, viewport, false, .default);
        try c.box(viewport, 0, c.palette.terminal_bg);
        var layout = try c.text.layoutLines(c.temp(), g.fallback(pane.capture, g.fallback(pane.title, id)), .{ .mono = true, .px = 12.5 * c.scale }, @max(1, (viewport.w - 36) * c.scale), .word, false);
        defer layout.deinit();
        layout.line_height = 18.75 * c.scale;
        g.wheelOffset(c, viewport_id, &t.scroll_y, g.num(layout.lines.items.len) * 18.75 + 32, viewport.h);
        try layout.emitGlyphs(c.scene, (viewport.x + 18) * c.scale, (viewport.y + 16 - t.scroll_y) * c.scale, c.palette.terminal_fg);
        return;
    }
    if (target) |pane| if (pane.portal_url.len > 0) if (t.paint_portal) |portal| {
        if (try portal(s.action_context, c, viewport, pane.portal_url)) return;
    };
    const clip = try g.Clip.begin(c, viewport, viewport_id);
    defer clip.end(c);
    try c.region(viewport_id, viewport, false, .default);
    try c.box(viewport, 0, g.theme.hex(0x0F111A));
    const inner = viewport.inset(.symmetric(16, 14));
    const bytes = if (target) |pane| (if (pane.capture.len > 0) pane.capture else try std.fmt.allocPrint(c.temp(), "[{s}] {s} ({s})\n{s}", .{ pane.runtime, pane.title, pane.id, tr(lang, "Waiting for live Tern frame…", "正在等待 Tern 画面…") })) else tr(lang, "No Tern panes", "暂无 Tern 窗格");
    var layout = try c.text.layoutLines(c.temp(), bytes, .{ .px = 12.5 * c.scale, .mono = true }, @max(1, inner.w * c.scale), .word, false);
    defer layout.deinit();
    layout.line_height = 12.5 * 1.48 * c.scale;
    g.wheelOffset(c, viewport_id, &t.scroll_y, g.num(layout.lines.items.len) * 12.5 * 1.48, inner.h);
    try layout.emitGlyphs(c.scene, inner.x * c.scale, (inner.y - t.scroll_y) * c.scale, g.theme.hex(0xE4E7F2));
}

fn externalViewport(c: *g.C, view: Rect, s: *studio.StudioState, pane: Pane) !void {
    const t = &s.tern;
    const lang = s.language;
    const host = g.fallback(pane.host_label, g.fallback(t.host_name, pane.title));
    const pid = if (pane.pid > 0) try std.fmt.allocPrint(c.temp(), "{d}", .{pane.pid}) else "";
    const labels = [_][]const u8{ tr(lang, "Host", "托管终端"), tr(lang, "Shell", "启动 Shell"), tr(lang, "CWD", "工作目录"), tr(lang, "Command", "启动命令"), "PID" };
    const values = [_][]const u8{ host, pane.shell_label, pane.cwd, pane.command, pid };
    var rows: usize = 0;
    for (values) |v| if (v.len > 0) {
        rows += 1;
    };
    const width = @max(0, @min(560, view.w - 48));
    const stack = width < 390;
    const meta_h = 22 + g.num(rows) * 22;
    const h = 44 + 52 + meta_h + 28 + 28 + if (stack) @as(f32, 34) else 0;
    const clip = try g.Clip.begin(c, view, viewport_id);
    defer clip.end(c);
    try c.region(viewport_id, view, false, .default);
    g.wheelOffset(c, viewport_id, &t.scroll_y, h + 56, view.h);
    const card = rect(view.x + (view.w - width) / 2, view.y + @max(28, (view.h - h) / 2) - t.scroll_y, width, h);
    const q = c.pixels(card);
    try c.scene.shadow(.{ q[0], q[1] + 6 * c.scale, q[2], q[3] }, 14 * c.scale, g.theme.withAlpha(c.palette.shadow, 0.24), 11 * c.scale, q, false);
    try c.border(card, 14, c.palette.surface, c.palette.border, 1);
    const content = card.inset(.symmetric(24, 22));
    const tile = rect(content.x, content.y, 42, 42);
    try c.border(tile, 11, c.palette.accent_surface, g.theme.withAlpha(c.palette.accent, 0.35), 1);
    try c.icon(.terminal, tile.inset(.all(11)), c.palette.accent);
    const title = if (lang == .zh_CN) try std.fmt.allocPrint(c.temp(), "已在 {s} 托管启动", .{host}) else try std.fmt.allocPrint(c.temp(), "Launched in {s}", .{host});
    try c.labelWeight(rect(tile.right() + 12, tile.y, content.w - 54, 22), title, 15.5, .semibold, c.palette.text, false);
    var sub_l = try c.text.layoutLines(c.temp(), tr(lang, "This Agent CLI session is running inside your chosen external terminal program.", "当前 Agent CLI 会话已由你选择的外部终端程序托管运行。"), .{ .px = 12 * c.scale }, @max(1, (content.w - 54) * c.scale), .word, false);
    defer sub_l.deinit();
    try sub_l.emitGlyphs(c.scene, (tile.right() + 12) * c.scale, (tile.y + 25) * c.scale, c.palette.text_muted);
    const meta = rect(content.x, content.y + 66, content.w, meta_h);
    try c.border(meta, 10, c.palette.surface_raised, c.palette.border_subtle, 1);
    var y = meta.y + 11;
    for (labels, values) |label, value| {
        if (value.len == 0) continue;
        try c.labelWeight(rect(meta.x + 13, y, 86, 16), label, 11.5, .medium, c.palette.text_subtle, false);
        try c.labelStyled(rect(meta.x + 109, y, @max(0, meta.w - 122), 16), value, .{ .px = 11.5, .mono = true, .color = c.palette.text_muted, .ellipsis = true });
        y += 22;
    }
    const bw = @min(178, content.w);
    if ((try g.w.button(c, g.id("tern.viewport.reopen"), rect(meta.x, meta.bottom() + 14, bw, 28), .{ .variant = .primary, .leading = .external_link, .label = tr(lang, "Re-open Terminal Window", "重新打开外部终端"), .disabled = !t.host_connected })).clicked) s.emit(.{ .tern_relaunch = pane.id });
    if ((try g.w.button(c, g.id("tern.viewport.settings"), rect(if (stack) meta.x else meta.x + bw + 8, meta.bottom() + 14 + if (stack) @as(f32, 34) else 0, @min(content.w, 182), 28), .{ .variant = .secondary, .leading = .sliders_horizontal, .label = tr(lang, "Terminal & Shell Settings", "终端与 Shell 设置") })).clicked) s.emit(.{ .hud_open_settings_tab = 9 });
}
