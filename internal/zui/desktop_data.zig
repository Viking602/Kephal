const std = @import("std");
const root = @import("desktop.zig");
const browser = @import("desktop_browser.zig");
const shm = @import("rich").browser_shm;
const D = root.Desktop;
const Str = root.Str;
const p = root.app.protocol;
const same = root.wb.same;
const fallback = root.wb.fallback;
const Item = root.app.worker.Completion;
const SettingsProjection = struct {
    settings: struct {
        title_generator: ?p.TitleGeneratorConfig = null,
        notifications: ?p.NotificationConfig = null,
    },
};
const Slot = enum { probe, extensions, market, quota, sandbox, relay, files, log, prs, issues, board, dag, run, tern, capture, browser, bookmarks, history, downloads, provider, cli_config, git_detail, dag_nodes, sandbox_test, fetched_models };
pub const Models = struct {
    arenas: [@typeInfo(Slot).@"enum".field_names.len]?std.heap.ArenaAllocator = @splat(null),
    runtimes: []const p.RuntimeInfo = &.{},
    extensions: p.ExtensionsState = .{},
    market: []const root.settings.MarketItem = &.{},
    quotas: []const p.ProviderQuotaInfo = &.{},
    quota_requests: usize = 0,
    catalog_refresh: bool = false,
    backends: []const p.SandboxBackendOption = &.{},
    relay: ?p.RelayStatus = null,
    provider_status: Str = "",
    settings_json: ?[]u8 = null,
    settings_projection: ?std.json.Parsed(SettingsProjection) = null,
    settings_projection_dirty: bool = true,
    settings_ticket: u64 = 0,
    cli_save_ticket: ?u64 = null,
    deferred_settings_save: bool = false,
    fetch_ticket: ?u64 = null,
    fetch_id: ?[]u8 = null,
    fetched_provider: Str = "",
    fetched_models: []const p.CustomModelEntry = &.{},
    fetched_json: ?std.json.Value = null,
    sandbox_status: Str = "",
    surface: ?*browser.Surface = null,
    first_snapshot: bool = true,
    pending_terminal: bool = false,
    status_caps: CliCapabilities = .{},
    config_caps: CliCapabilities = .{},
    prefer_config_caps: bool = false,
    diffs: std.StringArrayHashMapUnmanaged([]u8) = .empty,
    pub fn deinit(m: *Models, a: std.mem.Allocator) void {
        if (m.surface) |s| s.close();
        if (m.settings_json) |bytes| a.free(bytes);
        if (m.settings_projection) |v| v.deinit();
        if (m.fetch_id) |id| a.free(id);
        for (&m.arenas) |*v| if (v.*) |*arena| arena.deinit();
        m.clearDiffs(a);
        m.diffs.deinit(a);
    }
    pub fn replaceSettingsJson(m: *Models, a: std.mem.Allocator, bytes: []u8) void {
        if (m.settings_json) |old| a.free(old);
        m.settings_json = bytes;
        m.settings_projection_dirty = true;
    }
    fn projectSettings(m: *Models, a: std.mem.Allocator, view: *root.settings.SettingsData) void {
        // Refresh once per settings revision. The frame's actions can borrow the
        // previous projection until the next frame, even across consecutive saves.
        if (m.settings_json) |raw| {
            if (m.settings_projection_dirty) {
                if (m.settings_projection) |old| old.deinit();
                m.settings_projection = p.parse(SettingsProjection, a, raw) catch null;
                m.settings_projection_dirty = false;
            }
            if (m.settings_projection) |v| {
                if (v.value.settings.title_generator) |cfg| view.settings.title_generator = cfg;
                if (v.value.settings.notifications) |cfg| view.settings.notifications = cfg;
            }
        }
        inline for (@typeInfo(p.NotificationConfig).@"struct".field_names) |name| {
            @field(view.notifications, name) = @field(view.settings.notifications, name);
        }
    }
    pub fn clearProviderDraft(m: *Models, id: Str) void {
        if (m.fetch_id) |pending| {
            if (same(pending, id)) m.fetch_ticket = null;
        }
        if (same(m.fetched_provider, id)) {
            m.fetched_provider = "";
            m.fetched_json = null;
            m.fetched_models = &.{};
        }
    }
    fn clearDiffs(m: *Models, a: std.mem.Allocator) void {
        for (m.diffs.keys(), m.diffs.values()) |k, v| {
            a.free(k);
            a.free(v);
        }
        m.diffs.clearRetainingCapacity();
    }
};
const commands = [_]root.settings.Command{
    .{ .id = "search_threads", .label = "Search threads", .zh = "搜索会话", .shortcut = "Ctrl+F" },
    .{ .id = "workspace_dock", .label = "Move workspace between right and bottom" },
    .{ .id = "dag", .label = "DAG workflow canvas" },
    .{ .id = "board", .label = "Kanban board" },
    .{ .id = "tern", .label = "Tern DAG" },
    .{ .id = "hud", .label = "Telemetry dashboard" },
    .{ .id = "chat", .label = "Chat workbench" },
};
pub fn project(d: *D) void {
    const m = &d.catalog;
    var view = root.settings.SettingsData.fromStore(&d.store);
    m.projectSettings(d.a, &view);
    view.runtimes = m.runtimes;
    view.extensions = m.extensions;
    view.market = m.market;
    view.quotas = m.quotas;
    view.sandbox_backends = m.backends;
    view.sandbox_status = m.sandbox_status;
    view.relay = m.relay;
    view.provider_status = m.provider_status;
    if (m.fetched_json != null) {
        if (view.settings.model_providers) |list| {
            for (list, 0..) |provider, i| {
                if (!same(provider.id, m.fetched_provider)) continue;
                if (d.c.temp().dupe(p.ProviderConfig, list)) |copy| {
                    copy[i].models = m.fetched_models;
                    view.settings.model_providers = copy;
                } else |_| {}
                break;
            }
        }
    }
    view.commands = &commands;
    view.restarting = d.restarting;
    view.selected_model = .{ .provider = d.prefs.value.LastProvider, .model = d.prefs.value.LastModel, .effort = d.prefs.value.LastEffort };
    const style = d.prefs.value.terminalStyle();
    view.terminal = .{ .font = style.font, .size = style.size, .cursor = style.cursor, .theme = style.theme, .cli_mode = d.prefs.value.CLIMode };
    const prefs = d.prefs.value;
    const transparency = prefs.terminalPercent("BackgroundTransparency");
    d.pane.terminal.font_size = @floatFromInt(style.size);
    d.pane.terminal.appearance = .{
        .bg_transparency = transparency orelse 0,
        .bg_transparency_set = transparency != null,
        .cursor_opacity = prefs.terminalPercent("CursorOpacity") orelse 100,
        .cursor_shape = std.meta.stringToEnum(root.workspace.terminal_view.CursorShapePref, style.cursor) orelse .program,
        .fg_color = terminalColor(prefs.terminalColor("Foreground")),
        .bg_color = terminalColor(prefs.terminalColor("Background")),
        .cursor_color = terminalColor(prefs.terminalColor("CursorColor")),
    };
    projectCliLabels(d);
    projectTerminalInfo(d);
    if (d.c.text.familyIndex("Inter") == null) view.ui_fonts = &.{ "", "Segoe UI" };
    if (d.c.text.familyIndex("Cascadia Mono") == null) view.code_fonts = &.{ "", "Consolas" };
    if (d.prefs.value.AutomationEnabled) |saved| {
        const rules: []root.settings.Rule = d.c.temp().alloc(root.settings.Rule, saved.map.count()) catch &.{};
        var it = saved.map.iterator();
        for (rules) |*row| {
            const entry = it.next().?;
            row.* = .{ .id = entry.key_ptr.*, .name = entry.key_ptr.*, .schedule = "", .enabled = entry.value_ptr.* };
        }
        view.rules = rules;
    }
    if (d.prefs.value.FavoriteModels) |map| {
        var list: std.ArrayList(root.settings.ModelChoice) = .empty;
        var it = map.map.iterator();
        while (it.next()) |entry| {
            if (!entry.value_ptr.*) continue;
            const model = std.json.parseFromSliceLeaky(root.wb.Model, d.c.temp(), entry.key_ptr.*, p.parse_options) catch continue;
            list.append(d.c.temp(), .{ .provider = model.provider, .model = model.model }) catch break;
            d.work.compose.favorites.put(d.a, root.wb.composer.modelKey(model), {}) catch break;
        }
        view.favorites = list.items;
    }
    d.modal.data = view;
    d.work.runtimes = m.runtimes;
    d.work.quotas = m.quotas;
    d.work.quotas_loading = m.quota_requests > 0;
    d.work.now_unix = @intCast(std.Io.Clock.real.now(d.io).toSeconds());
    d.studio.hud.readStore(&d.store);
    d.studio.hud.setClock(d.work.now_unix, d.c.now);
    d.work.board_count = 0;
    for (d.studio.board.cards.items) |card| if (card.column() != .done) {
        d.work.board_count += 1;
    };
    d.work.dag_count = @intFromBool(d.studio.dag.run_active);
    d.studio.board.project_id = d.store.active_project;
    d.studio.tern.capture_context = d;
    d.studio.tern.request_capture = capture;
}
fn terminalColor(rgba: ?[4]u8) ?root.ui.theme.Color {
    const channels = rgba orelse return null;
    return root.ui.theme.rgba(channels[0], channels[1], channels[2], root.ui.scene.number(channels[3]) / 255);
}

