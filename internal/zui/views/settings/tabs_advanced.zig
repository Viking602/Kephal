const cli = @import("cli.zig");
pub const terminalActions = cli.actions;
const std = @import("std");
const ui = @import("ui");
const w = ui.widgets;
const m = @import("mod.zig");
const l = @import("controls.zig");
const studio = @import("model_studio.zig");
pub const providerId = studio.providerId;
pub const modelId = studio.modelId;
const matches = @import("settings_modal.zig").matches;
const pcol = m.protocol;
const Pane = l.Pane;
const rect = w.rect;
const id = m.id;
pub fn paint(p: *Pane) !void {
    switch (p.f.s.tab) {
        .projects => try projects(p),
        .extensions => try extensions(p),
        .automation => try automation(p),
        .relay => try relay(p),
        .cli_terminal => try cli.paint(p),
        .model_providers => try studio.paint(p),
        .archived => try archived(p),
        .sandbox => try sandbox(p),
        else => unreachable,
    }
}
pub fn projectButtons(f: *m.Frame, r: w.Rect, group: u64) !void {
    const s = f.s;
    for ([_]m.Str{ s.local("Import folder", "导入文件夹"), s.local("Create new", "新建项目"), s.local("Clone repo", "克隆仓库") }, [_]m.SettingsAction{ .project_import, .project_create, .project_clone }, 0..) |label, action, i|
        try l.button(f, w.childId(group, i), l.column(r, i, 3, 8), label, if (i == 0) .primary else .secondary, action);
}
fn projects(p: *Pane) !void {
    const f = p.f;
    const s = f.s;
    try p.section(s.local("Add a project", "添加项目"));
    _ = try p.edit(id("clone.url"), s.local("Repository URL", "仓库网址"), "", "https://");
    try projectButtons(f, p.row(36), id("project.actions"));
    if (s.data.projects.len == 0) try p.note(s.local("No projects yet", "暂无项目"));
    for (s.data.projects) |project| {
        const key = m.keyed(id("project"), project.ID);
        try p.section(m.fallback(project.Name, project.Path));
        try p.note(project.Path);
        try p.pair(s.tr(.default_agent), try f.fmt("{s}  ·  {s}", .{ m.fallback(project.DefaultRuntime, "—"), m.fallback(project.DefaultModel, "—") }));
        const r = p.row(32);
        try l.button(f, w.childId(key, 0), l.column(r, 0, 3, 6), if (project.Pinned) s.tr(.unpin) else s.tr(.pin), .secondary, .{ .project_pin = .{ .id = project.ID, .enabled = !project.Pinned } });
        try l.button(f, w.childId(key, 1), l.column(r, 1, 3, 6), if (project.Archived) s.local("Unarchive", "取消归档") else s.tr(.archive), .secondary, .{ .project_archive = .{ .id = project.ID, .enabled = !project.Archived } });
        try l.button(f, w.childId(key, 2), l.column(r, 2, 3, 6), s.local("Remove", "移除"), .secondary, .{ .project_remove = project.ID });
    }
}
fn extensions(p: *Pane) !void {
    const f = p.f;
    const s = f.s;
    const c = f.c;
    try p.section(s.local("Extension library", "扩展库"));
    const tabs = [_]m.Str{ s.local("MCP Servers", "MCP 服务器"), s.tr(.skills), s.tr(.plugins), s.tr(.hooks), "Pi Market" };
    const r = p.row(34);
    if (r.w < 490) {
        if (try l.choice(f, id("ext.tabs"), r, &tabs, s.extension_tab)) |i| s.extension_tab = i;
    } else {
        const pick = try w.segmentedControl(c, id("ext.tabs"), r, &tabs, s.extension_tab);
        if (pick.changed) {
            s.extension_tab = pick.index;
            c.requestFrame();
        }
    }
    try l.button(f, id("ext.reload"), p.row(34), s.local("Reload extensions", "重新加载扩展"), .secondary, .extension_reload);
    const data = &s.data.extensions;
    var count: usize = 0;
    switch (s.extension_tab) {
        0 => for (data.mcps orelse &.{}) |item| {
            count += 1;
            const row = try p.field(m.fallback(item.config.name, item.key));
            try l.button(f, m.keyed(id("mcp.probe"), item.key), row, s.local("Probe server", "检测服务器"), .secondary, .{ .extension_probe = item.key });
            try p.note(m.fallback(item.config.url, item.config.command));
        },
        1 => for (data.skills orelse &.{}) |item| {
            count += 1;
            try p.section(m.fallback(item.name, item.key));
            try p.note(m.fallback(item.description, item.path));
        },
        2 => for (data.plugins orelse &.{}) |item| {
            count += 1;
            try p.pair(m.fallback(item.name, item.key), item.version);
            try p.note(item.description);
        },
        3 => for (data.hooks orelse &.{}) |item| {
            count += 1;
            const row = try p.field(m.fallback(item.config.name, item.key));
            try l.button(f, m.keyed(id("hook.test"), item.key), row, s.local("Test hook", "测试钩子"), .secondary, .{ .extension_test_hook = item.key });
            try p.note(item.config.event);
        },
        else => {
            const query = try s.editor(id("market.query"), "", false);
            const entry = try w.textInput(c, id("market.query"), p.row(36), query, .{ .placeholder = s.local("Search Pi Market…", "搜索 Pi 市场…") });
            if (entry.submitted) try f.emit(.{ .extension_search_market = query.text() });
            try l.button(f, id("market.search"), p.row(34), s.local("Search market", "搜索市场"), .secondary, .{ .extension_search_market = query.text() });
            for (s.data.market) |item| {
                count += 1;
                try p.section(item.name);
                try p.note(item.description);
            }
        },
    }
    if (count == 0) try p.note(s.local("No entries", "暂无条目"));
}
fn automation(p: *Pane) !void {
    const f = p.f;
    const s = f.s;
    try p.section(s.tr(.automation_rules));
    if (s.data.rules.len == 0) try p.note(s.local("No scheduled rules", "暂无计划规则"));
    for (s.data.rules) |rule| {
        if (try p.toggle(m.keyed(id("rule"), rule.id), rule.name, rule.enabled)) |v| try f.emit(.{ .automation_set_enabled = .{ .id = rule.id, .enabled = v } });
        try p.note(rule.schedule);
    }
}
fn relay(p: *Pane) !void {
    const f = p.f;
    const s = f.s;
    const status = s.data.relay orelse pcol.RelayStatus{};
    try p.section(s.tr(.relay_server));
    try p.pair(s.local("Server", "服务器"), m.fallback(status.config.relay_url, "—"));
    try p.pair(s.local("Status", "状态"), m.fallback(status.status, s.tr(.disconnected)));
    if (status.last_error.len != 0) try p.note(status.last_error);
    const r = p.row(36);
    try l.button(f, id("relay.invite"), l.column(r, 0, 2, 8), s.local("Create invite", "创建邀请"), .primary, .relay_invite_create);
    try l.button(f, id("relay.pair"), l.column(r, 1, 2, 8), s.tr(.pair_device), .secondary, .relay_pair_start);
    if (status.pairing.active) try p.pair(s.local("Pairing code", "配对码"), status.pairing.pairing_code);
    try p.section(s.local("Peers", "配对设备"));
    const peers = status.peers orelse &.{};
    if (peers.len == 0) try p.note(s.local("No paired devices", "暂无配对设备"));
    for (peers) |peer| {
        try l.button(f, m.keyed(id("peer.revoke"), peer.peer_id), try p.field(m.fallback(peer.label, peer.peer_id)), s.local("Revoke", "撤销"), .secondary, .{ .relay_peer_revoke = peer.peer_id });
        try p.note(if (peer.online) s.tr(.connected) else s.tr(.disconnected));
    }
}
fn archived(p: *Pane) !void {
    const f = p.f;
    const s = f.s;
    try p.section(s.local("Session archive", "会话归档"));
    const query = try s.editor(id("archived.search"), "", false);
    _ = try w.textInput(f.c, id("archived.search"), p.row(34), query, .{ .placeholder = s.tr(.search_sessions) });
    var count: usize = 0;
    for (s.data.threads) |thread| {
        if (!thread.Archived or (!matches(thread.Title, query.text()) and !matches(thread.ID, query.text()))) continue;
        count += 1;
        const key = m.keyed(id("archived"), thread.ID);
        try p.section(m.fallback(thread.Title, thread.ID));
        const r = p.row(32);
        try l.button(f, w.childId(key, 0), l.column(r, 0, 2, 8), s.tr(.restore_session), .secondary, .{ .thread_unarchive = thread.ID });
        const confirming = s.confirm_delete == key;
        if ((try w.button(f.c, w.childId(key, 1), l.column(r, 1, 2, 8), .{ .label = if (confirming) s.tr(.delete_session_title) else s.tr(.delete), .variant = if (confirming) .danger else .secondary })).clicked) {
            if (confirming) {
                try f.emit(.{ .thread_delete = thread.ID });
                s.confirm_delete = null;
            } else {
                s.confirm_delete = key;
                f.c.requestFrame();
            }
        }
    }
    if (count == 0) try p.note(s.local("No matching archived sessions", "没有匹配的归档会话"));
}
fn sandbox(p: *Pane) !void {
    const f = p.f;
    const s = f.s;
    var cfg = s.data.settings.sandbox;
    try p.section(s.tr(.sandbox_backend));
    const options = s.data.sandbox_backends;
    if (s.sandbox_mode == id(cfg.backend)) s.sandbox_mode = null;
    if (s.sandbox_network == cfg.network) s.sandbox_network = null;
    if (options.len == 0) try p.pair(s.local("Current backend", "当前后端"), m.fallback(cfg.backend, "none"));
    for (options) |opt| if (s.sandbox_mode == id(opt.id)) {
        cfg.backend = opt.id;
        break;
    };
    for (options) |opt| {
        const key = m.keyed(id("sandbox.mode"), opt.id);
        const r = p.row(54);
        if (r.intersect(p.view).isEmpty()) continue;
        if ((try w.selectableCard(f.c, key, r, .{ .label = s.local(opt.name, m.fallback(opt.name_zh, opt.name)), .subtitle = s.local(opt.desc, m.fallback(opt.desc_zh, opt.desc)), .disabled = !m.equal(opt.id, "none") and !(opt.available and opt.implemented), .selected = m.equal(opt.id, m.fallback(cfg.backend, "none")) })).clicked) {
            s.sandbox_mode = id(opt.id);
            cfg.backend = opt.id;
            f.c.requestFrame();
        }
    }
    try p.section(s.local("Writable roots", "可写目录"));
    const roots_key = id("sandbox.roots");
    var paths: std.ArrayList(m.Str) = .empty;
    for (cfg.extra_binds orelse &.{}) |bind| if (m.equal(bind.access, "rw")) try paths.append(f.c.temp(), bind.path);
    const roots = try s.editor(roots_key, try std.mem.join(f.c.temp(), "\n", paths.items), true);
    _ = try w.textArea(f.c, roots_key, p.row(84), roots, .{ .placeholder = s.local("One directory per line", "每行一个目录") });
    const network = s.sandbox_network orelse cfg.network orelse true;
    if (try p.toggle(id("sandbox.network"), s.local("Allow network access", "允许网络访问"), network)) |v| {
        s.sandbox_network = v;
        f.c.requestFrame();
    }
    if (s.sandbox_network) |v| cfg.network = v;
    if (s.data.sandbox_status.len != 0) try p.note(s.data.sandbox_status);
    const r = p.row(36);
    for ([_]m.Str{ s.tr(.sandbox_test), s.tr(.save) }, 0..) |label, i| {
        if ((try w.button(f.c, w.childId(id("sandbox.actions"), i), l.column(r, i, 2, 8), .{ .label = label, .variant = if (i == 1) .primary else .secondary })).clicked) {
            var binds: std.ArrayList(pcol.SandboxBind) = .empty;
            for (cfg.extra_binds orelse &.{}) |bind| if (!m.equal(bind.access, "rw")) try binds.append(f.c.temp(), bind);
            var lines = std.mem.tokenizeAny(u8, roots.text(), "\r\n");
            while (lines.next()) |line| {
                const path = std.mem.trim(u8, line, " \t");
                if (path.len > 0) try binds.append(f.c.temp(), .{ .path = path, .access = "rw" });
            }
            cfg.extra_binds = binds.items;
            try f.emit(if (i == 1) .{ .sandbox_save = cfg } else .{ .sandbox_test = cfg });
        }
    }
}