fn projectTerminalInfo(d: *D) void {
    const term = &d.pane.terminal;
    term.connecting = d.catalog.pending_terminal;
    term.exited = d.terminal_ended;
    term.cwd_hint = "";
    term.host_label = "";
    if (d.stageTerminal()) {
        if (d.activeCliTab()) |tab| {
            term.cwd_hint = tab.cwd;
            term.host_label = fallback(tab.host_label, fallback(d.work.cli_host_label, tab.host_kind));
            term.exited = term.exited or tab.exited;
        }
        return;
    }
    if (!d.terminalVisible()) return;
    const snapshot = d.store.snapshot orelse return;
    var project_id = d.store.active_project;
    for (snapshot.value.Threads orelse &.{}) |thread| if (same(thread.ID, d.store.active_thread)) {
        term.cwd_hint = thread.Worktree;
        term.host_label = thread.Title;
        project_id = fallback(project_id, thread.ProjectID);
        break;
    };
    for (snapshot.value.Projects orelse &.{}) |proj| if (same(proj.ID, project_id)) {
        term.cwd_hint = fallback(term.cwd_hint, proj.Path);
        term.host_label = fallback(term.host_label, proj.Name);
        break;
    };
}
fn capture(ptr: ?*anyopaque, id: Str) void {
    const d: *D = @ptrCast(@alignCast(ptr.?));
    d.rpc("tern.capture", .{ .block_id = id, .scrollback = true }) catch |err| d.notice(@errorName(err));
}
pub fn loadTab(d: *D, tab: root.settings.SettingsTab) !void {
    if (d.worker == null) return;
    switch (tab) {
        .agents => try d.rpc("probe", .{ .CachedOnly = true }),
        .data_storage => try d.rpc("storage.stats", null),
        .usage => {
            try d.rpc("usage.stats", null);
            try d.rpc("providers.quotas", .{});
        },
        .extensions => try d.rpc("extensions.get", .{ .include_host = true }),
        .relay => try d.rpc("relay.status", null),
        .sandbox => try d.rpc("sandbox.config.get", .{}),
        .model_providers => try d.rpc("settings.get", null),
        .cli_terminal => try d.rpc("tern.config.get", .{ .force = false }),
        else => {},
    }
}
pub fn loadStudio(d: *D) !void {
    if (d.worker == null) return;
    switch (d.work.mode) {
        .dag => {
            try d.rpc("dag.studio.get", .{});
            try d.rpc("dag.run.list", .{ .project_id = d.store.active_project, .limit = 1 });
        },
        .board => try d.rpc("board.list", .{ .project_id = d.store.active_project }),
        .tern => try refreshCli(d),
        .hud => try loadTab(d, .usage),
        else => {},
    }
}
pub fn scopeChanged(d: *D) !void {
    d.work.changes = .{};
    d.refresh_change_summary = true;
    d.catalog.clearDiffs(d.a);
    d.pane.files.nodes = &.{};
    d.work.mention_files = &.{};
    d.citation = null;
    try d.pane.files.loadDocument(.{});
    try d.pane.files.diff.setPatch("");
    d.pane.git.log = .{};
    d.pane.git.pull_requests = &.{};
    d.pane.git.issues = &.{};
    try d.studio.board.load(d.a, .{});
    try loadPane(d);
    try loadStudio(d);
}
pub fn stopTerminal(d: *D) void {
    d.terminal_ready = false;
    d.catalog.pending_terminal = false;
    d.terminal_seq = 0;
    d.terminal_pane = 0;
    d.terminal_attach_ticket = null;
    d.terminal_ended = false;
    if (d.terminal_worker) |q| {
        q.destroy();
        d.terminal_worker = null;
    }
    d.pane.terminal.close();
    d.a.free(d.terminal_target);
    d.terminal_target = "";
    d.terminal_is_cli = false;
}

fn terminalSize(d: *D) struct { Cols: u16, Rows: u16 } {
    const term = &d.pane.terminal;
    if (term.cols == 0 or term.rows == 0) return .{ .Cols = 80, .Rows = 24 };
    return .{ .Cols = term.cols, .Rows = term.rows };
}

pub fn syncTerminal(d: *D) !void {
    if (!d.terminalVisible()) return stopTerminal(d);
    const cli = d.activeCliPtyBlock();
    const target = cli orelse d.store.active_thread;
    if (target.len == 0) return stopTerminal(d);
    if (!same(d.terminal_target, target) or d.terminal_is_cli != (cli != null)) {
        if (d.terminal_target.len != 0) stopTerminal(d);
        d.terminal_target = try d.a.dupe(u8, target);
        d.terminal_is_cli = cli != null;
    }
    if (d.terminal_ready or d.catalog.pending_terminal) return;
    const size = terminalSize(d);
    if (d.pane.terminal.terminal == null) try d.pane.terminal.open("ghostty-vt.dll");
    if (d.worker == null) return;
    d.terminal_attach_ticket = if (cli != null)
        try d.submit("tern.pty.attach", .{ .block_id = target, .attachment = &d.attachment, .protocol = 1, .size = size })
    else
        try d.submit("terminal.attach", .{ .ThreadID = target, .Attachment = &d.attachment, .protocol = 1, .Reopen = true, .size = size });
    d.catalog.pending_terminal = true;
}

pub fn loadPane(d: *D) !void {
    try syncTerminal(d);
    if (!d.work.workspace_open or d.pane.tab != .browser) {
        if (d.catalog.surface) |s| {
            s.close();
            d.catalog.surface = null;
        }
    }
    if (!d.work.workspace_open) return;
    if (d.worker == null) return;
    const target = p.FileParams{ .ProjectID = d.store.active_project, .ThreadID = d.store.active_thread };
    if (target.ProjectID.len == 0 and target.ThreadID.len == 0 and d.pane.tab != .browser) return;
    switch (d.pane.tab) {
        .files => try d.rpc("files", target),
        .changes => {
            try d.rpc("changes", target);
            d.refresh_change_summary = false;
        },
        .git_log => try d.rpc("git.log", .{ .ProjectID = target.ProjectID, .ThreadID = target.ThreadID, .IncludeBranches = true }),
        .github => {
            try d.rpc("github.pr.list", target);
            try d.rpc("github.issue.list", target);
        },
        .terminal => {},
        .browser => {
            try d.rpc("browser.ensure", .{});
            try browserStatus(d);
            try d.rpc("browser.bookmarks", .{});
            try d.rpc("browser.history", .{});
            try d.rpc("browser.downloads", .{});
        },
    }
}
fn browserStatus(d: *D) !void {
    try d.rpc("browser.status", .{ .thread_id = d.store.active_thread });
}
pub fn gitHubDetail(d: *D, item: root.workspace.git_github.ItemKey) !void {
    if (d.worker == null or item.kind == .checks) return;
    try d.rpc(if (item.kind == .issues) "github.issue.detail" else "github.pr.detail", .{ .ProjectID = d.store.active_project, .ThreadID = d.store.active_thread, .Number = item.number });
}
pub const surfaceAction = browser.action;
fn subscribeTerminal(d: *D) !void {
    const json = if (d.terminal_is_cli)
        try std.json.Stringify.valueAlloc(d.a, .{ .block_id = d.terminal_target, .attachment = &d.attachment, .after = d.terminal_seq }, .{})
    else
        try std.json.Stringify.valueAlloc(d.a, .{ .ThreadID = d.terminal_target, .Attachment = &d.attachment, .after = d.terminal_seq }, .{});
    defer d.a.free(json);
    _ = try d.terminal_worker.?.subscribe(if (d.terminal_is_cli) "tern.pty.stream" else "terminal.stream", json);
}
pub fn drainTerminal(d: *D) !void {
    if (d.catalog.surface) |s| s.drain(d) catch |err| {
        s.close();
        d.catalog.surface = null;
        d.notice(@errorName(err));
    };
    const q = d.terminal_worker orelse return;
    while (q.take()) |node| {
        defer node.deinit();
        const result = node.outcome.rpc catch |err| {
            d.notice(@errorName(err));
            stopTerminal(d);
            return;
        };
        if (result.response.value.@"error") |err| {
            d.notice(err.message);
            stopTerminal(d);
            return;
        }
        const update = try result.decode(struct { frame: ?TerminalFrame = null }, d.a);
        defer update.deinit();
        if (update.value.frame) |f| {
            d.terminal_seq = f.Sequence;
            d.terminal_pane = f.Active;
            try paintTerminal(d, f);
            d.c.requestFrame();
        }
    }
}
const Style = struct { fg: u32 = 0, bg: u32 = 0, a: u8 = 0 };
const TermRow = struct { i: usize = 0, runs: ?[]const struct { x: usize = 0, t: Str = "", s: Style = .{} } = null };
const TerminalFrame = struct { Sequence: i64 = 0, BaseSequence: i64 = 0, Active: i32 = 0, Panes: ?[]const struct { ID: i32 = 0, Ended: bool = false, Cursor: struct { Row: i32 = 0, Col: i32 = 0, Visible: bool = true } = .{}, Rows: ?[]const TermRow = null } = null };
fn color(out: *std.Io.Writer, v: u32, fg: bool) !void {
    if (v == 0) return;
    const k: u8 = if (fg) 38 else 48;
    if (v <= 256) try out.print(";{d};5;{d}", .{ k, v - 1 }) else try out.print(";{d};2;{d};{d};{d}", .{ k, (v >> 16) & 255, (v >> 8) & 255, v & 255 });
}
fn paintTerminal(d: *D, frame: TerminalFrame) !void {
    var bytes: std.Io.Writer.Allocating = .init(d.a);
    defer bytes.deinit();
    const out = &bytes.writer;
    for (frame.Panes orelse &.{}) |pane| {
        if (pane.ID != frame.Active) continue;
        d.terminal_ended = pane.Ended;
        if (frame.BaseSequence == 0) try out.writeAll("\x1b[2J");
        for (pane.Rows orelse &.{}) |row| {
            try out.print("\x1b[{d};1H\x1b[0m\x1b[2K", .{row.i + 1});
            for (row.runs orelse &.{}) |run| {
                try out.print("\x1b[{d};{d}H\x1b[0", .{ row.i + 1, run.x + 1 });
                for ([_]u8{ 1, 2, 3, 4, 7, 8, 9 }, 0..) |attr, i| if (run.s.a & (@as(u8, 1) << @intCast(i)) != 0) try out.print(";{d}", .{attr});
                try color(out, run.s.fg, true);
                try color(out, run.s.bg, false);
                try out.writeByte('m');
                try out.writeAll(run.t);
            }
        }
        try out.print("\x1b[0m\x1b[{d};{d}H{s}", .{ pane.Cursor.Row + 1, pane.Cursor.Col + 1, if (pane.Cursor.Visible) "\x1b[?25h" else "\x1b[?25l" });
    }
    try d.pane.terminal.feed(bytes.written());
}
/// The store submits a cached quota request after draining a reconnect batch.
pub fn drainStore(d: *D, queue: *root.app.worker.AsyncWorker) !usize {
    d.catalog.catalog_refresh = d.store.refresh_catalog;
    const count = try d.store.drainAsyncResults(queue);
    if (d.catalog.catalog_refresh and d.store.connected and !d.store.refresh_catalog) quotaSubmitted(d);
    return count;
}

pub fn quotaSubmitted(d: *D) void {
    d.catalog.quota_requests += 1;
    d.work.quotas_loading = true;
}

pub fn completion(ctx: ?*anyopaque, node: *const Item) void {
    const d: *D = @ptrCast(@alignCast(ctx.?));
    d.catalog.catalog_refresh = d.catalog.catalog_refresh or d.store.refresh_catalog;
    if (d.messages.fetchRemove(node.ticket)) |entry| {
        const msg = entry.value.value;
        defer entry.value.deinit();
        const result = node.outcome.rpc catch null;
        if (result == null or result.?.response.value.@"error" != null) {
            d.work.compose.restore(d.a, msg.project, msg.params) catch |err| d.notice(@errorName(err));
        } else if (same(node.method, "thread.create")) {
            const thread = result.?.decode(p.Thread, d.a) catch |err| {
                d.notice(@errorName(err));
                return;
            };
            defer thread.deinit();
            var body = msg.params;
            body.ThreadID = thread.value.ID;
            d.send(msg.project, body, false) catch |err| d.notice(@errorName(err));
        }
    }
    consume(d, node) catch |err| d.notice(@errorName(err));
}
fn parse(comptime T: type, a: std.mem.Allocator, bytes: Str) !T {
    return std.json.parseFromSliceLeaky(T, a, bytes, p.parse_options);
}

pub fn refreshCli(d: *D) !void {
    if (d.worker == null) return;
    try d.rpc("tern.status", null);
    if (d.work.cli_host_label.len == 0 or d.work.cli_shell_label.len == 0) try loadTab(d, .cli_terminal);
}

const CliCapabilities = struct {
    config: p.CliTerminal = .{},
    hosts: ?[]const p.CliTerminalHostOption = null,
    shells: ?[]const p.CliShellOption = null,
    host_label: Str = "",
    shell_label: Str = "",
    default_host: Str = "",
    default_shell: Str = "",

    fn optionLabel(d: *D, direct: Str, selected: Str, options: anytype) Str {
        if (direct.len != 0) return direct;
        for (options orelse &.{}) |opt| if (same(opt.id, selected)) {
            return fallback(d.modal.local(opt.name, opt.name_zh), fallback(opt.name, opt.name_zh));
        };
        return "";
    }
    fn host(caps: CliCapabilities, d: *D) Str {
        return optionLabel(d, caps.host_label, fallback(caps.config.host, caps.default_host), caps.hosts);
    }
    fn shell(caps: CliCapabilities, d: *D) Str {
        return optionLabel(d, caps.shell_label, fallback(caps.config.shell, caps.default_shell), caps.shells);
    }
};

fn projectCliLabels(d: *D) void {
    const m = &d.catalog;
    const first = if (m.prefer_config_caps) m.config_caps else m.status_caps;
    const second = if (m.prefer_config_caps) m.status_caps else m.config_caps;
    d.work.cli_host_label = fallback(first.host(d), second.host(d));
    d.work.cli_shell_label = fallback(first.shell(d), second.shell(d));
}

const CliRow = struct {
    block_id: Str,
    parent_id: Str = "",
    title: Str = "",
    live_title: Str = "",
    agent_kind: Str = "",
    host_kind: Str = "",
    host_id: Str = "",
    host_label: Str = "",
    shell_label: Str = "",
    cwd: Str = "",
    live_cwd: Str = "",
    project_id: Str = "",
    live: bool = false,
    shown: bool = false,
    focused: bool = false,
    exited: ?i32 = null,
};

fn projectCliStatus(d: *D, a: std.mem.Allocator, bytes: Str) !void {
    const status = try parse(struct { tabs: ?[]const CliRow = null, last_spawned_block_id: Str = "", capabilities: ?CliCapabilities = null }, a, bytes);
    const rows = status.tabs orelse &.{};
    const panes = try a.alloc(root.studio.tern_dag.Pane, rows.len);
    const tabs = try a.alloc(root.wb.CliTab, rows.len);
    var focused: Str = "";
    for (rows, panes, tabs) |row, *pane, *tab| {
        const title = fallback(row.live_title, row.title);
        pane.* = .{ .id = row.block_id, .title = title, .parent_id = row.parent_id, .runtime = row.agent_kind, .status = if (row.exited != null) .exited else if (row.live) .running else .idle };
        tab.* = .{
            .block_id = row.block_id,
            .title = title,
            .agent_kind = row.agent_kind,
            .host_kind = fallback(row.host_kind, row.host_id),
            .host_label = row.host_label,
            .shell_label = row.shell_label,
            .cwd = fallback(row.live_cwd, row.cwd),
            .project_id = row.project_id,
            .live = row.live,
            .exited = row.exited != null,
        };
        if (row.focused) focused = row.block_id;
    }
    const selected = selected: {
        for ([_]Str{ d.work.active_cli_block, d.prefs.value.ActiveCLIBlockID, status.last_spawned_block_id, focused }) |id| {
            for (tabs) |tab| if (same(tab.block_id, id)) break :selected id;
        }
        break :selected if (tabs.len != 0) tabs[0].block_id else "";
    };
    try d.setActiveCliBlock(selected);
    if (tabs.len == 0) d.work.cli_composing = true;
    d.work.cli_tabs = tabs;
    d.studio.tern.panes = panes;
    d.studio.tern.focused = if (focused.len != 0) root.studio.tern_dag.paneId(focused) else null;
    d.catalog.status_caps = status.capabilities orelse .{};
    d.catalog.prefer_config_caps = false;
    projectCliLabels(d);
}

/// A discovery result is a draft. Keep manually configured models, switches and overrides.
fn discoveredModels(a: std.mem.Allocator, json: ?[]const u8, id: Str, response: std.json.Value) !std.json.Value {
    var models = response.object.get("models") orelse .null;
    if (models == .null) models = .{ .array = std.json.Array.init(a) };
    if (models != .array) return error.InvalidModels;
    const saved = try parse(struct { settings: struct { model_providers: ?[]const struct { id: Str, models: ?[]const std.json.Value = null } = null } }, a, json orelse return models);
    for (saved.settings.model_providers orelse &.{}) |provider| {
        if (!same(id, provider.id)) continue;
        for (provider.models orelse &.{}) |configured| {
            const key = configured.object.get("id") orelse continue;
            for (models.array.items) |*row| {
                const model_id = row.object.get("id") orelse continue;
                if (!same(model_id.string, key.string)) continue;
                var fields = configured.object.iterator();
                while (fields.next()) |field| try row.object.put(a, field.key_ptr.*, field.value_ptr.*);
                break;
            } else try models.array.append(configured);
        }
        break;
    }
    return models;
}
pub fn showUpdateHint(d: *D) void {
    d.noticeKind(.info, d.modal.local("Check GitHub Releases for the latest version.", "请前往 GitHub Releases 查看最新版本。"));
}

fn reportUpdateCheck(d: *D, node: *const Item) void {
    const result = node.outcome.rpc catch return showUpdateHint(d);
    if (result.response.value.@"error" != null) return showUpdateHint(d);
    const state = parse(struct { check: struct { status: Str } }, d.c.temp(), result.response.value.result.bytes) catch return showUpdateHint(d);
    const status = state.check.status;
    const message = if (same(status, "available"))
        d.modal.local("A new version is available on GitHub Releases.", "GitHub Releases 上有新版本。")
    else if (same(status, "up_to_date"))
        d.modal.local("You are on the latest version.", "已是最新版本。")
    else if (same(status, "no_releases"))
        d.modal.local("No GitHub releases have been published yet.", "GitHub 上尚未发布版本。")
    else
        return showUpdateHint(d);
    d.noticeKind(.info, message);
}

fn consume(d: *D, node: *const Item) !void {
    switch (node.outcome) {
        .events => |batch| {
            var workspace_dirty = false;
            var studio_dirty = false;
            var tern_dirty = false;
            var browser_dirty = false;
            var quota_dirty = false;
            for (batch.value orelse &.{}) |ev| {
                quota_dirty = quota_dirty or same(ev.kind, "QuotaUpdated");
                browser_dirty = browser_dirty or same(ev.kind, "browser.updated");
                studio_dirty = studio_dirty or std.ascii.startsWithIgnoreCase(ev.kind, "dag") or std.ascii.startsWithIgnoreCase(ev.kind, "board");
                tern_dirty = tern_dirty or std.ascii.startsWithIgnoreCase(ev.kind, "tern");
                workspace_dirty = workspace_dirty or same(ev.kind, "RunFinished") or same(ev.kind, "FileSaved") or same(ev.kind, "TurnChanges");
            }
            if (quota_dirty and !d.store.refresh_catalog) try d.rpc("probe", p.ProbeParams{ .CachedOnly = true });
            if (browser_dirty and d.work.workspace_open and d.pane.tab == .browser) try browserStatus(d);
            if (workspace_dirty and d.work.workspace_open and d.pane.tab != .terminal and d.pane.tab != .browser) try loadPane(d);
            if (workspace_dirty) d.refresh_change_summary = !(d.work.workspace_open and d.pane.tab == .changes);
            if (tern_dirty) try refreshCli(d);
            if (studio_dirty and !(tern_dirty and d.work.mode == .tern)) try loadStudio(d);
            return;
        },
        .connection => return,
        .pending => unreachable,
        .rpc => {},
    }
    const method = node.method;
    const m = &d.catalog;
    if (same(method, "updater.check")) return reportUpdateCheck(d, node);
    const attach = same(method, "terminal.attach") or same(method, "tern.pty.attach");
    const cli_mutation = same(method, "tern.spawn") or same(method, "tern.reopen") or same(method, "tern.close") or same(method, "tern.focus");
    // A tab can be closed and reselected while its first attach is still in flight.
    if (attach and node.ticket != d.terminal_attach_ticket) return;
    if (same(method, "providers.quotas")) {
        m.quota_requests -|= 1;
        d.work.quotas_loading = m.quota_requests > 0;
    }
    const result = node.outcome.rpc catch |err| {
        if (same(method, "settings.save") or same(method, "tern.config.save")) d.store.refresh_settings = true;
        if (same(method, "shutdown")) d.restarting = false;
        if (attach) stopTerminal(d);
        if (cli_mutation) try refreshCli(d);
        return err;
    };
    if (result.response.value.@"error") |err| {
        if (same(method, "settings.save") or same(method, "tern.config.save")) d.store.refresh_settings = true;
        if (same(method, "shutdown")) d.restarting = false;
        if (attach) stopTerminal(d);
        if (cli_mutation) try refreshCli(d);
        d.notice(err.message);
        return;
    }
    if (same(method, "shutdown")) {
        try d.ensure(true);
        return;
    }
    const bytes = result.response.value.result.bytes;
    if (same(method, "settings.get") or same(method, "settings.save")) {
        if (node.ticket < m.settings_ticket) return;
        if (m.cli_save_ticket) |cli_ticket| {
            if (same(method, "settings.get") and node.ticket > cli_ticket) {
                if (m.deferred_settings_save) return @import("desktop_actions.zig").resumeSettingsSave(d, bytes);
                m.cli_save_ticket = null;
            } else if (m.deferred_settings_save) return;
        }
        m.replaceSettingsJson(d.a, try d.a.dupe(u8, bytes));
        m.settings_ticket = node.ticket;
        if (same(method, "settings.save")) {
            // Settings saves may invalidate the daemon's cached runtime catalogs.
            try d.rpc("probe", .{});
            try d.rpc("providers.quotas", .{});
        }
        return;
    }
    if (same(method, "snapshot")) {
        if (m.first_snapshot and d.store.snapshot != null) {
            m.first_snapshot = false;
            if (d.work.cli_mode) try refreshCli(d);
            const snap = if (d.store.snapshot) |s| s.value else return;
            if (d.store.active_project.len == 0 and snap.Projects != null and snap.Projects.?.len != 0) {
                const id = snap.Projects.?[0].ID;
                const tid = for (snap.Threads orelse &.{}) |t| {
                    if (!t.Archived and same(t.ProjectID, id)) break t.ID;
                } else "";
                try d.select(id, tid);
            } else try loadPane(d);
        }
        return;
    }
    var arena = std.heap.ArenaAllocator.init(d.a);
    defer arena.deinit();
    const a = arena.allocator();
    if (same(method, "thread.create")) {
        const t = try parse(p.Thread, a, bytes);
        return d.select(t.ProjectID, t.ID);
    }
    if (same(method, "project.import") or same(method, "project.create") or same(method, "project.clone")) {
        const proj = try parse(p.Project, a, bytes);
        if (proj.ID.len != 0) try d.select(proj.ID, "");
        return;
    }
    // These results belong to the daemon, even when startup selects a different thread.
    const global = same(method, "probe") or std.mem.startsWith(u8, method, "providers.") or std.mem.startsWith(u8, method, "tern.") or attach or same(method, "terminal.stop");
    if (!global and node.ticket < d.scope_start) return;
    const slot: Slot = out: {
        if (same(method, "probe")) {
            var map = try parse(p.Map(p.RuntimeInfo), a, bytes);
            const runtimes = map.map.values();
            const params = try parse(p.ProbeParams, a, node.params_json);
            if (params.CachedOnly and runtimes.len < 5) {
                try d.rpc("probe", .{});
                if (runtimes.len < m.runtimes.len) return;
            }
            const health = try a.alloc(root.studio.hud_dashboard.Health, runtimes.len);
            for (map.map.keys(), runtimes, health) |key, *rt, *dst| {
                rt.ID = key;
                dst.* = .{ .runtime = key, .available = rt.Available };
            }
            d.studio.hud.health = health;
            m.runtimes = runtimes;
            d.work.runtimes = runtimes;
            d.modal.data.runtimes = runtimes;
            break :out .probe;
        }
        if (same(method, "tern.config.get") or same(method, "tern.config.save")) {
            if (same(method, "tern.config.save")) d.store.refresh_settings = true;
            m.config_caps = try parse(CliCapabilities, a, bytes);
            m.prefer_config_caps = true;
            projectCliLabels(d);
            break :out .cli_config;
        }
        if (same(method, "extensions.get")) {
            m.extensions = try parse(p.ExtensionsState, a, bytes);
            break :out .extensions;
        }
        if (same(method, "extensions.pi_market.search")) {
            const v = try parse(struct { packages: ?[]const root.settings.MarketItem = null }, a, bytes);
            m.market = v.packages orelse &.{};
            break :out .market;
        }
        if (std.mem.startsWith(u8, method, "relay.")) {
            m.relay = try parse(p.RelayStatus, a, bytes);
            break :out .relay;
        }
        if (same(method, "sandbox.config.get")) {
            const v = try parse(p.SandboxCapabilities, a, bytes);
            m.backends = v.backends orelse &.{};
            break :out .sandbox;
        }
        if (same(method, "providers.quotas")) {
            var q = try parse(p.ProviderQuotasResult, a, bytes);
            const quotas: []const p.ProviderQuotaInfo = if (q.providers) |*map| map.map.values() else &.{};
            const meters = try a.alloc(root.studio.hud_dashboard.Provider, quotas.len);
            for (meters, quotas) |*dst, v| dst.* = .{ .id = v.provider_id, .name = v.provider_name, .bucket = if (v.quota) |quota| (if (quota.buckets != null and quota.buckets.?.len != 0) quota.buckets.?[0] else null) else null, .note = v.balance };
            m.quotas = quotas;
            d.work.quotas = quotas;
            d.studio.hud.providers = meters;
            break :out .quota;
        }
        if (same(method, "files")) {
            const nodes = (try parse(?[]const p.FileNode, a, bytes)) orelse &.{};
            var paths: std.ArrayList(Str) = .empty;
            for (nodes) |file| if (!file.Directory and file.Path.len > 0) try paths.append(a, file.Path);
            d.pane.files.nodes = nodes;
            d.work.mention_files = paths.items;
            break :out .files;
        }
        if (same(method, "file")) {
            if (d.citation) |citation| if (node.ticket < citation.ticket) return;
            try d.pane.files.loadDocument(try parse(p.File, a, bytes));
            if (d.citation) |citation| if (node.ticket == citation.ticket) d.pane.files.revealLines(citation.first, citation.last);
            d.citation = null;
            return;
        }
        if (same(method, "file.save")) {
            const request = try parse(struct { Digest: Str = "" }, a, node.params_json);
            _ = try d.pane.files.acceptSave(request.Digest, try parse(p.File, a, bytes));
            return;
        }
        if (same(method, "changes")) {
            const changes = (try parse(?[]const p.Change, a, bytes)) orelse &.{};
            d.work.changes = .{ .files = changes.len };
            for (changes) |change| {
                d.work.changes.added += change.Added;
                d.work.changes.removed += change.Removed;
            }
            if (!d.work.workspace_open or d.pane.tab != .changes) return;
            m.clearDiffs(d.a);
            try d.pane.files.diff.setPatch("");
            for (changes) |change| try d.rpc("diff", p.FileParams{ .ProjectID = d.store.active_project, .ThreadID = d.store.active_thread, .Path = change.Path });
            return;
        }
        if (same(method, "diff")) {
            const diff = try parse(p.FileDiff, a, bytes);
            const raw = try patch(a, diff);
            {
                const val = try d.a.dupe(u8, raw);
                errdefer d.a.free(val);
                const k = try d.a.dupe(u8, diff.Path);
                errdefer d.a.free(k);
                const entry = try m.diffs.getOrPut(d.a, k);
                if (entry.found_existing) {
                    d.a.free(k);
                    d.a.free(entry.value_ptr.*);
                }
                entry.value_ptr.* = val;
            }
            try d.pane.files.diff.setPatch(try std.mem.join(a, "", m.diffs.values()));
            return;
        }
        if (same(method, "git.log")) {
            d.pane.git.log = try parse(p.GitLogResult, a, bytes);
            break :out .log;
        }
        if (same(method, "git.commit.detail")) {
            const v = try parse(struct { hash: Str = "", files: ?[]const struct { path: Str = "", old_path: Str = "" } = null }, a, bytes);
            for (v.files orelse &.{}) |f| {
                try d.rpc("git.commit.diff", .{ .ProjectID = d.store.active_project, .ThreadID = d.store.active_thread, .Hash = v.hash, .Path = f.path, .OldPath = f.old_path });
                break;
            }
            return;
        }
        if (same(method, "git.commit.diff")) {
            const req = try parse(struct { Hash: Str }, a, node.params_json);
            _ = try d.pane.git.setCommitPatch(req.Hash, try patch(a, try parse(p.FileDiff, a, bytes)));
            return;
        }
        if (same(method, "github.pr.list") or same(method, "github.issue.list")) {
            const Row = struct { Number: i64, Title: Str = "", State: Str = "", Author: Str = "", UpdatedAt: Str = "", IsDraft: bool = false };
            const v = try parse(struct { PRs: ?[]const Row = null, Issues: ?[]const Row = null }, a, bytes);
            const prs = same(method, "github.pr.list");
            const rows = (if (prs) v.PRs else v.Issues) orelse &.{};
            const items = try a.alloc(root.workspace.git_github.Item, rows.len);
            for (rows, items) |row, *dst| dst.* = .{ .number = row.Number, .title = row.Title, .author = row.Author, .updated_at = row.UpdatedAt, .status = if (row.IsDraft) .draft else if (std.ascii.eqlIgnoreCase(row.State, "closed")) .closed else if (std.ascii.eqlIgnoreCase(row.State, "merged")) .merged else .open };
            if (prs) d.pane.git.pull_requests = items else d.pane.git.issues = items;
            break :out if (prs) .prs else .issues;
        }
        if (same(method, "github.pr.detail") or same(method, "github.issue.detail")) {
            const v = try parse(struct { Number: i64, Body: Str = "", Comments: ?[]const struct { Author: Str = "", Body: Str = "" } = null, Checks: ?[]const struct { Name: Str = "", Status: Str = "", Conclusion: Str = "", Summary: Str = "" } = null }, a, bytes);
            const prs = same(method, "github.pr.detail");
            const items = if (prs) d.pane.git.pull_requests else d.pane.git.issues;
            const selected = d.pane.git.selected_item orelse return;
            if (selected.number != v.Number or (selected.kind == .pull_requests) != prs) return;
            const source = v.Comments orelse &.{};
            const comments = try a.alloc(root.workspace.git_github.Comment, source.len);
            for (comments, source) |*dst, row| dst.* = .{ .author = row.Author, .body = row.Body };
            const checks = v.Checks orelse &.{};
            const projected = try a.alloc(root.workspace.git_github.Item, checks.len);
            for (projected, checks, 0..) |*dst, row, i| dst.* = .{ .number = @intCast(i + 1), .title = row.Name, .body = row.Summary, .status = if (same(row.Conclusion, "SUCCESS")) .passed else if (same(row.Status, "COMPLETED")) .failed else .running };
            for ([_][]const root.workspace.git_github.Item{ d.pane.git.pull_requests, d.pane.git.issues }) |list| for (@constCast(list)) |*item| {
                item.body = "";
                item.comments = &.{};
            };
            d.pane.git.checks = projected;
            for (@constCast(items)) |*item| if (item.number == v.Number) {
                item.body = v.Body;
                item.comments = comments;
                break;
            };
            break :out .git_detail;
        }
        if (same(method, "board.list")) {
            try d.studio.board.load(d.a, try parse(p.BoardState, a, bytes));
            break :out .board;
        }
        if (same(method, "dag.studio.get")) {
            const v = try parse(p.DAGStudioState, a, bytes);
            try d.studio.dag.load(d.a, v.workflow);
            break :out .dag;
        }
        if (same(method, "dag.run.list")) {
            const v = try parse(struct { runs: ?[]const struct { id: Str = "", state: Str = "", summary: Str = "" } = null }, a, bytes);
            const rows = v.runs orelse &.{};
            d.studio.dag.run_active = false;
            d.studio.dag.run_id = "";
            d.studio.dag.run_summary = "";
            if (rows.len != 0) {
                const row = rows[0];
                try d.rpc("dag.run.get", .{ .run_id = row.id });
                d.studio.dag.run_id = row.id;
                d.studio.dag.run_active = same(row.state, "running") or same(row.state, "waiting");
                d.studio.dag.run_summary = row.summary;
            }
            break :out .run;
        }
        if (same(method, "dag.run.get")) {
            const v = try parse(struct { run: struct { id: Str = "" } = .{}, nodes: ?[]const struct { node_id: Str, state: Str = "", last_summary: Str = "" } = null }, a, bytes);
            if (!same(v.run.id, d.studio.dag.run_id)) return;
            const rows = v.nodes orelse &.{};
            const nodes = try a.alloc(root.studio.dag_canvas.NodeRun, rows.len);
            for (nodes, rows) |*dst, row| dst.* = .{ .node_id = row.node_id, .output = row.last_summary, .status = if (same(row.state, "running")) .active else if (same(row.state, "blocked") or same(row.state, "waiting")) .waiting else if (same(row.state, "failed")) .failed else if (same(row.state, "completed") or same(row.state, "succeeded")) .succeeded else .idle };
            d.studio.dag.runs = nodes;
            break :out .dag_nodes;
        }
        if (same(method, "sandbox.test")) {
            const v = try parse(struct { ok: bool = false, diagnostic: Str = "", message: Str = "" }, a, bytes);
            m.sandbox_status = root.wb.fallback(v.message, root.wb.fallback(v.diagnostic, if (v.ok) "Sandbox test passed" else "Sandbox test failed"));
            break :out .sandbox_test;
        }
        if (same(method, "sandbox.config.save")) {
            d.store.refresh_settings = true;
            return loadTab(d, .sandbox);
        }
        if (same(method, "codex.quota.reset") or std.mem.startsWith(u8, method, "runtime.")) return d.rpc("probe", .{ .Force = true });
        if (same(method, "tern.status")) {
            try projectCliStatus(d, a, bytes);
            break :out .tern;
        }
        if (same(method, "tern.spawn")) {
            const tab = try parse(std.json.Value, a, bytes);
            const id = if (tab == .object) tab.object.get("block_id") orelse .null else std.json.Value.null;
            if (id == .string and id.string.len != 0) {
                try d.setActiveCliBlock(id.string);
                d.work.cli_composing = false;
                d.changed();
            }
            return refreshCli(d);
        }
        if (same(method, "tern.reopen")) {
            const req = try parse(struct { block_id: Str }, a, node.params_json);
            if (d.terminal_is_cli and same(req.block_id, d.terminal_target)) stopTerminal(d);
            return refreshCli(d);
        }
        if (same(method, "tern.close") or same(method, "tern.focus") or same(method, "tern.relaunch")) return refreshCli(d);
        if (same(method, "tern.capture")) {
            const v = try parse(struct { block_id: Str, text: Str }, a, bytes);
            for (@constCast(d.studio.tern.panes)) |*pane| pane.capture = if (same(pane.id, v.block_id)) v.text else "";
            break :out .capture;
        }
        if (same(method, "browser.status")) {
            const v = try parse(shm.BrowserState, a, bytes);
            if (d.work.workspace_open and d.pane.tab == .browser and v.engine.socket_path.len != 0 and m.surface == null) {
                m.surface = try browser.Surface.open(d, v.engine.socket_path);
                d.pane.browser.last_size = null;
            }
            d.pane.browser.tabs = v.tabs orelse &.{};
            break :out .browser;
        }
        if (same(method, "browser.bookmarks")) {
            d.pane.browser.bookmarks = (try parse(?[]const shm.BrowserBookmark, a, bytes)) orelse &.{};
            break :out .bookmarks;
        }
        if (same(method, "browser.history")) {
            d.pane.browser.history = (try parse(?[]const shm.BrowserHistoryEntry, a, bytes)) orelse &.{};
            break :out .history;
        }
        if (same(method, "browser.downloads")) {
            d.pane.browser.downloads = (try parse(?[]const shm.BrowserDownload, a, bytes)) orelse &.{};
            break :out .downloads;
        }
        if (attach) {
            m.pending_terminal = false;
            d.terminal_attach_ticket = null;
            if (d.terminalVisible()) {
                errdefer stopTerminal(d);
                d.terminal_worker = try root.app.worker.AsyncWorker.createRpcOnly(d.a, d.worker.?.client, D.wake, d.window);
                d.terminal_ready = true;
                try subscribeTerminal(d);
                const size = terminalSize(d);
                try @import("desktop_actions.zig").workspaceAction(d, .{ .terminal_resize = .{ .cols = size.Cols, .rows = size.Rows } });
            }
            return;
        }
        if (same(method, "terminal.stop")) {
            const req = try parse(struct { ThreadID: Str }, a, node.params_json);
            if (d.activeCliPtyBlock() != null or !d.terminalVisible() or !same(d.store.active_thread, req.ThreadID)) return;
            if (d.terminal_attach_ticket) |ticket| if (ticket > node.ticket) return;
            stopTerminal(d);
            return syncTerminal(d);
        }
        if (same(method, "providers.test_connection") or same(method, "providers.fetch_models")) {
            if (same(method, "providers.test_connection")) {
                const v = try parse(p.TestProviderConnectionResult, a, bytes);
                m.provider_status = if (v.ok) try std.fmt.allocPrint(a, "Connected · {d} ms", .{v.latency_ms}) else v.@"error";
            } else {
                if (node.ticket != m.fetch_ticket) return;
                const v = try parse(p.FetchProviderModelsResult, a, bytes);
                if (v.@"error".len != 0) {
                    m.provider_status = v.@"error";
                } else {
                    const id = try a.dupe(u8, m.fetch_id.?);
                    const raw = try discoveredModels(a, m.settings_json, id, try parse(std.json.Value, a, bytes));
                    const models = try std.json.parseFromValueLeaky([]const p.CustomModelEntry, a, raw, p.parse_options);
                    const status = try std.fmt.allocPrint(a, "{d} models available", .{models.len});
                    m.fetched_provider = id;
                    m.fetched_json = raw;
                    m.fetched_models = models;
                    m.provider_status = status;
                    break :out .fetched_models;
                }
            }
            break :out .provider;
        }
        if (same(method, "storage.maintain")) return d.rpc("storage.stats", null);
        if (std.mem.startsWith(u8, method, "board.") or std.mem.startsWith(u8, method, "dag.")) return loadStudio(d);
        if (std.mem.startsWith(u8, method, "git") or same(method, "file.save")) return loadPane(d);
        if (std.mem.startsWith(u8, method, "browser.") and !same(method, "browser.ensure")) return browserStatus(d);
        return;
    };
    const dest = &m.arenas[@backingInt(slot)];
    if (dest.*) |*old| old.deinit();
    dest.* = arena;
    arena = .init(d.a);
    if (slot == .tern and d.work.cli_mode) try syncTerminal(d);
}
fn patch(a: std.mem.Allocator, v: p.FileDiff) !Str {
    var result: std.Io.Writer.Allocating = .init(a);
    const out = &result.writer;
    try out.print("--- a/{s}\n+++ b/{s}\n", .{ v.Path, v.Path });
    const before = std.mem.trimEnd(u8, v.Before, "\n");
    const after = std.mem.trimEnd(u8, v.After, "\n");
    const old_count = if (before.len == 0) 0 else std.mem.count(u8, before, "\n") + 1;
    const new_count = if (after.len == 0) 0 else std.mem.count(u8, after, "\n") + 1;
    try out.print("@@ -1,{d} +1,{d} @@\n", .{ old_count, new_count });
    for ([_]Str{ before, after }, [_]u8{ '-', '+' }) |lines, sign| {
        if (lines.len == 0) continue;
        var it = std.mem.splitScalar(u8, lines, '\n');
        while (it.next()) |line| try out.print("{c}{s}\n", .{ sign, line });
    }
    return result.written();
}
