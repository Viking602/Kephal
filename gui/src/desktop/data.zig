const std = @import("std");
const builtin = @import("builtin");
const root = @import("desktop.zig");
const browser = @import("browser.zig");
const provider_sync = @import("provider_sync.zig");
const bots = @import("bot.zig");
const rich = @import("rich");
const shm = rich.browser_shm;
const D = root.Desktop;
const agentic = @import("agenticfs.zig");
const Str = root.Str;
const p = root.app.protocol;
const same = root.wb.same;
const fallback = root.wb.fallback;
const Item = root.app.worker.Completion;
const hub = root.workspace.git_github;
const SettingsProjection = struct {
    settings: struct {
        title_generator: ?p.TitleGeneratorConfig = null,
        notifications: ?p.NotificationConfig = null,
        jev: ?p.JevConfig = null,
    },
};
const Slot = enum {
    probe,
    extensions,
    market,
    quota,
    sandbox,
    relay,
    files,
    changes,
    log,
    prs,
    issues,
    board,
    dag,
    run,
    cli_status,
    browser,
    bookmarks,
    history,
    downloads,
    provider,
    cli_config,
    git_detail,
    commit_detail,
    dag_nodes,
    sandbox_test,
    fetched_models,
    updater,
    computer,
    computer_install,
    computer_tools,
    auth_jobs,
    install_status,
    provider_oauth,
    pi_compat,
    skill_content,
    branches,
    dag_runs,
    pr_detail,
    check_logs,
    reviews,
    magpie,
    mcp_probe,
    hook_test,
    codex_reset,
    quota_err,
    storage_maintain,
    subagent_timeline,
    agentic_status,
};
/// Keep paths as typed values throughout a scan. A ticket identifies one
/// attempt, even when the user changes skill settings and rescans the same tree.
pub const RuntimeCommands = struct {
    const Scope = p.RuntimeCommandsParams;
    const Scan = struct {
        scope: Scope,
        arena: std.heap.ArenaAllocator,
        ticket: u64,
        commands: []const p.AgentCommand = &.{},

        fn replace(slot: *?Scan, next: ?Scan) void {
            if (slot.*) |*prev| prev.arena.deinit();
            slot.* = next;
        }

        fn matches(slot: ?Scan, scope: Scope) bool {
            const scan = slot orelse return false;
            return same(scope.Runtime, scan.scope.Runtime) and sameLocation(scope, scan.scope);
        }
    };

    loaded: ?Scan = null,
    pending: ?Scan = null,
    failed: ?Scan = null,
    retry_at: f64 = 0,

    fn sameLocation(a: Scope, b: Scope) bool {
        return same(a.Worktree, b.Worktree) and same(a.ProjectPath, b.ProjectPath);
    }

    fn request(rc: *RuntimeCommands, d: *D, scope: Scope) !void {
        if (Scan.matches(rc.loaded, scope) or Scan.matches(rc.pending, scope)) return;
        if (Scan.matches(rc.failed, scope) and d.c.now < rc.retry_at) return;
        var arena = std.heap.ArenaAllocator.init(d.a);
        errdefer arena.deinit();
        const a = arena.allocator();
        const owned = Scope{
            .Runtime = try a.dupe(u8, scope.Runtime),
            .Worktree = try a.dupe(u8, scope.Worktree),
            .ProjectPath = try a.dupe(u8, scope.ProjectPath),
        };
        const ticket = try d.submit("runtime.commands", owned);
        Scan.replace(&rc.pending, .{ .scope = owned, .arena = arena, .ticket = ticket });
    }

    fn finish(rc: *RuntimeCommands, node: *const Item, now: f64) bool {
        var scan = rc.pending orelse return false;
        if (node.ticket != scan.ticket) return false;
        rc.pending = null;
        scan.commands = blk: {
            const res = node.outcome.rpc catch break :blk null;
            if (res.response.value.@"error" != null) break :blk null;
            break :blk (parse(?[]const p.AgentCommand, scan.arena.allocator(), res.response.value.result.bytes) catch break :blk null) orelse &.{};
        } orelse {
            Scan.replace(&rc.failed, scan);
            rc.retry_at = now + 5;
            return false;
        };
        Scan.replace(&rc.failed, null);
        Scan.replace(&rc.loaded, scan);
        return true;
    }

    pub fn deinit(rc: *RuntimeCommands) void {
        Scan.replace(&rc.pending, null);
        Scan.replace(&rc.failed, null);
        Scan.replace(&rc.loaded, null);
    }
};

pub const Models = struct {
    runtime_commands: RuntimeCommands = .{},
    /// The app language last sent to the browser engine.
    browser_language: ?root.workspace.Language = null,
    // The daemon returns every open tab. Keep the full snapshot in Slot.browser
    // and expose only records owned by this project to the dock and input path.
    browser_tabs: []const shm.BrowserTabRecord = &.{},
    project_tabs: std.ArrayList(shm.BrowserTabRecord) = .empty,
    revealed_handoff: ?u64 = null,
    browser_watch: u64 = 0,
    browser_reveal: ?p.BrowserReveal = null,
    last_browser_reveal: u64 = 0,
    /// Memory of the browser.site_data reply in d.pane.browser.site_data.
    site_data_arena: ?std.heap.ArenaAllocator = null,
    arenas: [@typeInfo(Slot).@"enum".field_names.len]?std.heap.ArenaAllocator = @splat(null),
    status_bytes: [@typeInfo(Slot).@"enum".field_names.len]?Str = @splat(null),
    runtimes: []const p.RuntimeInfo = &.{},
    extensions: p.ExtensionsState = .{},
    extensions_ticket: u64 = 0,
    extensions_save_ticket: ?u64 = null,
    extensions_preview: ?p.ExtensionsState = null,
    market: []const root.settings.MarketItem = &.{},
    quotas: []const p.ProviderQuotaInfo = &.{},
    quota_requests: usize = 0,
    manual_quota_pending: usize = 0,
    manual_quota_had_error: bool = false,
    quotas_refresh_error: Str = "",
    quotas_refresh_ok: bool = false,
    catalog_refresh: bool = false,
    backends: []const p.SandboxBackendOption = &.{},
    sandbox_policy_preview: Str = "",
    tailnet: @import("tailnet.zig").Model = .{},
    relay: ?p.RelayStatus = null,
    provider_status: Str = "",
    provider_syncs: root.settings.ProviderSync.Map = .empty,
    settings_json: ?[]u8 = null,
    settings_projection: ?std.json.Parsed(SettingsProjection) = null,
    settings_projection_dirty: bool = true,
    store_projection_revision: ?u64 = null,
    terminal_info_revision: ?u64 = null,
    terminal_cwd: Str = "",
    terminal_label: Str = "",
    store_projection: root.settings.SettingsData = .{},
    projected_providers: std.ArrayList(p.ProviderConfig) = .empty,
    thread_runs: std.ArrayList(p.Run) = .empty,
    rules: std.ArrayList(root.settings.Rule) = .empty,
    rules_dirty: bool = true,
    favorites_arena: ?std.heap.ArenaAllocator = null,
    favorites: []const root.settings.ModelChoice = &.{},
    favorites_dirty: bool = true,
    settings_ticket: u64 = 0,
    cli_save_ticket: ?u64 = null,
    /// Ticket of the latest gated `cli.status` request. While non-null, `syncTerminal`
    /// waits for a `cli.status` completion with `ticket >= cli_status_pending_ticket`.
    cli_status_pending_ticket: ?u64 = null,
    deferred_settings_save: bool = false,
    fetch_ticket: ?u64 = null,
    fetch_id: ?[]u8 = null,
    fetched_provider: Str = "",
    fetched_models: []const p.CustomModelEntry = &.{},
    fetched_json: ?std.json.Value = null,
    model_refresh_ticket: ?u64 = null,
    sandbox_status: Str = "",
    sandbox_test_result: ?p.SandboxTestResult = null,
    updater: ?p.AppUpdateState = null,
    computer: ?p.ComputerState = null,
    computer_ticket: u64 = 0,
    computer_install: ?p.ComputerInstallJob = null,
    computer_install_ticket: u64 = 0,
    computer_poll: ?u64 = null,
    computer_poll_at: f64 = 0,
    computer_tools: []const Str = &.{},
    auth_jobs: []const p.AuthJob = &.{},
    auth_ticket: u64 = 0,
    install_status: ?p.InstallStatusResponse = null,
    install_ticket: u64 = 0,
    install_poll: ?u64 = null,
    install_poll_at: f64 = 0,
    auth_poll: ?u64 = null,
    auth_poll_at: f64 = 0,
    probe_ticket: u64 = 0,
    missing_models_probe: ?u64 = null,
    provider_oauth: []const p.ProviderOAuthStatus = &.{},
    fingerprint_jobs: root.settings.FingerprintJob.Map = .empty,
    pi_compat_target: Str = "",
    pi_compat: ?p.PiCompatReport = null,
    skill_editor_key: Str = "",
    skill_editor_content: Str = "",
    mcp_probe_key: Str = "",
    mcp_probe_status: Str = "",
    mcp_probe_ok: ?bool = null,
    hook_test_key: Str = "",
    hook_test_status: Str = "",
    hook_test_ok: ?bool = null,
    magpie_status: Str = "",
    magpie_base_url: Str = "",
    codex_reset_busy: bool = false,
    codex_reset_error: Str = "",
    storage_maintaining: bool = false,
    storage_maintain_status: Str = "",
    storage_maintain_ok: ?bool = null,
    branches: []const p.GitBranchInfo = &.{},
    branch_head: ?p.GitHead = null,
    worktree_scope_start: u64 = 0,
    branch_ticket: u64 = 0,
    branches_dirty: bool = true,
    branches_loading: bool = false,
    dag_runs: []const p.DAGRunRecord = &.{},
    pr_detail: ?p.GitHubPRDetail = null,
    check_logs: []const p.GitHubCheckLogResult = &.{},
    reviews: []const p.Review = &.{},
    surface: ?*browser.Surface = null,
    browser_recovery: browser.Recovery = .{},
    first_snapshot: bool = true,
    pending_terminal: bool = false,
    status_caps: CliCapabilities = .{},
    config_caps: CliCapabilities = .{},
    prefer_config_caps: bool = false,
    diffs: std.StringArrayHashMapUnmanaged([]u8) = .empty,
    commit_hash: ?[]u8 = null,
    commit_diffs: std.StringArrayHashMapUnmanaged([]u8) = .empty,
    subagent_timeline_thread: []u8 = &.{},
    subagent_timeline_dirty: bool = false,
    subagent_ticket: ?u64 = null,
    subagent_native_run: []u8 = &.{},
    subagent_bytes: ?u64 = null,
    subagent_gap: ?struct { before: i64, revision: u64 } = null,
    subagent_refresh_at: f64 = 0,
    pub fn deinit(m: *Models, a: std.mem.Allocator) void {
        m.tailnet.deinit(a);
        if (m.surface) |s| s.close();
        m.project_tabs.deinit(a);
        m.projected_providers.deinit(a);
        m.thread_runs.deinit(a);
        m.rules.deinit(a);
        if (m.favorites_arena) |*arena| arena.deinit();
        m.runtime_commands.deinit();
        if (m.site_data_arena) |*ar| ar.deinit();
        if (m.settings_json) |bytes| a.free(bytes);
        if (m.settings_projection) |v| v.deinit();
        if (m.fetch_id) |id| a.free(id);
        for (m.provider_syncs.keys()) |id| a.free(id);
        m.provider_syncs.deinit(a);
        var jobs = m.fingerprint_jobs.valueIterator();
        while (jobs.next()) |job| job.deinit();
        m.fingerprint_jobs.deinit(a);
        if (m.commit_hash) |h| a.free(h);
        if (m.subagent_timeline_thread.len > 0) a.free(m.subagent_timeline_thread);
        if (m.subagent_native_run.len > 0) a.free(m.subagent_native_run);
        for (&m.arenas) |*v| if (v.*) |*arena| arena.deinit();
        m.clearDiffs(a);
        m.clearCommitDiffs(a);
        m.diffs.deinit(a);
        m.commit_diffs.deinit(a);
    }
    pub fn clearCommitDiffs(m: *Models, a: std.mem.Allocator) void {
        for (m.commit_diffs.keys(), m.commit_diffs.values()) |k, v| {
            a.free(k);
            a.free(v);
        }
        m.commit_diffs.clearRetainingCapacity();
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
                if (v.value.settings.jev) |cfg| view.settings.jev = cfg;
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
            m.store_projection_revision = null;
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
    .{ .id = "new_bot", .label = "New bot", .zh = "新建 Bot" },
    .{ .id = "hud", .label = "Telemetry dashboard" },
    .{ .id = "chat", .label = "Chat workbench" },
};
pub const ThreadTarget = struct { runtime: Str, model: Str, provider: Str, effort: Str };

fn withProjectDefaults(last: ThreadTarget, pr: p.Project) ThreadTarget {
    const rt = p.canonicalRuntimeId(pr.DefaultRuntime);
    if (rt.len == 0 and pr.DefaultModel.len == 0) {
        var next = last;
        next.effort = fallback(pr.DefaultEffort, last.effort);
        return next;
    }
    // A provider remembered for a different project must not qualify this model.
    return .{ .runtime = fallback(rt, last.runtime), .model = pr.DefaultModel, .provider = "", .effort = pr.DefaultEffort };
}

pub fn newThreadDefaults(d: *D, id: Str) ThreadTarget {
    const pref = d.prefs.value;
    const last: ThreadTarget = .{ .runtime = p.canonicalRuntimeId(pref.LastRuntime), .model = pref.LastModel, .provider = pref.LastProvider, .effort = pref.LastEffort };
    if (id.len > 0) if (d.store.snapshot) |snap| {
        for (snap.value.Projects orelse &.{}) |pr| if (same(pr.ID, id)) return withProjectDefaults(last, pr);
    };
    return last;
}

test "new thread project defaults take precedence without leaking the last provider" {
    const last: ThreadTarget = .{ .runtime = "pi", .model = "one", .provider = "custom", .effort = "low" };
    try std.testing.expectEqualDeep(last, withProjectDefaults(last, .{}));
    const project_target = withProjectDefaults(last, .{ .DefaultRuntime = "codex", .DefaultModel = "two", .DefaultEffort = "high" });
    try std.testing.expectEqualDeep(ThreadTarget{ .runtime = "codex", .model = "two", .provider = "", .effort = "high" }, project_target);
}

pub fn project(d: *D) void {
    const m = &d.catalog;
    const store_changed = m.store_projection_revision != d.store.dirty_any;
    if (store_changed) {
        m.store_projection = root.settings.SettingsData.fromStore(&d.store);
        if (m.fetched_json != null) {
            if (m.store_projection.settings.model_providers) |list| {
                for (list, 0..) |provider, i| {
                    if (!same(provider.id, m.fetched_provider)) continue;
                    m.projected_providers.clearRetainingCapacity();
                    m.projected_providers.appendSlice(d.a, list) catch break;
                    m.projected_providers.items[i].models = m.fetched_models;
                    m.store_projection.settings.model_providers = m.projected_providers.items;
                    break;
                }
            }
        }
        m.store_projection_revision = d.store.dirty_any;
    }
    var view = m.store_projection;
    m.projectSettings(d.a, &view);
    view.runtimes = m.runtimes;
    view.extensions = m.extensions_preview orelse m.extensions;
    view.market = m.market;
    view.quotas = m.quotas;
    view.sandbox_backends = m.backends;
    view.sandbox_status = m.sandbox_status;
    view.sandbox_test_result = m.sandbox_test_result;
    view.sandbox_policy_preview = m.sandbox_policy_preview;
    view.tailnet = m.tailnet.view();
    d.work.machines = m.tailnet.machines(d.c.now);
    view.relay = m.relay;
    view.provider_status = m.provider_status;
    view.provider_syncs = &m.provider_syncs;
    view.updater = m.updater;
    view.computer = m.computer;
    if (m.computer_install) |job| {
        if (view.computer == null) view.computer = .{ .config = view.settings.computer_use };
        view.computer.?.install = job;
    }
    view.computer_tools = m.computer_tools;
    view.computer_tools_count = m.computer_tools.len;
    view.auth_jobs = m.auth_jobs;
    view.install_status = m.install_status;
    view.provider_oauth = m.provider_oauth;
    view.fingerprint_jobs = &m.fingerprint_jobs;
    view.magpie_status = m.magpie_status;
    view.magpie_base_url = m.magpie_base_url;
    view.fetched_models = m.fetched_models;
    view.fetched_provider_id = m.fetched_provider;
    view.skill_editor_key = m.skill_editor_key;
    view.skill_editor_content = m.skill_editor_content;
    view.mcp_probe_key = m.mcp_probe_key;
    view.mcp_probe_status = m.mcp_probe_status;
    view.mcp_probe_ok = m.mcp_probe_ok;
    view.hook_test_key = m.hook_test_key;
    view.hook_test_status = m.hook_test_status;
    view.hook_test_ok = m.hook_test_ok;
    view.pi_compat_target = m.pi_compat_target;
    view.pi_compat = m.pi_compat;
    view.codex_reset_busy = m.codex_reset_busy;
    view.codex_reset_error = m.codex_reset_error;
    view.quotas_loading = m.manual_quota_pending > 0;
    view.quotas_refresh_error = m.quotas_refresh_error;
    view.quotas_refresh_ok = !view.quotas_loading and m.quotas_refresh_ok and m.quotas_refresh_error.len == 0;
    view.reduce_transparency = d.prefs.value.ReduceTransparency;
    view.custom_wallpapers = d.custom_wallpapers;
    if (d.store.daemon) |info| view.active_jobs = info.value.ActiveDAGRuns + info.value.ActiveRuns;
    view.commands = &commands;
    const restart_busy = d.restart_phase != .idle;
    view.restarting = restart_busy;
    view.storage_maintaining = m.storage_maintaining;
    view.storage_maintain_status = m.storage_maintain_status;
    view.storage_maintain_ok = m.storage_maintain_ok;
    view.selected_model = .{ .provider = d.prefs.value.LastProvider, .model = d.prefs.value.LastModel, .effort = d.prefs.value.LastEffort };
    const style = d.prefs.value.terminalStyle();
    view.terminal = .{ .font = style.font, .size = style.size, .cursor = style.cursor, .theme = style.theme };
    const prefs = d.prefs.value;
    const transparency = prefs.terminalPercent("BackgroundTransparency");
    const pref_size: f32 = @floatFromInt(style.size);
    if (d.pane.terminal.pref_font_size != pref_size) {
        d.pane.terminal.pref_font_size = pref_size;
        d.pane.terminal.font_size = pref_size;
    }
    const term_dark = d.c.palette.dark;
    const raw_bg = prefs.terminalModeColor("Background", term_dark);
    const raw_fg = prefs.terminalModeColor("Foreground", term_dark);
    const raw_cur = prefs.terminalModeColor("CursorColor", term_dark);
    var bg_opt = if (raw_bg) |mc| terminalColor(mc.rgba) else null;
    var fg_opt = if (raw_fg) |mc| terminalColor(mc.rgba) else null;
    var cur_opt = if (raw_cur) |mc| terminalColor(mc.rgba) else null;
    if (!term_dark) {
        const theme_bg = root.ui.theme.withAlpha(d.c.palette.terminal_bg, 1);
        const theme_fg = root.ui.theme.withAlpha(d.c.palette.terminal_fg, 1);
        if (bg_opt) |bg| {
            if (!raw_bg.?.explicit_mode and fg_opt == null and root.ui.theme.contrastRatio(theme_fg, bg) < 2.5) bg_opt = null;
        }
        const eff_bg = root.ui.theme.withAlpha(bg_opt orelse theme_bg, 1);
        if (fg_opt) |fg| {
            if (!raw_fg.?.explicit_mode and bg_opt == null and root.ui.theme.contrastRatio(fg, eff_bg) < 2.5) fg_opt = null;
        }
        if (cur_opt) |cur| {
            if (!raw_cur.?.explicit_mode and root.ui.theme.contrastRatio(cur, eff_bg) < 2.2) cur_opt = null;
        }
    }
    var ansi_colors: [16]?root.ui.theme.Color = @splat(null);
    for (prefs.terminalModeAnsi(term_dark), 0..) |rgb_opt, i| {
        if (rgb_opt) |rgb| ansi_colors[i] = root.ui.theme.rgb(rgb[0], rgb[1], rgb[2]);
    }
    const cur_opacity = prefs.terminalPercent("CursorOpacity");
    d.pane.terminal.appearance = .{
        .font_family = style.font,
        .bg_transparency = transparency orelse 0,
        .bg_transparency_set = transparency != null,
        .cursor_opacity = cur_opacity orelse 100,
        .cursor_opacity_set = cur_opacity != null,
        .cursor_shape = std.meta.stringToEnum(root.workspace.terminal_view.CursorShapePref, style.cursor) orelse .program,
        .fg_color = fg_opt,
        .bg_color = bg_opt,
        .cursor_color = cur_opt,
        .ansi = ansi_colors,
    };
    projectCliLabels(d);
    projectTerminalInfo(d);
    if (d.os_fonts.len > 0) {
        view.ui_fonts = d.os_fonts;
        view.code_fonts = d.os_fonts;
    }
    if (d.prefs.value.AutomationEnabled) |saved| {
        if (m.rules_dirty) {
            m.rules.clearRetainingCapacity();
            if (m.rules.ensureTotalCapacity(d.a, saved.map.count())) {
                var it = saved.map.iterator();
                while (it.next()) |entry| m.rules.appendAssumeCapacity(.{
                    .id = entry.key_ptr.*,
                    .name = entry.key_ptr.*,
                    .schedule = "",
                    .enabled = entry.value_ptr.*,
                });
                m.rules_dirty = false;
            } else |_| {}
        }
        view.rules = m.rules.items;
    }
    if (m.favorites_dirty) {
        // Model strings in the JSON object keys need their own lifetime.
        var arena = std.heap.ArenaAllocator.init(d.a);
        const a = arena.allocator();
        var list: std.ArrayList(root.settings.ModelChoice) = .empty;
        if (d.prefs.value.FavoriteModels) |map| {
            var it = map.map.iterator();
            while (it.next()) |entry| {
                if (!entry.value_ptr.*) continue;
                const model = std.json.parseFromSliceLeaky(root.wb.Model, a, entry.key_ptr.*, p.parse_options) catch continue;
                list.append(a, .{ .provider = model.provider, .model = model.model }) catch break;
                d.work.compose.favorites.put(d.a, root.wb.composer.modelKey(model), {}) catch break;
            }
        }
        if (m.favorites_arena) |*old| old.deinit();
        m.favorites_arena = arena;
        m.favorites = list.items;
        m.favorites_dirty = false;
    }
    view.favorites = m.favorites;
    d.modal.data = view;
    const target = newThreadDefaults(d, if (d.store.active_thread.len == 0) d.store.active_project else "");
    d.work.last_runtime = target.runtime;
    d.work.last_model = target.model;
    d.work.last_provider = target.provider;
    d.work.last_effort = target.effort;
    d.work.runtimes = m.runtimes;
    d.work.provider_oauth = m.provider_oauth;
    d.work.quotas = m.quotas;
    d.work.quotas_loading = m.manual_quota_pending > 0;
    d.work.dag_runs = m.dag_runs;
    d.work.update_state = m.updater;
    d.work.restarting = restart_busy;
    d.work.branches = m.branches;
    d.work.branch_head = m.branch_head;
    d.work.branches_loading = m.branches_loading;
    d.work.now_unix = @intCast(std.Io.Clock.real.now(d.io).toSeconds());
    d.pane.browser.now_unix = d.work.now_unix;
    if (store_changed) if (d.store.snapshot) |snap| {
        m.thread_runs.clearRetainingCapacity();
        for (snap.value.Runs orelse &.{}) |run| {
            if (d.store.active_thread.len == 0 or same(run.ThreadID, d.store.active_thread)) {
                m.thread_runs.append(d.a, run) catch break;
            }
        }
        d.pane.runs = m.thread_runs.items;
        d.pane.browser_threads = snap.value.Threads orelse &.{};
        d.pane.tasks = snap.value.Tasks orelse &.{};
        d.studio.board.tasks = snap.value.Tasks orelse &.{};
        var needs_reconcile = false;
        for (snap.value.Tasks orelse &.{}) |task| {
            if (same(task.State, "needs_reconcile") and (same(task.SourceThreadID, d.store.active_thread) or same(task.WorkerThreadID, d.store.active_thread))) {
                needs_reconcile = true;
                break;
            }
        }
        d.work.needs_reconcile = needs_reconcile;
    };
    d.pane.reviews = m.reviews;
    d.studio.board.reviews = m.reviews;
    d.pane.git.pr_detail = m.pr_detail;
    d.pane.git.check_logs = m.check_logs;
    d.studio.dag.run_history = m.dag_runs;
    d.studio.dag.runtimes = m.runtimes;
    d.studio.dag.providers = if (d.store.settings) |v| v.value.settings.model_providers orelse &.{} else &.{};
    d.studio.dag.jev_dag_enabled = p.hasConfiguredJevProvider(d.studio.dag.providers) and d.modal.data.settings.jev.dag_judge_enabled;
    d.studio.host_connected = d.store.connected;
    if (store_changed) d.studio.hud.readStore(&d.store);
    d.studio.hud.setClock(d.work.now_unix, d.c.now);
    d.work.board_count = 0;
    for (d.studio.board.cards.items) |card| if (card.column() != .done) {
        d.work.board_count += 1;
    };
    d.work.dag_count = @intFromBool(d.studio.dag.run_active);
    d.studio.board.project_id = d.store.active_project;
    syncBrowserVisibility(d);
    syncBrowserLanguage(d);
    projectRuntimeCommands(d);
}

/// Go writePrefs + "browser.sync_language": a running engine gets the new app
/// language. The first language seen is the one the engine started with.
fn syncBrowserLanguage(d: *D) void {
    if (!d.store.connected) return;
    const m = &d.catalog;
    const lang = d.pane.browser.language;
    const prev = m.browser_language orelse {
        m.browser_language = lang;
        return;
    };
    if (prev == lang) return;
    d.rpc("browser.sync_language", .{ .language = if (lang == .zh_CN) "zh-CN" else "en" }) catch return;
    m.browser_language = lang;
}

pub fn loadRuntimeCommands(d: *D, runtime: Str) !void {
    if (d.catalog.extensions_preview == null)
        try d.catalog.runtime_commands.request(d, commandScope(d, runtime));
}

pub fn invalidateRuntimeCommands(d: *D) void {
    d.work.runtime_commands = &.{};
    d.work.runtime_commands_runtime = "";
    d.catalog.runtime_commands.deinit();
}

/// Reflect a switch in the next frame. Consecutive edits use this copy while
/// the daemon is still scanning the first save. Its storage lives exactly as
/// long as the current extensions response, including the borrowed metadata.
pub fn previewExtensionSave(d: *D, ticket: u64, settings: p.ExtensionSettings) !void {
    const m = &d.catalog;
    m.extensions_ticket = ticket;
    m.extensions_save_ticket = ticket;
    invalidateRuntimeCommands(d);
    const arena = if (m.arenas[@backingInt(Slot.extensions)]) |*slot| slot else return;
    const a = arena.allocator();
    const raw = try std.json.Stringify.valueAlloc(a, settings, .{ .emit_null_optional_fields = false });
    var next = m.extensions;
    next.settings = try parse(p.ExtensionSettings, a, raw);
    if (next.skills) |items| {
        const copy = try a.dupe(p.SkillItem, items);
        for (copy) |*sk| {
            if (std.mem.startsWith(u8, sk.key, "managed:")) {
                for (next.settings.managed_skills orelse &.{}) |managed| {
                    if (!std.ascii.eqlIgnoreCase(managed.id, sk.key["managed:".len..])) continue;
                    sk.enabled = managed.enabled;
                    sk.runtimes = managed.runtimes;
                    break;
                }
            } else if (std.mem.startsWith(u8, sk.key, "shared:") or std.mem.startsWith(u8, sk.key, "project:")) {
                const overrides = next.settings.shared_skill_overrides orelse p.Map(p.ExtensionOverride){};
                const ov = overrides.map.get(sk.key) orelse p.ExtensionOverride{};
                sk.enabled = !ov.disabled;
                sk.runtimes = ov.runtimes;
            }
        }
        next.skills = copy;
    }
    m.extensions_preview = next;
    d.c.requestFrame();
}

/// Stores the runtime.commands reply when it answers the pending key. A
/// failed reply keeps the probed commands and allows a new try after 5 s.
fn runtimeCommandsReply(d: *D, node: *const Item) void {
    if (d.catalog.runtime_commands.finish(node, d.c.now)) {
        projectRuntimeCommands(d);
        d.c.requestFrame();
    }
}

/// Stores the browser.site_data reply for the site popover. A failed reply
/// leaves no data, so the popover says the data is unavailable.
fn siteDataReply(d: *D, node: *const Item) void {
    const b = &d.pane.browser;
    const m = &d.catalog;
    b.site_data_loading = false;
    d.c.requestFrame();
    var arena = std.heap.ArenaAllocator.init(d.a);
    var keep = false;
    defer if (!keep) arena.deinit();
    const a = arena.allocator();
    const P = struct { tab_id: u64 = 0 };
    const params = std.json.parseFromSliceLeaky(P, a, node.params_json, .{ .ignore_unknown_fields = true }) catch return;
    b.site_data_tab = params.tab_id;
    b.site_data = null;
    const result = node.outcome.rpc catch return;
    if (result.response.value.@"error" != null) return;
    const data = parse(shm.BrowserSiteData, a, result.response.value.result.bytes) catch return;
    if (m.site_data_arena) |*old| old.deinit();
    m.site_data_arena = arena;
    keep = true;
    b.site_data = data;
}

fn commandScope(d: *const D, runtime: Str) RuntimeCommands.Scope {
    var scope = RuntimeCommands.Scope{ .Runtime = runtime };
    if (d.store.snapshot) |snap| {
        for (snap.value.Threads orelse &.{}) |th| if (same(th.ID, d.store.active_thread)) {
            scope.Worktree = th.Worktree;
            break;
        };
        for (snap.value.Projects orelse &.{}) |pr| if (same(pr.ID, d.store.active_project)) {
            scope.ProjectPath = pr.Path;
            break;
        };
    }
    return scope;
}

fn projectRuntimeCommands(d: *D) void {
    if (d.catalog.runtime_commands.loaded) |scan| {
        if (RuntimeCommands.sameLocation(commandScope(d, ""), scan.scope)) {
            d.work.runtime_commands = scan.commands;
            d.work.runtime_commands_runtime = scan.scope.Runtime;
            return;
        }
    }
    d.work.runtime_commands = &.{};
    d.work.runtime_commands_runtime = "";
}

/// Follow just the local conversation. No changes to panels in a different
/// conversation, terminal, bot view, studio or remote workspace.
fn browserWatch(d: *const D) Str {
    if (!d.work.surface.chrome().workspace_pane or d.work.mode != .chat or
        d.work.bot_active or d.catalog.tailnet.on_stage) return "";
    return d.store.active_thread;
}

/// Report foreground changes even with the browser closed. Only the selected
/// tab should stream frames while a reveal animation is in progress.
pub fn syncBrowserVisibility(d: *D) void {
    const visible_workbench = d.c.scheduler.isVisible(.workbench);
    if (visible_workbench) browser.sync(d);
    const m = &d.catalog;
    if (!d.store.connected) {
        m.browser_watch = 0;
        m.browser_reveal = null;
        m.last_browser_reveal = 0;
        return;
    }
    const b = &d.pane.browser;
    b.revealing_tab = if (m.browser_reveal) |reveal| reveal.tab_id else 0;
    // The library replaces the page. Translucent overlays still show its frames.
    const shown = visible_workbench and browser.paneShown(d) and b.drawer == null;
    const visible: u64 = if (shown) b.active().snapshot.tab_id else 0;
    const thread = browserWatch(d);
    const watch = if (thread.len != 0) std.hash.Wyhash.hash(0, thread) else 0;
    if (b.sent_visible_tab == visible and m.browser_watch == watch) return;
    const ids: []const u64 = if (visible != 0) &.{visible} else &.{};
    d.rpc("browser.visible", p.BrowserVisibleParams{ .tab_ids = ids, .watch_thread_id = thread }) catch return;
    b.sent_visible_tab = visible;
    m.browser_watch = watch;
}

/// Called only after submitting a frame. Selecting a dock panel alone does
/// not mean its page has been drawn, particularly during a sidebar slide.
pub fn browserFrameSubmitted(d: *D) void {
    const request = d.catalog.browser_reveal orelse return;
    const b = &d.pane.browser;
    if (!d.store.connected or !browser.paneShown(d) or d.overlay() or
        b.drawer != null or !b.viewport_visible or b.viewport.isEmpty() or
        b.active_tab != request.tab_id or b.presented_tab != request.tab_id or
        d.work.workspace_rect.isEmpty() or d.catalog.surface == null) return;
    const tab = b.record(request.tab_id) orelse return;
    const thread = browserWatch(d);
    if (thread.len == 0 or !same(thread, tab.thread_id) or tab.handoff != null) return;
    if (d.c.state.get(root.wb.id("ws.reveal"))) |mem| {
        if (mem.tween) |tw| if (tw.value < 0.999) return;
    }
    d.rpc("browser.visible", p.BrowserVisibleParams{
        .tab_ids = &.{request.tab_id},
        .watch_thread_id = thread,
        .reveal_id = request.id,
    }) catch return;
    b.sent_visible_tab = request.tab_id;
    d.catalog.browser_reveal = null;
    d.c.requestFrame();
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
    const m = &d.catalog;
    if (d.store.snapshot) |snapshot| {
        if (m.terminal_info_revision == d.store.dirty_any) {
            term.cwd_hint = fallback(m.terminal_cwd, "~");
            term.host_label = fallback(m.terminal_label, d.work.tr("Terminal", "终端"));
            return;
        }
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
        m.terminal_info_revision = d.store.dirty_any;
        m.terminal_cwd = term.cwd_hint;
        m.terminal_label = term.host_label;
    }
    term.cwd_hint = fallback(term.cwd_hint, "~");
    term.host_label = fallback(term.host_label, d.work.tr("Terminal", "终端"));
}
pub fn extensionsQuery(d: *D) struct { worktree: Str = "", project_path: Str = "", include_host: bool = true } {
    var wt: Str = "";
    var pp: Str = "";
    if (d.store.snapshot) |snap| {
        var pid = d.store.active_project;
        for (snap.value.Threads orelse &.{}) |th| if (same(th.ID, d.store.active_thread)) {
            wt = th.Worktree;
            pid = fallback(pid, th.ProjectID);
            break;
        };
        for (snap.value.Projects orelse &.{}) |pr| if (same(pr.ID, pid)) {
            pp = pr.Path;
            if (wt.len == 0) wt = pr.Path;
            break;
        };
    }
    return .{ .worktree = wt, .project_path = pp, .include_host = true };
}
const ops = root.settings.runtime_ops;

fn agentNotice(d: *D, i: usize) void {
    const op = &d.modal.runtime_feedback[i];
    var buf: [240]u8 = undefined;
    const text = op.title(&d.modal);
    const formatted = std.fmt.bufPrint(&buf, "{s} · {s}", .{ ops.names[i], text }) catch text;
    d.noticeKind(switch (op.phase) {
        .failed => .err,
        .succeeded => .success,
        else => .info,
    }, formatted);
}

pub fn agentRequest(d: *D, key: Str, action: ops.Action, provider: Str, request: ops.Request, method: Str, payload: anytype) !void {
    const i = ops.index(key) orelse return error.InvalidRuntime;
    const op = &d.modal.runtime_feedback[i];
    if (request == .start) {
        if (action.auth() and d.modal.tab != .agents) {
            d.modal.runtime_index = i;
            try d.settingsTab(.agents);
        }
        d.modal.pages[@backingInt(root.settings.SettingsTab.agents)].offset = 0;
        if (op.busy()) {
            agentNotice(d, i);
            return;
        }
        if (action.auth()) clearAuthDraft(d, i);
        op.begin(action, provider, d.c.now);
    } else if (!op.busy() or op.ticket != 0 or op.cancelling) return;
    op.request = request;
    op.ticket = d.submit(method, payload) catch |err| {
        failAgentRequest(d, i, @errorName(err));
        return;
    };
    d.c.requestFrame();
}

fn failAgentRequest(d: *D, i: usize, code: Str) void {
    const op = &d.modal.runtime_feedback[i];
    d.c.requestFrame();
    // A failed input/cancellation request does not end the underlying job.
    if (op.request == .cancel or op.request == .input) {
        op.request = .none;
        op.ticket = 0;
        d.notice(ops.reason(&d.modal, code, 0, ""));
        return;
    }
    op.fail(code);
    agentNotice(d, i);
}

pub fn refreshAgents(d: *D) !void {
    if (d.modal.runtime_refresh_ticket != null) return;
    d.modal.runtime_refresh_ticket = try d.submit("probe", p.ProbeParams{ .Force = true });
    d.c.requestFrame();
}

fn requestAuthStatus(d: *D) !void {
    try d.rpc("runtime.auth.status", p.RuntimeAuthStatusParams{ .IncludeFinished = true });
}

// Retain the initiating runtime through response parsing. Acknowledging
// a request clears its ticket before passive-response deduplication.
fn agentTarget(d: *D, ticket: u64) ?usize {
    if (ticket == 0) return null;
    for (&d.modal.runtime_feedback, 0..) |*op, i| {
        if (op.ticket == ticket) return i;
    }
    return null;
}

fn agentAck(d: *D, node: *const Item, target: ?usize) !bool {
    if (node.ticket == 0) return false;
    const refresh = d.modal.runtime_refresh_ticket == node.ticket;
    if (!refresh and target == null) return false;
    const failure: ?Str = if (node.outcome.rpc) |v|
        (if (v.response.value.@"error") |err| fallback(err.message, err.code) else null)
    else |err|
        @errorName(err);
    if (refresh) {
        d.modal.runtime_refresh_ticket = null;
        d.c.requestFrame();
        if (failure == null) d.noticeKind(.success, d.modal.local("Agent status refreshed", "已刷新 Agent 状态"));
        return false;
    }
    const i = target.?;
    const op = &d.modal.runtime_feedback[i];
    if (failure) |code| {
        failAgentRequest(d, i, code);
        return true;
    }
    op.ticket = 0;
    op.cancelling = op.request == .cancel;
    op.submitted = op.request == .input;
    op.request = .none;
    d.c.requestFrame();
    if (op.action == .check) {
        op.phase = .succeeded;
        agentNotice(d, i);
    } else if (op.action.auth()) {
        // Legacy mutation replies omit jobs that finished before the response.
        // Always reconcile with the authoritative status including outcomes.
        d.catalog.status_bytes[@backingInt(Slot.auth_jobs)] = null;
        try requestAuthStatus(d);
        if (op.submitted) d.noticeKind(.info, d.modal.local("Code submitted. Waiting for confirmation…", "已提交验证码，正在等待确认…"));
    } else if (node.ticket < d.catalog.install_ticket) {
        d.catalog.status_bytes[@backingInt(Slot.install_status)] = null;
        try d.rpc("runtime.install.status", null);
    }
    return false;
}

fn clearAuthDraft(d: *D, i: usize) void {
    const editor = d.modal.editor(root.settings.keyed(root.settings.id("runtime.auth.input"), ops.ids[i]), "", false) catch return;
    editor.setText("") catch {};
}

fn syncAuth(d: *D, jobs: []const p.AuthJob, authoritative: bool) void {
    for (&d.modal.runtime_feedback, 0..) |*op, i| {
        for (jobs) |job| {
            if (ops.index(job.runtime) != i) continue;
            if (op.receive(if (same(job.action, "logout")) .logout else .login, job.provider, job.state, d.c.now)) {
                clearAuthDraft(d, i);
                agentNotice(d, i);
            }
            break;
        } else if (authoritative and op.busy() and op.action.auth() and op.ticket == 0) {
            clearAuthDraft(d, i);
            // Servers predating IncludeFinished drop the job on completion.
            if (op.cancelling) {
                op.phase = .cancelled;
                agentNotice(d, i);
            } else {
                op.phase = .idle;
                d.noticeKind(.info, d.modal.local("Sign-in flow ended. Refresh account status to confirm.", "认证流程已结束，请刷新账号状态确认结果。"));
            }
        }
    }
}

fn syncInstall(d: *D, status: p.InstallStatusResponse, authoritative: bool) void {
    const jobs = status.jobs orelse std.json.ArrayHashMap(p.InstallJob){};
    for (jobs.map.values()) |job| {
        const i = ops.index(job.runtime) orelse continue;
        const op = &d.modal.runtime_feedback[i];
        if (op.receive(if (same(job.action, "update")) .upgrade else .install, "", job.state, d.c.now)) agentNotice(d, i);
        if (op.ticket == 0 and op.busy() and op.action.installer() and same(job.stage, "cancelling")) op.cancelling = true;
    }
    if (!authoritative) return;
    // The daemon keeps the last result for each runtime. If a restart erased
    // the active job, stop polling and offer a recovery path.
    for (&d.modal.runtime_feedback, 0..) |*op, i| {
        if (op.ticket != 0 or !op.busy() or !op.action.installer() or jobs.map.contains(ops.ids[i])) continue;
        op.fail("InstallInterrupted");
        agentNotice(d, i);
    }
}

// Events normally finish auth immediately. A slow fallback also reconciles a
// missed event after reconnect. Nothing runs when the agent sheet is hidden.
pub fn pollAgentJobs(d: *D) !void {
    if (!d.modal.open or d.modal.tab != .agents or d.worker == null or !d.c.scheduler.window_visible) return;
    var installing = false;
    var authenticating = false;
    for (&d.modal.runtime_feedback) |*op| {
        if (!op.busy() or op.ticket != 0) continue;
        installing = installing or op.action.installer();
        authenticating = authenticating or op.action.auth();
    }
    const m = &d.catalog;
    if (installing) {
        if (m.install_poll == null and d.c.now >= m.install_poll_at) {
            m.install_poll_at = d.c.now + 0.5;
            m.install_poll = try d.submit("runtime.install.status", null);
        }
        d.c.scheduleRefresh(if (m.install_poll_at > d.c.now) m.install_poll_at - d.c.now else 0.5);
    }
    if (authenticating) {
        if (m.auth_poll == null and d.c.now >= m.auth_poll_at) {
            m.auth_poll_at = d.c.now + 2;
            m.auth_poll = try d.submit("runtime.auth.status", p.RuntimeAuthStatusParams{ .IncludeFinished = true });
        }
        d.c.scheduleRefresh(if (m.auth_poll_at > d.c.now) m.auth_poll_at - d.c.now else 2);
    }
}

/// Only the visible log needs progress. Run at most one in-memory request
/// at a time, with no frame timer left behind after completion or tab exit.
pub fn pollComputerInstall(d: *D) !void {
    if (!d.modal.open or d.modal.tab != .automation or d.worker == null or !d.c.scheduler.window_visible) return;
    const comp = d.modal.data.computer orelse return;
    if (!same(comp.install.status, "running")) return;
    const m = &d.catalog;
    if (m.computer_poll == null and d.c.now >= m.computer_poll_at) {
        m.computer_poll = try d.submit("computer.install.status", .{ .progress_only = true });
        m.computer_poll_at = d.c.now + 0.2;
    }
    // A visible installer needs data refreshes even under Reduce Motion.
    const due = if (m.computer_poll_at > d.c.now) m.computer_poll_at else d.c.now + 0.2;
    if (d.c.next_wake_at == 0 or due < d.c.next_wake_at) d.c.next_wake_at = due;
}

pub fn loadTab(d: *D, tab: root.settings.SettingsTab) !void {
    if (d.worker == null) return;
    switch (tab) {
        .agents => {
            try d.rpc("probe", .{ .CachedOnly = true });
            try requestAuthStatus(d);
            try d.rpc("runtime.install.status", null);
        },
        .data_storage => {
            // The bootstrap snapshot can predate a CLI or MCP toggle. Always
            // read the live control when opening this pane or reconnecting.
            try d.rpc("settings.get", null);
            try d.rpc("storage.stats", null);
        },
        .usage => {
            try d.rpc("usage.stats", null);
            if (d.catalog.runtimes.len == 0) {
                try d.rpc("probe", .{ .CachedOnly = true });
                try d.rpc("providers.quotas", p.ProviderQuotasParams{ .cached_only = true });
            }
        },
        .extensions => try d.rpc("extensions.get", extensionsQuery(d)),
        .automation => {
            try d.rpc("computer.status", null);
            try d.rpc("computer.check_update", .{ .force = false });
            try d.rpc("computer.list_tools", null);
        },
        .relay => {
            try @import("tailnet.zig").refresh(d);
            try d.rpc("relay.status", null);
        },
        .sandbox => {
            if (d.catalog.backends.len == 0) {
                d.catalog.sandbox_status = "";
                d.catalog.sandbox_test_result = null;
            }
            try d.rpc("sandbox.config.get", .{});
        },
        .model_providers => {
            try d.rpc("settings.get", null);
            try d.rpc("providers.oauth.status", .{});
        },
        .cli_terminal => try d.rpc("cli.config.get", .{ .force = false }),
        .about => try d.rpc("updater.status", null),
        else => {},
    }
}
pub fn loadStudio(d: *D) !void {
    if (d.worker == null) return;
    switch (d.work.mode) {
        .dag => {
            // Keep the selected workflow: an empty template_id makes the daemon
            // answer with the first saved workflow.
            try d.rpc("dag.studio.get", .{ .template_id = d.studio.dag.workflow.id });
            try loadDagRuns(d);
        },
        .board => try d.rpc("board.list", .{ .project_id = d.store.active_project }),
        .hud => try loadTab(d, .usage),
        else => {},
    }
}
fn loadDagRuns(d: *D) !void {
    try d.rpc("dag.run.list", .{ .project_id = d.store.active_project, .limit = 20 });
}
pub fn requestBranches(d: *D, project_id: Str, thread_id: Str) !void {
    const m = &d.catalog;
    const workspace_view = agentic.view(d, thread_id);
    if (workspace_view.snapshot or workspace_view.native) {
        m.branches_dirty = false;
        m.branches_loading = false;
        m.branches = &.{};
        m.branch_head = null;
        return;
    }
    m.branch_ticket = try d.submit("git.branches", .{ .ThreadID = thread_id, .ProjectID = project_id });
    m.branches_loading = true;
    m.branches_dirty = false;
}

/// Refresh once per workspace change. A second invalidation during an in-flight
/// query is serviced on completion, without polling Git from the render loop.
pub fn refreshBranchesIfNeeded(d: *D) !void {
    if (!d.catalog.branches_dirty or d.catalog.branches_loading or d.worker == null or !d.store.connected or d.store.snapshot == null) return;
    if (d.store.active_project.len == 0 and d.store.active_thread.len == 0) return;
    try requestBranches(d, d.store.active_project, d.store.active_thread);
}

// Match the terminal's fallback for projects without a first thread. Actual
// sessions keep their own IDs so browser tools retain their ownership checks.
pub fn browserOwner(d: *const D) Str {
    return fallback(d.store.active_thread, d.store.active_project);
}

/// Reveal a new request once, without stealing focus from a tab selected
/// during login or switching the user away from another conversation.
fn revealBrowserHandoff(d: *D) !void {
    if (d.store.active_thread.len == 0 or d.work.bot_active or !d.work.surface.chrome().workspace_pane) return;
    const b = &d.pane.browser;
    for (b.tabs) |tab| {
        const request = tab.handoff orelse continue;
        if (!same(tab.thread_id, d.store.active_thread) or tab.snapshot.tab_id != request.tab_id) continue;
        d.catalog.browser_reveal = null;
        const key = std.hash.Wyhash.hash(request.tab_id, request.id);
        if (d.catalog.revealed_handoff == key) return;
        d.catalog.revealed_handoff = key;
        b.select(d.c, request.tab_id, .{});
        b.drawer = null;
        d.pane.launcher_open = false;
        if (!d.work.workspace_open or d.pane.tab != .browser) {
            d.pane.tab = .browser;
            d.work.workspace_open = true;
            try loadPane(d);
        }
        d.c.requestFrame();
        return;
    }
    d.catalog.revealed_handoff = null;
}

fn revealAgentBrowser(d: *D, request: p.BrowserReveal) !void {
    const m = &d.catalog;
    if (request.id <= m.last_browser_reveal or request.tab_id == 0) return;
    const b = &d.pane.browser;
    const tab = b.record(request.tab_id) orelse return;
    const thread = browserWatch(d);
    if (thread.len == 0 or !same(thread, tab.thread_id) or tab.handoff != null) return;
    const reload = !browser.paneShown(d);
    const chrome = try d.c.memory(root.wb.id("ws.chrome"));
    chrome.flag = false;
    chrome.index = 0;
    d.pane.close_requested = false;
    d.pane.expanded = false;
    d.pane.launcher_open = false;
    d.work.workspace_bottom = false;
    d.work.workspace_open = true;
    d.pane.tab = .browser;
    b.select(d.c, request.tab_id, .{});
    b.focus_address = false;
    b.drawer = null;
    b.site_info_open = false;
    b.more_menu_open = false;
    b.downloads_popover_open = false;
    b.bookmark_popover_open = false;
    m.last_browser_reveal = request.id;
    m.browser_reveal = request;
    d.c.requestFrame();
    if (reload) try loadPane(d);
}

fn belongsToProject(d: *const D, owner: Str) bool {
    const project_id = d.store.active_project;
    if (owner.len == 0) return project_id.len == 0;
    if (same(owner, project_id) or same(owner, d.store.active_thread)) return true;
    if (d.store.snapshot) |snap| for (snap.value.Threads orelse &.{}) |thread| {
        if (same(thread.ID, owner)) return same(thread.ProjectID, project_id);
    };
    return false;
}

fn projectBrowserTabs(d: *D, tabs: []const shm.BrowserTabRecord) !void {
    const visible = &d.catalog.project_tabs;
    try visible.ensureTotalCapacity(d.a, tabs.len);
    visible.clearRetainingCapacity();
    for (tabs) |tab| {
        if (belongsToProject(d, tab.thread_id)) visible.appendAssumeCapacity(tab);
    }
    d.catalog.browser_tabs = tabs;
    d.pane.browser.tabs = visible.items;
}

pub fn scopeChanged(d: *D, same_workspace: bool, project_changed: bool) !void {
    try d.agentic.remember(d);
    d.work.workspace_status = .{};
    if (project_changed) browser.stop(d);
    if (!same_workspace) d.catalog.worktree_scope_start = d.scope_start;
    try projectBrowserTabs(d, d.catalog.browser_tabs);
    d.catalog.revealed_handoff = null;
    d.catalog.browser_reveal = null;
    try checkHiddenHandoff(d);
    if (project_changed) {
        // The old project may have been a multi-repository workspace.
        d.pane.git.workspace_folders = &.{};
        d.pane.git.active_repo_index = 0;
        d.pane.git.clearPendingOp();
        d.pane.git.repo_open = false;
        d.pane.git.branch_open = false;
        d.pane.git.ctx_commit_open = false;
        d.pane.git.git_ops_open = false;
        d.pane.git.create_pr_open = false;
        d.pane.git.hub_list.scrollTo(0);
        d.pane.git.commit_list.scrollTo(0);
        d.pane.git.check_logs = &.{};
        d.pane.git.expanded_check = null;
        d.pane.git.issue_more = false;
    }
    d.pane.closeExternalPreview();
    // Directory listings and Git operations remain valid across sibling threads.
    if (!same_workspace) {
        d.catalog.branches = &.{};
        d.catalog.branch_head = null;
        d.catalog.branch_ticket = 0;
        d.catalog.branches_loading = false;
        d.catalog.branches_dirty = true;
        d.work.changes = .{};
    }
    d.work.chrome.branch_open = false;
    d.work.subagent_drawer.resetForThreadSwitch();
    clearSubagentTimeline(d);
    d.refresh_change_summary = true;
    d.catalog.clearDiffs(d.a);
    d.catalog.clearCommitDiffs(d.a);
    if (d.catalog.commit_hash) |h| {
        d.a.free(h);
        d.catalog.commit_hash = null;
    }
    d.catalog.pr_detail = null;
    d.catalog.check_logs = &.{};
    if (same_workspace) {
        d.pane.files.clearTreeCtx();
        d.pane.files.clearPendingDelete();
    } else {
        d.files_refresh_ticket = 0;
        d.files_loaded_live = false;
        d.pane_reload_pending = false;
        d.pane_reload_retries = 0;
        d.pane_reload_after_ms = 0;
        d.pane.files.resetTree();
        d.work.mention_files = &.{};
    }
    d.pane.files.changes = &.{};
    d.file_request = null;
    d.pane.files.clearPendingOpen();
    if (!same_workspace or (!d.pane.files.dirty() and d.pane.files.save_ticket == null)) {
        try d.pane.files.loadDocument(.{});
        if (!same_workspace) d.project_drafts.restoreDocument(d);
    }
    try d.pane.files.diff.setPatch("");
    d.pane.git.log = .{};
    d.pane.git.commit_detail = null;
    d.pane.git.selected_commit = null;
    d.pane.git.preview_ready = false;
    d.pane.git.diff_open = false;
    d.pane.git.pull_requests = &.{};
    d.pane.git.issues = &.{};
    d.pane.git.checks = &.{};
    d.pane.git.clearPRLink();
    d.pane.git.pr_detail = null;
    d.pane.git.selected_item = null;
    d.pane.git.parent_issue = null;
    d.pane.git.clearSnippets();
    d.pane.git.pr_list_load = .{};
    d.pane.git.issue_list_load = .{};
    d.pane.git.pr_auth_error = "";
    d.pane.git.issue_auth_error = "";
    d.pane.git.detail_load = .{};
    try d.studio.board.load(d.a, .{});
    try loadPaneImpl(d, same_workspace);
    try loadStudio(d);
}

fn clearSubagentTimeline(d: *D) void {
    const m = &d.catalog;
    if (m.subagent_timeline_thread.len > 0) {
        d.a.free(m.subagent_timeline_thread);
        m.subagent_timeline_thread = &.{};
    }
    if (m.subagent_native_run.len > 0) d.a.free(m.subagent_native_run);
    m.subagent_native_run = &.{};
    m.subagent_timeline_dirty = false;
    m.subagent_ticket = null;
    m.subagent_bytes = null;
    m.subagent_gap = null;
    m.subagent_refresh_at = 0;
    d.work.subagent_drawer.child_unavailable = false;
    d.work.subagent_drawer.child_thread_id = "";
    d.work.subagent_drawer.child_entries = &.{};
    const dest = &m.arenas[@backingInt(Slot.subagent_timeline)];
    if (dest.*) |*old| {
        old.deinit();
        dest.* = null;
    }
}

pub fn syncSubagentTimeline(d: *D) !void {
    const m = &d.catalog;
    const wanted = d.work.subagent_drawer.wantedChildThread();
    if (!d.subagentInspecting() or wanted.len == 0 or same(wanted, d.store.active_thread)) {
        if (m.subagent_timeline_thread.len > 0 or d.work.subagent_drawer.child_thread_id.len > 0) {
            clearSubagentTimeline(d);
        }
        return;
    }
    const drawer = &d.work.subagent_drawer;
    const native = drawer.wantedNativeRun();
    if (!same(wanted, m.subagent_timeline_thread) or !same(native, m.subagent_native_run)) {
        clearSubagentTimeline(d);
        const copy = try d.a.dupe(u8, wanted);
        errdefer d.a.free(copy);
        m.subagent_native_run = try d.a.dupe(u8, native);
        m.subagent_timeline_thread = copy;
        m.subagent_timeline_dirty = true;
    }
    if (d.worker == null or !d.store.connected) return;
    // Native children do not generate Kephal timeline events. Refresh only the
    // selected live child, with one last read when the parent reports completion.
    if (native.len > 0) {
        if (drawer.native_running) {
            if (m.subagent_refresh_at <= d.c.now) {
                m.subagent_timeline_dirty = true;
                m.subagent_refresh_at = d.c.now + 1;
            }
            d.c.scheduleRefresh(m.subagent_refresh_at - d.c.now);
        } else if (m.subagent_refresh_at != 0) {
            m.subagent_timeline_dirty = true;
            m.subagent_refresh_at = 0;
        }
    }
    if (m.subagent_timeline_dirty and m.subagent_ticket == null) {
        m.subagent_ticket = try d.submit("history", p.HistoryParams{
            .ThreadID = m.subagent_timeline_thread,
            .Before = if (m.subagent_gap) |gap| gap.before else 0,
            .NativeParentRunID = if (native.len > 0) native else null,
            .NativeKnownBytes = m.subagent_bytes,
            .CodexParentRunID = if (native.len > 0) native else null,
            .CodexKnownBytes = m.subagent_bytes,
            .Limit = 240,
        });
        m.subagent_timeline_dirty = false;
    }
}

fn childHistoryFailed(d: *D, ticket: u64) void {
    const m = &d.catalog;
    if (m.subagent_ticket != ticket) return;
    m.subagent_ticket = null;
    m.subagent_gap = null;
    const drawer = &d.work.subagent_drawer;
    if (m.subagent_native_run.len == 0 or drawer.child_entries.len > 0) return;
    drawer.child_thread_id = m.subagent_timeline_thread;
    drawer.child_unavailable = true;
    d.c.requestFrame();
}

pub fn stopTerminal(d: *D) void {
    d.terminal_ready = false;
    d.catalog.pending_terminal = false;
    d.terminal_seq = 0;
    d.terminal_pane = 0;
    d.terminal_attach_ticket = null;
    d.terminal_session_ticket = 0;
    d.terminal_ended = false;
    if (d.terminal_worker) |q| {
        q.destroy();
        d.terminal_worker = null;
    }
    for (d.terminal_pane_streams.items) |ps| ps.worker.destroy();
    d.terminal_pane_streams.deinit(d.a);
    d.terminal_pane_streams = .empty;
    d.terminal_layout_asked = -1;
    d.pane.terminal.clearLayout();
    d.pane.terminal.close();
    d.a.free(d.terminal_target);
    d.terminal_target = "";
    d.a.free(d.terminal_binding);
    d.terminal_binding = "";
    d.terminal_is_cli = false;
}

pub fn hasKnownTerminalSize(d: *const D) bool {
    return (d.pane.terminal.cols > 0 and d.pane.terminal.rows > 0) or
        (d.pane.terminal.last_cols > 0 and d.pane.terminal.last_rows > 0) or
        (d.size.w > 0 and d.size.h > 0 and d.dpi_scale > 0);
}

pub const TerminalSize = struct { Cols: u16, Rows: u16 };

pub fn terminalSize(d: *D) TerminalSize {
    const term = &d.pane.terminal;
    if (term.cols > 0 and term.rows > 0) return .{ .Cols = term.cols, .Rows = term.rows };
    if (term.last_cols > 0 and term.last_rows > 0) return .{ .Cols = term.last_cols, .Rows = term.last_rows };
    if (d.size.w > 0 and d.size.h > 0 and d.dpi_scale > 0) {
        const scale = d.dpi_scale;
        const rect_avail = if (!d.work.cli_terminal_rect.isEmpty())
            d.work.cli_terminal_rect.inset(.all(8))
        else blk: {
            const win_w = @as(f32, @floatFromInt(d.size.w)) / scale;
            const win_h = @as(f32, @floatFromInt(d.size.h)) / scale;
            const side_w: f32 = if (d.work.side.mode == .rail) 56 else d.work.side.width;
            break :blk root.ui.widgets.rect(0, 0, @max(120, win_w - side_w - 32), @max(80, win_h - 96));
        };
        const prev_mono = d.c.text.preferred_mono;
        if (term.appearance.font_family.len > 0) {
            if (d.c.text.familyIndex(term.appearance.font_family)) |idx| d.c.text.preferred_mono = idx;
        }
        defer d.c.text.preferred_mono = prev_mono;
        const font = root.ui.text.FontSpec{ .px = term.font_size * scale, .mono = true };
        if (d.c.text.measure("M", font, 0)) |metrics| {
            const cw = @max(1, @round(metrics.width)) / scale;
            const ch = @max(1, @ceil(metrics.height)) / scale;
            const est_cols: u16 = @intFromFloat(std.math.clamp(@floor(rect_avail.w / cw), 2, 65535));
            const est_rows: u16 = @intFromFloat(std.math.clamp(@floor(rect_avail.h / ch), 2, 65535));
            return .{ .Cols = est_cols, .Rows = est_rows };
        } else |_| {}
    }
    return .{ .Cols = 80, .Rows = 24 };
}

pub const global_terminal_target: Str = "__global__";

pub fn sessionTerminalTarget(d: *const D) Str {
    if (d.store.active_thread.len != 0) return d.store.active_thread;
    if (d.store.active_project.len != 0) return d.store.active_project;
    return global_terminal_target;
}

/// Loads libghostty-vt for the built-in terminal. KEPHAL_GHOSTTY_VT_LIB wins when
/// it is set. Else the first library that loads of: beside the executable (the
/// release layout), the repo bin/ of a gui/zig-out/bin build, the system search
/// path, ./bin and ../bin. A library that is found but does not load (wrong ABI,
/// missing symbol) stops the search. When no library loads, stderr names each
/// path that was tried.
pub fn openTerminalLibrary(d: *D) !void {
    const lib_name = switch (builtin.os.tag) {
        .windows => "ghostty-vt.dll",
        .macos => "libghostty-vt.dylib",
        else => "libghostty-vt.so",
    };
    if (std.c.getenv("KEPHAL_GHOSTTY_VT_LIB")) |env_path| {
        const s = std.mem.span(env_path);
        if (s.len > 0) return openTerminalAt(d, s);
    }
    var paths: [5][]const u8 = undefined;
    var n: usize = 0;
    defer for (paths[0..n]) |path| d.a.free(path);
    if (std.process.executableDirPathAlloc(d.io, d.a)) |exe_dir| {
        defer d.a.free(exe_dir);
        paths[n] = try std.fs.path.join(d.a, &.{ exe_dir, lib_name });
        n += 1;
        paths[n] = try std.fs.path.join(d.a, &.{ exe_dir, "..", "..", "..", "bin", lib_name });
        n += 1;
    } else |_| {}
    paths[n] = try d.a.dupe(u8, lib_name);
    n += 1;
    paths[n] = try std.fs.path.join(d.a, &.{ "bin", lib_name });
    n += 1;
    paths[n] = try std.fs.path.join(d.a, &.{ "..", "bin", lib_name });
    n += 1;
    for (paths[0..n]) |path| {
        if (openTerminalAt(d, path)) return else |err| if (err != error.LibraryNotFound) return err;
    }
    std.debug.print("[kephal-gui] terminal library {s} did not load. Paths tried:\n", .{lib_name});
    for (paths[0..n]) |path| std.debug.print("[kephal-gui]   {s}\n", .{path});
    std.debug.print("[kephal-gui] Put {s} beside kephal-gui (scripts/fetch-ghostty-vt.sh downloads the pinned build) or set KEPHAL_GHOSTTY_VT_LIB.\n", .{lib_name});
    return error.LibraryNotFound;
}

fn openTerminalAt(d: *D, path: []const u8) !void {
    d.pane.terminal.open(path) catch |err| {
        if (err != error.LibraryNotFound) std.debug.print("[kephal-gui] terminal library {s}: {s}\n", .{ path, @errorName(err) });
        return err;
    };
    std.debug.print("[kephal-gui] terminal library loaded: {s}\n", .{path});
}

pub fn syncTerminal(d: *D) !void {
    if (!d.terminalVisible()) return stopTerminal(d);
    const cli = d.activeCliPtyBlock();
    if (cli != null and d.catalog.cli_status_pending_ticket != null) return;
    const target = cli orelse sessionTerminalTarget(d);
    if (target.len == 0) return stopTerminal(d);
    const token = if (cli != null) "" else agentic.view(d, target).token;
    if (!same(d.terminal_target, target) or d.terminal_is_cli != (cli != null) or !same(token, d.terminal_binding)) {
        if (d.terminal_target.len != 0) stopTerminal(d);
        d.terminal_target = try d.a.dupe(u8, target);
        d.terminal_binding = try d.a.dupe(u8, token);
        d.terminal_is_cli = cli != null;
    }
    if (cli == null and try d.agentic.activate(d)) return;
    if (d.terminal_ready or d.catalog.pending_terminal) return;
    const size = terminalSize(d);
    if (d.pane.terminal.last_cols == 0 and d.size.w > 0) {
        d.pane.terminal.last_cols = size.Cols;
        d.pane.terminal.last_rows = size.Rows;
    }
    if (d.pane.terminal.terminal == null) try openTerminalLibrary(d);
    if (d.worker == null) return;
    const attach_ticket = if (cli != null)
        try d.submit("cli.pty.attach", .{ .block_id = target, .attachment = &d.attachment, .protocol = 1, .size = size })
    else
        try d.submit("terminal.attach", .{ .ThreadID = target, .Attachment = &d.attachment, .protocol = 1, .Reopen = true, .size = size });
    d.terminal_attach_ticket = attach_ticket;
    d.terminal_session_ticket = attach_ticket;
    d.catalog.pending_terminal = true;
}

pub fn loadPane(d: *D) !void {
    return loadPaneImpl(d, false);
}

fn loadPaneImpl(d: *D, same_workspace: bool) !void {
    try syncTerminal(d);
    // Terminal mode has no workspace pane, so it loads no pane data (git.log, files, browser).
    const pane_shown = d.work.workspace_open and d.work.surface.chrome().workspace_pane;
    if (!pane_shown or d.pane.tab != .browser) browser.stop(d);
    if (!pane_shown) {
        syncFileWatcher(d);
        return;
    }
    const watched = if (d.fs_watcher.active) d.fs_watcher.signature else null;
    syncFileWatcher(d);
    if (d.worker == null) return;
    const target = p.FileParams{ .ProjectID = d.store.active_project, .ThreadID = d.store.active_thread };
    if (target.ProjectID.len == 0 and target.ThreadID.len == 0 and d.pane.tab != .browser and d.pane.tab != .terminal) return;
    switch (d.pane.tab) {
        .files => {
            // A full refresh also fetches up to 32 expanded directories.
            // Keep an in-flight listing or a live, continuously watched tree.
            const current = d.files_loaded_live and !d.pane_reload_pending and
                d.fs_watcher.active and watched == d.fs_watcher.signature;
            if (!same_workspace or (d.files_refresh_ticket == 0 and !current)) try refreshFilesTree(d);
        },
        .changes => {
            try d.rpc("changes", target);
            d.refresh_change_summary = false;
        },
        .git_log => if (!agentic.view(d, target.ThreadID).native and !try d.agentic.activate(d)) try d.rpc("git.log", .{ .ProjectID = target.ProjectID, .ThreadID = target.ThreadID, .Dir = d.pane.git.activeRepoDir(), .IncludeBranches = true }),
        .github => {
            // Don't enqueue both lists on every workspace event, especially
            // while reading a detail. The tab switch also asks for its list.
            const git = &d.pane.git;
            if (git.selected_item == null and git.hub_tab != .checks and !git.listLoad(git.hub_tab).fresh(d.c.now, git.hub_state))
                try gitHubList(d, git.hub_tab);
        },
        .terminal => {},
        .runs, .handoffs, .subagents => {},
        .browser => {
            // browser.open starts CEF for a new page. Restored tabs are
            // handled after browser.status identifies their owner.
            try browserStatus(d);
            try d.rpc("browser.bookmarks", .{});
            try d.rpc("browser.history", .{});
            try d.rpc("browser.downloads", .{});
        },
    }
}
fn browserStatus(d: *D) !void {
    try d.rpc("browser.status", p.BrowserStatusParams{ .thread_id = d.store.active_thread });
}

fn checkHiddenHandoff(d: *D) !void {
    if (d.worker == null or d.store.active_thread.len == 0 or (d.work.workspace_open and d.pane.tab == .browser)) return;
    try d.rpc("browser.status", p.BrowserStatusParams{ .thread_id = d.store.active_thread, .handoff_only = true });
}
pub fn gitHubLoad(d: *D, method: Str) ?*hub.HubLoad {
    if (!std.mem.startsWith(u8, method, "github.")) return null;
    const git = &d.pane.git;
    if (same(method, "github.pr.list")) return &git.pr_list_load;
    if (same(method, "github.issue.list")) return &git.issue_list_load;
    if (same(method, "github.pr.detail") or same(method, "github.issue.detail")) return &git.detail_load;
    return null;
}

pub fn gitHubList(d: *D, kind: hub.HubTab) !void {
    const git = &d.pane.git;
    if (kind == .checks or git.listLoad(kind).status == .loading) return;
    try d.rpc(if (kind == .issues) "github.issue.list" else "github.pr.list", .{
        .ProjectID = d.store.active_project,
        .ThreadID = d.store.active_thread,
        .State = @tagName(git.hub_state),
        .Query = std.mem.trim(u8, git.hub_search.text(), " \t\r\n"),
    });
}

pub fn gitHubDetail(d: *D, item: hub.ItemKey) !void {
    if (item.kind == .checks or d.pane.git.detail_load.status == .loading) return;
    try d.rpc(if (item.kind == .issues) "github.issue.detail" else "github.pr.detail", .{ .ProjectID = d.store.active_project, .ThreadID = d.store.active_thread, .Number = item.number });
}

pub fn openWebLink(d: *D, url: Str) !void {
    const link = hub.PRLink.parse(url) orelse return root.ui.platform.openUrl(d.a, url);
    if (d.worker == null or d.work.bot_active or !d.work.surface.chrome().workspace_pane or
        (d.store.active_project.len == 0 and d.store.active_thread.len == 0))
        return root.ui.platform.openUrl(d.a, url);
    const git = &d.pane.git;
    if (d.catalog.pr_detail) |pr| {
        if (hub.PRLink.parse(pr.URL)) |known| {
            if (!std.ascii.eqlIgnoreCase(known.repo, link.repo)) return root.ui.platform.openUrl(d.a, url);
        }
    }
    const owned = try git.allocator.dupe(u8, url);
    const ticket = d.submit("github.pr.detail", .{
        .ProjectID = d.store.active_project,
        .ThreadID = d.store.active_thread,
        .Number = link.number,
    }) catch {
        git.allocator.free(owned);
        return root.ui.platform.openUrl(d.a, url);
    };
    try showPRLink(d, link, owned, ticket);
}

fn showPRLink(d: *D, link: hub.PRLink, owned: []u8, ticket: u64) !void {
    const git = &d.pane.git;
    git.clearPRLink();
    git.pending_pr_link = owned;
    git.clearSnippets();
    git.parent_issue = null;
    git.issue_more = false;
    git.hub_tab = .pull_requests;
    git.selected_item = .{ .kind = .pull_requests, .number = link.number };
    git.pr_detail_tab = link.tab;
    git.detail_height = 0;
    git.detail_offset = 0;
    git.detail_load = .{ .ticket = ticket, .status = .loading, .started = d.c.now };
    d.pane.launcher_open = false;
    d.pane.tab = .github;
    d.prefs.value.WorkspacePage = @backingInt(d.pane.tab);
    if (!d.work.workspace_open) try d.togglePane() else try loadPane(d);
    d.changed();
}

fn matchesPRLink(d: *D, url: Str, node: *const Item) bool {
    const link = hub.PRLink.parse(url) orelse return false;
    const result = node.outcome.rpc catch return false;
    if (result.response.value.@"error" != null) return false;
    const pr = parse(struct { Number: i64, URL: Str }, d.c.temp(), result.response.value.result.bytes) catch return false;
    return pr.Number == link.number and link.matches(pr.URL);
}

fn setGitHubConversation(a: std.mem.Allocator, items: []const hub.Item, number: i64, body: Str, source: []const p.GitHubComment, related: ?[]const hub.RelatedPR, now: f64) !void {
    const comments = try a.alloc(root.workspace.git_github.Comment, source.len);
    for (comments, source) |*dst, row| dst.* = .{ .author = row.Author, .body = row.Body, .created_at = row.CreatedAt };
    // Drop every reference to the previous detail arena before replacing it.
    for (@constCast(items)) |*item| {
        item.body = if (item.number == number) body else "";
        item.comments = if (item.number == number) comments else &.{};
        item.related = if (item.number == number) related else null;
        item.loaded_at = if (item.number == number) now else null;
        item.detail_stale = false;
    }
}

pub const surfaceAction = browser.action;
fn subscribeTerminal(d: *D) !void {
    const json = if (d.terminal_is_cli)
        try std.json.Stringify.valueAlloc(d.a, .{ .block_id = d.terminal_target, .attachment = &d.attachment, .after = d.terminal_seq }, .{})
    else
        try std.json.Stringify.valueAlloc(d.a, .{ .ThreadID = d.terminal_target, .WorkspaceToken = d.terminal_binding, .Attachment = &d.attachment, .after = d.terminal_seq }, .{});
    defer d.a.free(json);
    _ = try d.terminal_worker.?.subscribe(if (d.terminal_is_cli) "cli.pty.stream" else "terminal.stream", json);
}
pub fn drainTerminal(d: *D) !void {
    if (!d.terminal_is_cli and !same(d.terminal_binding, agentic.view(d, d.terminal_target).token)) stopTerminal(d);
    drainPaneStreams(d);
    browser.drain(d);
    const q = d.terminal_worker orelse return;
    while (q.take()) |node| {
        defer node.deinit();
        const result = node.outcome.rpc catch |err| {
            const silent_eof = err == error.Canceled or (d.terminal_ended and err == error.EndOfStream);
            if (!silent_eof and (!isTransientDaemonError(err) or (d.starter == null and d.restart_phase == .idle and d.store.connected))) {
                d.notice(@errorName(err));
            }
            stopTerminal(d);
            return;
        };
        if (result.response.value.@"error") |err| {
            // A terminal that exited or closed before the stream subscribed returns NotFound;
            // transition cleanly via endTerminal instead of flashing a raw error toast.
            if (isNotFoundRpcError(err)) {
                endTerminal(d) catch stopTerminal(d);
                return;
            }
            var nbuf: [384]u8 = undefined;
            d.notice(err.noticeText(&nbuf));
            stopTerminal(d);
            return;
        }
        const done = applyTerminalUpdate(d, result) catch |err| {
            d.notice(@errorName(err));
            continue;
        };
        if (done) return;
    }
}
/// When the shell exits (`exit` / Ctrl+D), immediately close the terminal
/// tab (switching to the next open tab or new-terminal screen) or close the
/// session terminal drawer instead of leaving a dead pane open.
fn endTerminal(d: *D) !void {
    if (d.terminal_is_cli) {
        const ended_id = d.terminal_target;
        const fallback_id = for (d.work.cli_tabs) |tab| {
            if (!same(tab.block_id, ended_id)) break tab.block_id;
        } else "";
        try d.setActiveCliBlock(fallback_id);
        if (fallback_id.len == 0) d.work.cli_composing = true;
        stopTerminal(d);
        if (d.worker != null) refreshCli(d) catch |err| d.notice(@errorName(err));
        if (fallback_id.len != 0) syncTerminal(d) catch |err| d.notice(@errorName(err));
    } else {
        stopTerminal(d);
        if (d.work.workspace_open and d.pane.tab == .terminal) d.togglePane() catch |err| d.notice(@errorName(err));
    }
    d.c.requestFrame();
}

/// The stream of one extra pane of a split terminal (docs/terminal-panes.md).
pub const PaneStream = struct {
    pane: i32,
    worker: *root.app.worker.AsyncWorker,
    seq: i64 = 0,
};

/// Ask the daemon for the layout state. `rev` null always asks; else only
/// when `rev` is newer than the applied layout and the last request.
pub fn requestTerminalLayout(d: *D, rev: ?i64) !void {
    if (!d.terminal_ready or d.terminal_target.len == 0) return;
    if (rev) |r| {
        if (r <= d.pane.terminal.layout_rev or r <= d.terminal_layout_asked) return;
        d.terminal_layout_asked = r;
    }
    if (d.terminal_is_cli) {
        try d.rpc("cli.pty.layout", .{ .block_id = d.terminal_target, .attachment = &d.attachment });
    } else try d.rpc("terminal.layout", .{ .ThreadID = d.terminal_target, .Attachment = &d.attachment });
}

/// Open one stream for every pane of the layout that has none, and drop the
/// streams of panes that left the layout. The root stream carries root_pane.
pub fn syncPaneStreams(d: *D) !void {
    const term = &d.pane.terminal;
    var i = d.terminal_pane_streams.items.len;
    while (i > 0) {
        i -= 1;
        const ps = d.terminal_pane_streams.items[i];
        if (term.hasPane(ps.pane) and ps.pane != term.root_pane) continue;
        ps.worker.destroy();
        _ = d.terminal_pane_streams.orderedRemove(i);
    }
    if (!term.hasLayout() or term.root_pane == 0 or !d.terminal_ready) return;
    const client = (d.worker orelse return).client;
    for (term.layout.items) |node| {
        if (node.split != 0 or node.pane == term.root_pane) continue;
        const known = for (d.terminal_pane_streams.items) |ps| {
            if (ps.pane == node.pane) break true;
        } else false;
        if (known) continue;
        _ = try term.ensurePaneView(node.pane);
        const worker = try root.app.worker.AsyncWorker.createRpcOnly(d.a, client, D.wake, d.window);
        errdefer worker.destroy();
        const json = if (d.terminal_is_cli)
            try std.json.Stringify.valueAlloc(d.a, .{ .block_id = d.terminal_target, .attachment = &d.attachment, .after = @as(i64, 0), .pane = node.pane }, .{})
        else
            try std.json.Stringify.valueAlloc(d.a, .{ .ThreadID = d.terminal_target, .WorkspaceToken = d.terminal_binding, .Attachment = &d.attachment, .after = @as(i64, 0), .pane = node.pane }, .{});
        defer d.a.free(json);
        _ = try worker.subscribe(if (d.terminal_is_cli) "cli.pty.stream" else "terminal.stream", json);
        try d.terminal_pane_streams.append(d.a, .{ .pane = node.pane, .worker = worker });
    }
}

fn drainPaneStreams(d: *D) void {
    var i: usize = 0;
    while (i < d.terminal_pane_streams.items.len) : (i += 1) {
        const q = d.terminal_pane_streams.items[i].worker;
        while (q.take()) |node| {
            defer node.deinit();
            // A closed pane fails its stream (PaneNotFound); the layout reply
            // already removed it, so a pane stream error is not shown.
            const result = node.outcome.rpc catch break;
            if (result.response.value.@"error" != null) break;
            applyPaneUpdate(d, &d.terminal_pane_streams.items[i], result) catch |err| d.notice(@errorName(err));
            if (i >= d.terminal_pane_streams.items.len or d.terminal_pane_streams.items[i].worker != q) return;
        }
    }
}

/// Apply one update of an extra pane stream to the VT of that pane.
pub fn applyPaneUpdate(d: *D, ps: *PaneStream, result: root.app.ipc_client.CallResult) !void {
    const update = try result.decode(struct {
        raw: ?Str = null,
        seq: i64 = 0,
        reset: bool = false,
        replay: bool = false,
        cols: u16 = 0,
        rows: u16 = 0,
        ended: bool = false,
        active: i32 = 0,
        pane: i32 = 0,
        layout_rev: i64 = 0,
        cwd: Str = "",
        title: Str = "",
        location: Str = "",
    }, d.a);
    defer update.deinit();
    const u = update.value;
    if (u.seq > 0 and u.seq <= ps.seq) return;
    if (u.seq > 0) ps.seq = u.seq;
    const pane = ps.pane;
    const term = &d.pane.terminal;
    if (u.active > 0) {
        d.terminal_pane = u.active;
        term.active_pane = u.active;
    }
    if (u.layout_rev > term.layout_rev) try requestTerminalLayout(d, u.layout_rev);
    if (term.paneView(pane)) |view| {
        if ((u.reset or u.replay) and u.cols > 0 and u.rows > 0) view.resizeVtForReplay(u.cols, u.rows) catch {};
        if (u.reset) try view.feed("\x1b[0m\x1b[3J\x1b[2J\x1b[H");
        if (u.raw) |b64| if (b64.len > 0) {
            const dec = std.base64.standard.Decoder;
            const decoded = try d.a.alloc(u8, try dec.calcSizeForSlice(b64));
            defer d.a.free(decoded);
            try dec.decode(decoded, b64);
            try view.feed(decoded);
        };
    }
    _ = try term.notePaneTitle(pane, u.title, if (u.location.len > 0) u.location else u.cwd);
    if (u.ended) {
        try term.markPaneEnded(pane);
        if (term.allPanesEnded()) return endTerminal(d);
        try requestTerminalLayout(d, null);
    }
    d.c.requestFrame();
}

/// Methods whose reply is the layout state (docs/terminal-panes.md).
fn isPaneLayoutMethod(method: Str) bool {
    for ([_]Str{ "layout", "split", "closePane", "focus", "ratio" }) |name| {
        if (method.len == "terminal.".len + name.len and std.mem.startsWith(u8, method, "terminal.") and std.mem.endsWith(u8, method, name)) return true;
        if (method.len == "cli.pty.".len + name.len and std.mem.startsWith(u8, method, "cli.pty.") and std.mem.endsWith(u8, method, name)) return true;
    }
    return false;
}

fn isNotFoundRpcError(err: root.app.ipc_client.framing.RpcError) bool {
    return same(err.code, "not_found") or same(err.message, "NotFound") or same(err.message, "PaneNotFound");
}

fn isTerminalSessionRpc(method: Str) bool {
    return std.mem.startsWith(u8, method, "cli.pty.") or
        same(method, "cli.send") or
        same(method, "cli.reopen") or
        same(method, "cli.relaunch") or
        same(method, "terminal.attach") or
        same(method, "terminal.input") or
        same(method, "terminal.resize") or
        isPaneLayoutMethod(method);
}

fn clearCliStatusPending(pending: *?u64, completed_ticket: u64) void {
    if (pending.*) |gate_ticket| {
        if (completed_ticket >= gate_ticket) pending.* = null;
    }
}

fn matchesCurrentTerminalReply(
    a: std.mem.Allocator,
    method: Str,
    params_json: Str,
    reply_ticket: u64,
    active_is_cli: bool,
    active_target: Str,
    active_attach_ticket: ?u64,
    active_session_ticket: u64,
) bool {
    if (active_target.len == 0) return false;
    const is_attach = same(method, "terminal.attach") or same(method, "cli.pty.attach");
    if (is_attach) {
        return active_attach_ticket != null and active_attach_ticket.? == reply_ticket;
    }
    if (active_session_ticket != 0 and reply_ticket < active_session_ticket) return false;
    const req_is_cli = std.mem.startsWith(u8, method, "cli.");
    if (req_is_cli != active_is_cli) return false;
    const req = parse(struct { ThreadID: Str = "", block_id: Str = "" }, a, params_json) catch return false;
    const target = if (req_is_cli) req.block_id else req.ThreadID;
    return target.len != 0 and same(target, active_target);
}

pub fn applyTerminalUpdate(d: *D, result: root.app.ipc_client.CallResult) !bool {
    const update = try result.decode(struct {
        frame: ?TerminalFrame = null,
        raw: ?Str = null,
        seq: i64 = 0,
        reset: bool = false,
        replay: bool = false,
        cols: u16 = 0,
        rows: u16 = 0,
        ended: bool = false,
        active: i32 = 0,
        pane: i32 = 0,
        layout_rev: i64 = 0,
        cwd: Str = "",
        title: Str = "",
        location: Str = "",
        remote_target: Str = "",
        agent: Str = "",
    }, d.a);
    defer update.deinit();
    if (update.value.frame) |f| {
        if (f.Sequence > 0 and f.Sequence <= d.terminal_seq) return false;
        const pane_changed = d.terminal_pane != f.Active;
        d.terminal_seq = f.Sequence;
        d.terminal_pane = f.Active;
        if (try paintTerminal(d, f) or pane_changed) d.c.requestFrame();
    } else if (update.value.raw != null or update.value.seq > 0 or update.value.ended) {
        if (update.value.seq > 0 and update.value.seq <= d.terminal_seq) return false;
        const pane_changed = d.terminal_pane != update.value.active;
        if (update.value.seq > 0) d.terminal_seq = update.value.seq;
        d.terminal_pane = update.value.active;
        if (update.value.active > 0 and d.pane.terminal.hasLayout()) d.pane.terminal.active_pane = update.value.active;
        if (update.value.pane > 0 and d.pane.terminal.root_pane == 0) {
            d.pane.terminal.root_pane = update.value.pane;
            try syncPaneStreams(d);
        }
        if (update.value.layout_rev > d.pane.terminal.layout_rev) try requestTerminalLayout(d, update.value.layout_rev);
        // A split terminal ends only when every pane in the layout has ended
        // (docs/terminal-panes.md, Amendment 1). An ended pane keeps its screen.
        if (update.value.ended and d.pane.terminal.hasLayout()) {
            const id = if (update.value.pane > 0) update.value.pane else d.pane.terminal.root_pane;
            try d.pane.terminal.markPaneEnded(id);
            if (!d.pane.terminal.allPanesEnded()) {
                try requestTerminalLayout(d, null);
                d.c.requestFrame();
                return true;
            }
            try endTerminal(d);
            return true;
        }
        const was_ended = d.terminal_ended;
        var meta_changed = d.terminal_ended != update.value.ended or d.pane.terminal.exited != update.value.ended;
        d.terminal_ended = update.value.ended;
        d.pane.terminal.exited = update.value.ended;
        if (update.value.ended and !was_ended) {
            try endTerminal(d);
            return true;
        }
        var grid_changed = false;
        if ((update.value.reset or update.value.replay) and update.value.cols > 0 and update.value.rows > 0) {
            d.pane.terminal.resizeVtForReplay(update.value.cols, update.value.rows) catch {};
        }
        if (update.value.reset) {
            try d.pane.terminal.feed("\x1b[0m\x1b[3J\x1b[2J\x1b[H");
            grid_changed = true;
        }
        if (update.value.raw) |b64| if (b64.len > 0) {
            const dec = std.base64.standard.Decoder;
            if (dec.calcSizeForSlice(b64)) |sz| {
                const decoded = try d.a.alloc(u8, sz);
                defer d.a.free(decoded);
                if (dec.decode(decoded, b64)) |_| {
                    if (decoded.len > 0) {
                        // Coalesce all chunks arriving in a single UI turn directly into
                        // libghostty-vt; paintTerminal's refreshGrid snapshots once in-place
                        // instead of allocating & diffing the full grid on every chunk.
                        try d.pane.terminal.feed(decoded);
                        if (d.work.surface == .terminal) if (d.config.on_first_terminal_output) |f| {
                            d.config.on_first_terminal_output = null;
                            f();
                        };
                        grid_changed = true;
                    }
                } else |_| {}
            } else |_| {}
        };
        const vt_title = if (d.pane.terminal.grid) |g| meaningfulTerminalTitle(g.title) else "";
        const live_title = fallback(update.value.title, fallback(vt_title, update.value.location));
        const live_sub = if (update.value.remote_target.len > 0 and !same(update.value.remote_target, live_title))
            update.value.remote_target
        else
            fallback(update.value.location, update.value.cwd);
        if (live_sub.len > 0 and (d.pane.terminal.cwd_hint.len == 0 or !same(d.pane.terminal.cwd_hint, live_sub))) {
            d.pane.terminal.cwd_hint = try d.own(live_sub);
            meta_changed = true;
        }
        if (update.value.remote_target.len > 0 and (d.pane.terminal.host_label.len == 0 or !same(d.pane.terminal.host_label, update.value.remote_target))) {
            d.pane.terminal.host_label = try d.own(update.value.remote_target);
            meta_changed = true;
        }
        // Immediately reflect live title / SSH host / CWD changes in the active CLI sidebar tab & top header.
        if (d.terminal_is_cli and d.terminal_target.len > 0) {
            const live_cwd = if (update.value.remote_target.len > 0 and !same(update.value.remote_target, live_title))
                update.value.remote_target
            else
                update.value.cwd;
            for (@constCast(d.work.cli_tabs)) |*tab| {
                if (!same(tab.block_id, d.terminal_target)) continue;
                if (live_title.len > 0 and !same(tab.title, live_title)) {
                    tab.title = try d.own(live_title);
                    meta_changed = true;
                }
                if (live_cwd.len > 0 and !same(tab.cwd, live_cwd)) {
                    tab.cwd = try d.own(live_cwd);
                    meta_changed = true;
                }
                if (!same(tab.live_agent, update.value.agent)) {
                    tab.live_agent = try d.own(update.value.agent);
                    meta_changed = true;
                }
                break;
            }
        }
        if (meta_changed or grid_changed or pane_changed) d.c.requestFrame();
    }
    return false;
}
const Style = struct { fg: u32 = 0, bg: u32 = 0, a: u8 = 0 };
const TermRun = struct { x: usize = 0, t: Str = "", s: Style = .{} };
const TermRow = struct { i: usize = 0, runs: ?[]const TermRun = null };
const TerminalFrame = struct {
    Sequence: i64 = 0,
    BaseSequence: i64 = 0,
    Active: i32 = 0,
    Panes: ?[]const struct {
        ID: i32 = 0,
        Ended: bool = false,
        Title: Str = "",
        Cwd: Str = "",
        Location: Str = "",
        RemoteTarget: Str = "",
        Cursor: struct { Row: i32 = 0, Col: i32 = 0, Visible: bool = true, Shape: i32 = 0 } = .{},
        Rows: ?[]const TermRow = null,
        History: ?[]const TermRow = null,
    } = null,
};
fn color(out: *std.Io.Writer, v: u32, fg: bool) !void {
    if (v == 0) return;
    const k: u8 = if (fg) 38 else 48;
    if (v <= 256) try out.print(";{d};5;{d}", .{ k, v - 1 }) else try out.print(";{d};2;{d};{d};{d}", .{ k, (v >> 16) & 255, (v >> 8) & 255, v & 255 });
}
fn emitRuns(out: *std.Io.Writer, row_1based: ?usize, runs: []const TermRun) !void {
    var col: usize = 0;
    for (runs) |run| {
        if (row_1based) |r1| {
            try out.print("\x1b[{d};{d}H\x1b[0", .{ r1, run.x + 1 });
        } else {
            if (run.x > col) {
                try out.writeAll("\x1b[0m");
                for (0..run.x - col) |_| try out.writeByte(' ');
            }
            try out.writeAll("\x1b[0");
            col = run.x + run.t.len;
        }
        for ([_]u8{ 1, 2, 3, 4, 7, 8, 9 }, 0..) |attr, i| if (run.s.a & (@as(u8, 1) << @intCast(i)) != 0) try out.print(";{d}", .{attr});
        try color(out, run.s.fg, true);
        try color(out, run.s.bg, false);
        try out.writeByte('m');
        try out.writeAll(run.t);
    }
}
fn paintTerminal(d: *D, frame: TerminalFrame) !bool {
    var bytes: std.Io.Writer.Allocating = .init(d.a);
    defer bytes.deinit();
    const out = &bytes.writer;
    var meta_changed = false;
    for (frame.Panes orelse &.{}) |pane| {
        if (pane.ID != frame.Active) continue;
        if (d.terminal_ended != pane.Ended or d.pane.terminal.exited != pane.Ended) meta_changed = true;
        d.terminal_ended = pane.Ended;
        d.pane.terminal.exited = pane.Ended;
        if (pane.Title.len > 0) try out.print("\x1b]0;{s}\x07", .{pane.Title});
        const loc = if (pane.Location.len > 0) pane.Location else pane.Cwd;
        if (loc.len > 0) {
            if (d.pane.terminal.cwd_hint.len == 0 or !same(d.pane.terminal.cwd_hint, loc)) {
                d.pane.terminal.cwd_hint = try d.own(loc);
                meta_changed = true;
            }
        }
        if (pane.RemoteTarget.len > 0) {
            if (d.pane.terminal.host_label.len == 0 or !same(d.pane.terminal.host_label, pane.RemoteTarget)) {
                d.pane.terminal.host_label = try d.own(pane.RemoteTarget);
                meta_changed = true;
            }
        }
        if (frame.BaseSequence == 0) {
            try out.writeAll("\x1b[2J\x1b[H");
            // Replay scrollback history into libghostty-vt so native scrollback works immediately.
            if (pane.History) |hist| {
                for (hist) |hrow| {
                    try emitRuns(out, null, hrow.runs orelse &.{});
                    try out.writeAll("\x1b[0m\r\n");
                }
            }
        }
        for (pane.Rows orelse &.{}) |row| {
            try out.print("\x1b[{d};1H\x1b[0m\x1b[2K", .{row.i + 1});
            try emitRuns(out, row.i + 1, row.runs orelse &.{});
        }
        if (pane.Cursor.Shape > 0 and pane.Cursor.Shape <= 6) try out.print("\x1b[{d} q", .{pane.Cursor.Shape});
        try out.print("\x1b[0m\x1b[{d};{d}H{s}", .{ pane.Cursor.Row + 1, pane.Cursor.Col + 1, if (pane.Cursor.Visible) "\x1b[?25h" else "\x1b[?25l" });
    }
    const grid_changed = try d.pane.terminal.feedChanged(bytes.written());
    return meta_changed or grid_changed;
}
/// The store submits a cached quota request after draining a reconnect batch.
pub fn drainStore(d: *D, queue: *root.app.worker.AsyncWorker) !usize {
    const prev_connected = d.store.connected;
    d.catalog.catalog_refresh = d.store.refresh_catalog;
    const revision = d.store.dirty_any;
    const budget_ns: i96 = if (d.quit) 0 else 6 * std.time.ns_per_ms;
    const count = try d.store.drainAsyncResultsBudget(queue, budget_ns);
    if (revision != d.store.dirty_any) try d.agentic.sync(d);
    if (d.catalog.catalog_refresh and d.store.connected and !d.store.refresh_catalog) quotaSubmitted(d);
    if (d.restart_phase == .reconnecting) {
        const pid = if (d.store.daemon) |info| info.value.PID else 0;
        const fresh = d.store.info_revision != d.restart_info_rev and
            (d.restart_pid < 0 or root.app.daemon.isDaemonSuccessor(d.restart_pid, pid));
        if (d.store.connected and fresh) {
            d.restart_phase = .idle;
            d.recovering = false;
            d.noticeKindIcon(.success, root.app.i18n.tr(d.modal.language(), .restart_complete), .check_circle);
        } else if (std.Io.Clock.awake.now(d.io).toMilliseconds() >= d.reconnect_deadline_ms) {
            d.restart_phase = .idle;
            d.noticeKind(.err, root.app.i18n.tr(d.modal.language(), .restart_failed));
        }
    }
    if (d.store.connected) {
        if (!prev_connected and d.was_connected) {
            if (d.recovering and d.restart_phase == .idle) d.noticeKindIcon(.success, d.work.tr("Reconnected", "已重新连接"), .wifi);
            // A daemon restart drops all sessions, so terminal mode checks the list again.
            if (d.work.surface == .terminal) d.terminal_ensure = true;
            // A spawn sent before the drop gets no reply.
            d.cli_spawn_in_flight = false;
            d.work.cli_starting = false;
        }
        d.recovering = false;
        if (d.store.refresh_storage) {
            d.store.refresh_storage = false;
            if (d.modal.open and d.modal.tab == .data_storage) d.rpc("storage.stats", null) catch {};
        }
        if (!prev_connected) {
            const reconnecting = d.was_connected;
            d.was_connected = true;
            bots.refresh(d) catch |err| d.noticeError(err);
            d.catalog.branches_dirty = true;
            d.rpc("updater.status", null) catch {};
            d.rpc("computer.status", null) catch {};
            d.rpc("computer.check_update", .{ .force = false }) catch {};
            d.rpc("relay.status", null) catch {};
            @import("tailnet.zig").refresh(d) catch {};
            d.rpc("sandbox.config.get", .{}) catch {};
            d.rpc("dag.run.list", .{ .limit = 20 }) catch {};
            if (d.modal.open and d.modal.tab != .sandbox and d.modal.tab != .relay and d.modal.tab != .about) {
                loadTab(d, d.modal.tab) catch {};
            }
            if (d.work.workspace_open and d.work.surface.chrome().workspace_pane and
                (reconnecting or d.pane_reload_pending or (d.pane.tab == .files and !d.files_loaded_live and d.files_refresh_ticket == 0)))
            {
                d.pane_reload_pending = false;
                d.pane_reload_retries = 0;
                d.pane_reload_after_ms = 0;
                loadPane(d) catch {};
            }
        } else if (d.pane_reload_pending and d.starter == null and d.files_refresh_ticket == 0 and
            std.Io.Clock.awake.now(d.io).toMilliseconds() >= d.pane_reload_after_ms)
        {
            d.pane_reload_pending = false;
            d.pane_reload_retries +|= 1;
            d.pane_reload_after_ms = 0;
            loadPane(d) catch {};
        }
    }
    if (revision != d.store.dirty_any) if (d.store.snapshot) |snap| {
        d.consumePendingNotifiedThread();
        d.notifications.observeSnapshot(snap.value, .{
            .active_thread = d.store.active_thread,
            .zh = d.modal.language() != .en,
            .window_focused = d.notifications.window_focused,
            .window_minimized = if (d.window) |wnd| wnd.isMinimized() else false,
            .settings_open = d.modal.open,
            .in_chat_mode = d.work.mode == .chat,
            .uses_sessions = d.work.surface.usesSessions(),
            .live_window = d.window != null,
        }, d.modal.data.settings.notifications);
    };
    d.modal.data.notification_permission_denied = d.notifications.os_denied;
    return count;
}

pub fn quotaSubmitted(d: *D) void {
    d.catalog.quota_requests += 1;
}

pub fn beginManualQuotaRefresh(d: *D, count: usize) void {
    const m = &d.catalog;
    m.manual_quota_pending += count;
    m.manual_quota_had_error = false;
    m.quotas_refresh_error = "";
    m.quotas_refresh_ok = false;
    d.work.quotas_loading = true;
    d.c.requestFrame();
}

pub fn setStorageMaintainResult(d: *D, ok: bool, msg: Str) void {
    const m = &d.catalog;
    var msg_arena = std.heap.ArenaAllocator.init(d.a);
    const copied = msg_arena.allocator().dupe(u8, msg) catch msg;
    const dest = &m.arenas[@backingInt(Slot.storage_maintain)];
    if (dest.*) |*old| old.deinit();
    dest.* = msg_arena;
    m.storage_maintaining = false;
    m.storage_maintain_ok = ok;
    m.storage_maintain_status = copied;
    d.noticeKindIcon(if (ok) .success else .err, copied, if (ok) .check_circle else null);
    d.c.requestFrame();
}

fn formatStorageMaintainSummary(d: *D, a: std.mem.Allocator, v: p.StorageMaintainResult) !Str {
    const zh = d.modal.language() != .en;
    const total_freed = v.db.freed_bytes +| v.artifacts_freed_bytes +| v.native_cache_freed_bytes;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    if (total_freed >= 1024) {
        if (v.db.db_bytes_before > 0 and v.db.db_bytes_after > 0 and v.db.db_bytes_after < v.db.db_bytes_before) {
            try out.print(a, "{s} · {s} {Bi:.1} ({Bi:.1} → {Bi:.1})", .{
                if (zh) "数据库压缩完成" else "Database compacted",
                if (zh) "释放" else "freed",
                @as(u64, @intCast(total_freed)),
                @as(u64, @intCast(v.db.db_bytes_before)),
                @as(u64, @intCast(v.db.db_bytes_after)),
            });
        } else {
            try out.print(a, "{s} · {s} {Bi:.1}", .{
                if (zh) "数据库压缩完成" else "Database compacted",
                if (zh) "释放" else "freed",
                @as(u64, @intCast(total_freed)),
            });
        }
    } else if (v.db.compacted_runs > 0 or v.db.pruned_events > 0 or v.db.pruned_commands > 0 or
        v.db.pruned_snapshot_artifacts > 0 or v.artifacts_deleted > 0 or v.auto_archived_threads > 0 or
        v.native_sessions_evicted > 0 or v.db.vacuumed)
    {
        try out.appendSlice(a, if (zh) "数据库维护与压缩完成" else "Database maintenance complete");
    } else if (v.db.db_bytes_after > 0) {
        try out.print(a, "{s} ({Bi:.1})", .{
            if (zh) "数据库已处于最佳状态，无需额外压缩" else "Database is already compact",
            @as(u64, @intCast(v.db.db_bytes_after)),
        });
    } else {
        try out.appendSlice(a, if (zh) "数据库已处于最佳状态，无需额外压缩" else "Database is already compact");
    }
    if (v.db.compacted_runs > 0) {
        try out.print(a, " · {s} {d}", .{ if (zh) "压缩运行" else "compacted runs", v.db.compacted_runs });
    }
    if (v.auto_archived_threads > 0) {
        try out.print(a, " · {s} {d}", .{ if (zh) "归档会话" else "archived threads", v.auto_archived_threads });
    }
    if (v.artifacts_deleted > 0) {
        try out.print(a, " · {s} {d}", .{ if (zh) "清理产物" else "cleaned artifacts", v.artifacts_deleted });
    }
    if (v.native_sessions_evicted > 0) {
        try out.print(a, " · {s} {d}", .{ if (zh) "清理缓存" else "evicted caches", v.native_sessions_evicted });
    }
    return out.toOwnedSlice(a);
}

pub fn setManualQuotaError(d: *D, msg: Str) void {
    const m = &d.catalog;
    var err_arena = std.heap.ArenaAllocator.init(d.a);
    const copied = err_arena.allocator().dupe(u8, msg) catch "Refresh failed";
    const dest = &m.arenas[@backingInt(Slot.quota_err)];
    if (dest.*) |*old| old.deinit();
    dest.* = err_arena;
    m.quotas_refresh_error = copied;
    m.manual_quota_had_error = true;
    m.quotas_refresh_ok = false;
    d.c.requestFrame();
}

pub fn finishManualQuotaRequest(d: *D, err_msg: ?Str) void {
    const m = &d.catalog;
    if (err_msg) |msg| {
        // A refresh interrupted by shutdown has no valid result to display.
        if (d.restart_phase == .idle) setManualQuotaError(d, msg) else m.manual_quota_had_error = true;
    }
    m.manual_quota_pending -|= 1;
    if (m.manual_quota_pending == 0) {
        if (!m.manual_quota_had_error) {
            m.quotas_refresh_ok = true;
            // Surface provider-level quota errors if all providers failed or any reported an error.
            for (m.quotas) |q| {
                if (q.@"error".len > 0) {
                    const name = if (q.provider_name.len > 0) q.provider_name else q.provider_id;
                    var buf: [256]u8 = undefined;
                    const detail = std.fmt.bufPrint(&buf, "{s}: {s}", .{ name, q.@"error" }) catch q.@"error";
                    setManualQuotaError(d, detail);
                    break;
                }
            }
        }
    }
    d.work.quotas_loading = m.manual_quota_pending > 0;
    d.c.requestFrame();
}

pub fn applyCachedProbe(d: *D, bytes: Str) void {
    var arena = std.heap.ArenaAllocator.init(d.a);
    errdefer arena.deinit();
    const a = arena.allocator();
    var map = parse(p.Map(p.RuntimeInfo), a, bytes) catch {
        arena.deinit();
        return;
    };
    const runtimes = map.map.values();
    const health = a.alloc(root.studio.hud_dashboard.Health, runtimes.len) catch {
        arena.deinit();
        return;
    };
    for (map.map.keys(), runtimes, health) |key, *rt, *dst| {
        rt.ID = key;
        dst.* = .{ .runtime = key, .available = rt.Available };
    }
    const idx = @backingInt(Slot.probe);
    if (d.catalog.arenas[idx]) |*old| old.deinit();
    d.catalog.arenas[idx] = arena;
    d.studio.hud.health = health;
    d.catalog.runtimes = runtimes;
    d.work.runtimes = runtimes;
    d.modal.data.runtimes = runtimes;
    d.studio.dag.runtimes = runtimes;
}

fn createsThread(method: Str) bool {
    return same(method, "thread.create") or same(method, "thread.fork");
}

pub fn selectsOnReply(method: Str) bool {
    return createsThread(method) or same(method, "project.import") or same(method, "project.create") or same(method, "project.clone");
}

fn maySelect(d: *D, ticket: u64) bool {
    return ticket >= d.scope_start and ticket >= d.navigation_ticket and !d.work.bot_active;
}

// The user can navigate away while a new thread is being created. Deliver
// the message to its own thread, but never steal a later selection.
fn threadCreated(d: *D, node: *const Item, bytes: Str, message: ?root.Message) !void {
    var arena = std.heap.ArenaAllocator.init(d.a);
    defer arena.deinit();
    const thread = try parse(p.Thread, arena.allocator(), bytes);
    if (thread.ID.len == 0 or thread.ProjectID.len == 0) return error.InvalidThreadReply;
    const select = maySelect(d, node.ticket);
    if (message) |msg| {
        if (!same(thread.ProjectID, msg.project) or same(thread.ID, msg.params.ThreadID)) return error.InvalidThreadReply;
        const create = same(node.method, "thread.create");
        if (create and select) {
            d.new_perm_mode = "";
            d.new_service_tier = "";
            d.new_orchestrator = null;
            d.work.compose.clearNewSessionOptions(thread.ProjectID);
        }
        var body = msg.params;
        body.ThreadID = thread.ID;
        body.WorkspaceToken = if (thread.WorkspaceToken.len > 0) thread.WorkspaceToken else null;
        // send() itself restores the newly created thread's draft on failure.
        if (d.send(thread.ProjectID, body, false)) |_| {
            if (create and !d.modal.data.settings.title_generator.disabled and std.mem.trim(u8, body.Text, " \t\r\n").len > 0) {
                d.generateTitle(thread.ID, .{ .prompt = body.Text, .title = thread.Title }) catch {};
            }
        } else |err| d.notice(@errorName(err));
    }
    d.store.refresh_snapshot = true;
    if (select) d.select(thread.ProjectID, thread.ID) catch |err| d.notice(@errorName(err));
}

fn restoreMessage(d: *D, msg: root.Message) void {
    d.work.compose.restore(d.a, msg.project, msg.params) catch |err| d.notice(@errorName(err));
    d.c.requestFrame();
}

fn answerUnconfirmed(d: *D, params: p.TextParams) void {
    d.finishAsyncAnswer(params, false);
    d.notice(d.work.tr("Delivery unconfirmed. Check the conversation before retrying.", "未确认回答是否送达，请先检查会话再重试。"));
}

pub fn completion(ctx: ?*anyopaque, node: *const Item) void {
    const d: *D = @ptrCast(@alignCast(ctx.?));
    if (d.work.title_jobs.remove(node.ticket)) d.c.requestFrame();
    d.catalog.catalog_refresh = d.catalog.catalog_refresh or d.store.refresh_catalog;
    if (d.async_answers.fetchRemove(node.ticket)) |entry| {
        var params = entry.value.value;
        defer entry.value.deinit();
        // A transport failure does not mean the agent rejected the answer.
        const result = node.outcome.rpc catch return answerUnconfirmed(d, params);
        if (result.response.value.@"error") |err| {
            if (same(node.method, "run.steer") and same(err.code, "conflict")) {
                params.RunID = "";
                d.sendAsyncAskAnswer(params) catch |failure| d.notice(@errorName(failure));
                return;
            }
            if (same(err.message, "SteerDeliveryUnknown")) return answerUnconfirmed(d, params);
        }
        d.finishAsyncAnswer(params, result.response.value.@"error" == null);
    }
    if (d.messages.fetchRemove(node.ticket)) |entry| {
        const msg = entry.value.value;
        defer entry.value.deinit();
        const result = node.outcome.rpc catch null;
        if (result == null or result.?.response.value.@"error" != null) {
            restoreMessage(d, msg);
        } else if (createsThread(node.method)) {
            threadCreated(d, node, result.?.response.value.result.bytes, msg) catch {
                restoreMessage(d, msg);
                d.notice(d.work.tr("Invalid session response. Your draft has been restored.", "会话返回异常，已恢复草稿。"));
            };
            return;
        }
    }
    consume(d, node) catch |err| d.notice(@errorName(err));
}
pub fn isTransientDaemonError(err: anyerror) bool {
    return root.app.daemon.isTransientIpcError(err) or err == error.DaemonStartTimeout or
        err == error.DaemonShutdownTimeout or err == error.Canceled;
}

fn isBootstrapRead(method: Str) bool {
    return same(method, "snapshot") or same(method, "ping") or same(method, "settings.get") or same(method, "probe") or same(method, "providers.quotas");
}

fn parse(comptime T: type, a: std.mem.Allocator, bytes: Str) !T {
    return std.json.parseFromSliceLeaky(T, a, bytes, p.parse_options);
}

fn parseListOrWrapped(comptime T: type, comptime Wrapper: type, comptime field: []const u8, a: std.mem.Allocator, bytes: Str) ![]const T {
    const trimmed = std.mem.trim(u8, bytes, " \t\r\n");
    if (trimmed.len == 0 or trimmed[0] == 'n') return &.{};
    if (trimmed[0] == '[') return (try parse(?[]const T, a, trimmed)) orelse &.{};
    const wrapped = try parse(Wrapper, a, trimmed);
    return @field(wrapped, field) orelse &.{};
}

pub fn refreshCli(d: *D) !void {
    if (d.worker == null) return;
    try d.rpc("cli.status", null);
    if (d.work.cli_host_label.len == 0 or d.work.cli_shell_label.len == 0) try loadTab(d, .cli_terminal);
}

/// Queue a `cli.status` refresh and gate `syncTerminal` until that specific
/// `cli.status` request (or a newer one) finishes. Only arms the gate after
/// `d.submit("cli.status", null)` succeeds so a failed enqueue never strands it.
pub fn refreshCliGated(d: *D) !void {
    if (d.worker == null) return;
    const ticket = try d.submit("cli.status", null);
    d.catalog.cli_status_pending_ticket = ticket;
    if (d.work.cli_host_label.len == 0 or d.work.cli_shell_label.len == 0) try loadTab(d, .cli_terminal);
}

fn refreshOpenedCli(d: *D, focus: bool) !void {
    try refreshCliGated(d);
    if (focus) d.terminal_focus_ticket = d.catalog.cli_status_pending_ticket;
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

fn meaningfulTerminalTitle(raw: Str) Str {
    const t = std.mem.trim(u8, raw, " \t\r\n");
    if (t.len == 0) return "";
    if (same(t, "~") or std.mem.startsWith(u8, t, "~/") or std.mem.startsWith(u8, t, "~\\")) return "";
    if (t[0] == '/') return "";
    if (t.len >= 3 and std.ascii.isAlphabetic(t[0]) and t[1] == ':' and (t[2] == '\\' or t[2] == '/')) return "";
    return t;
}

const CliRow = struct {
    block_id: Str,
    parent_id: Str = "",
    title: Str = "",
    live_title: Str = "",
    live_location: Str = "",
    live_remote_target: Str = "",
    live_agent: Str = "",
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
    program_status_color: Str = "",
    status_color: Str = "",
};

fn parseOptionalHexColor(raw: Str) ?root.ui.theme.Color {
    const s = std.mem.trim(u8, raw, " \t\r\n#");
    if (s.len != 6 and s.len != 8) return null;
    const v = std.fmt.parseUnsigned(u32, s, 16) catch return null;
    if (s.len == 6) {
        return .{
            @as(f32, @floatFromInt((v >> 16) & 0xFF)) / 255.0,
            @as(f32, @floatFromInt((v >> 8) & 0xFF)) / 255.0,
            @as(f32, @floatFromInt(v & 0xFF)) / 255.0,
            1.0,
        };
    }
    return .{
        @as(f32, @floatFromInt((v >> 24) & 0xFF)) / 255.0,
        @as(f32, @floatFromInt((v >> 16) & 0xFF)) / 255.0,
        @as(f32, @floatFromInt((v >> 8) & 0xFF)) / 255.0,
        @as(f32, @floatFromInt(v & 0xFF)) / 255.0,
    };
}

fn projectCliStatus(d: *D, a: std.mem.Allocator, bytes: Str) !void {
    const status = try parse(struct { tabs: ?[]const CliRow = null, last_spawned_block_id: Str = "", capabilities: ?CliCapabilities = null }, a, bytes);
    const rows = status.tabs orelse &.{};
    const tabs = try a.alloc(root.wb.CliTab, rows.len);
    var focused: Str = "";
    for (rows, tabs) |row, *tab| {
        const title = fallback(row.live_title, fallback(row.live_location, row.title));
        const cwd = if (row.live_remote_target.len > 0 and !same(row.live_remote_target, title))
            row.live_remote_target
        else
            fallback(row.live_cwd, row.cwd);
        tab.* = .{
            .block_id = row.block_id,
            .title = title,
            .agent_kind = row.agent_kind,
            .live_agent = row.live_agent,
            .host_kind = fallback(row.host_kind, row.host_id),
            .host_label = row.host_label,
            .shell_label = row.shell_label,
            .cwd = cwd,
            .project_id = row.project_id,
            .live = row.live,
            .exited = row.exited != null,
            .program_status_color = parseOptionalHexColor(fallback(row.program_status_color, row.status_color)),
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
    // A status reply that left before the spawn reply can still show 0 tabs.
    if (tabs.len != 0 or !d.cli_spawn_in_flight) d.work.cli_starting = false;
    d.catalog.status_caps = status.capabilities orelse .{};
    d.catalog.prefer_config_caps = false;
    projectCliLabels(d);
}

/// Refresh upstream metadata, retaining local toggles, agent restrictions and
/// extensions. On first discovery, also keep models explicitly entered in the
/// wizard that the endpoint doesn't advertise. Retired preset rows can drop.
pub fn discoveredModels(a: std.mem.Allocator, json: ?[]const u8, id: Str, response: std.json.Value, wizard_defaults: ?[]const p.CustomModelEntry) !std.json.Value {
    if (response != .object) return error.InvalidModels;
    var models = response.object.get("models") orelse .null;
    if (models == .null) models = .{ .array = std.json.Array.init(a) };
    if (models != .array) return error.InvalidModels;
    if (models.array.items.len == 0) return models;
    const saved = try parse(struct { settings: struct { model_providers: ?[]const struct { id: Str, models: ?[]const std.json.Value = null } = null } }, a, json orelse return models);
    for (saved.settings.model_providers orelse &.{}) |provider| {
        if (!same(id, provider.id)) continue;
        var original: std.StringArrayHashMapUnmanaged(std.json.Value) = .empty;
        for (provider.models orelse &.{}) |configured| {
            if (configured != .object) continue;
            const key = configured.object.get("id") orelse continue;
            if (key == .string) try original.put(a, key.string, configured);
        }
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        for (models.array.items) |*row| {
            if (row.* != .object) return error.InvalidModels;
            const key = row.object.get("id") orelse return error.InvalidModels;
            if (key != .string or (try seen.getOrPut(a, key.string)).found_existing) return error.InvalidModels;
            const configured = original.get(key.string) orelse {
                try row.object.put(a, "enabled", .{ .bool = true });
                continue;
            };
            var fields = configured.object.iterator();
            while (fields.next()) |kv| {
                const name = kv.key_ptr.*;
                const value = kv.value_ptr.*;
                if (same(name, "agents") and value == .array and value.array.items.len > 0) {
                    var clean = std.json.Array.init(a);
                    for (value.array.items) |it| {
                        if (it == .string and same(p.canonicalRuntimeId(it.string), "agy")) continue;
                        try clean.append(it);
                    }
                    if (clean.items.len > 0) try row.object.put(a, name, .{ .array = clean });
                } else if (same(name, "enabled") or !row.object.contains(name) and !isModelField(name)) {
                    try row.object.put(a, name, value);
                }
            }
            if (configured.object.get("agents")) |agents| {
                if (agents == .array and agents.array.items.len != 0 and !row.object.contains("agents"))
                    try row.object.put(a, "enabled", .{ .bool = false });
            }
        }
        if (wizard_defaults) |defaults| {
            for (original.keys(), original.values()) |key, entry| {
                if (seen.contains(key)) continue;
                for (defaults) |preset| {
                    if (same(key, preset.id)) break;
                } else try models.array.append(entry);
            }
        }
        break;
    }
    return models;
}

fn isModelField(name: Str) bool {
    inline for (@typeInfo(p.CustomModelEntry).@"struct".field_names) |field| {
        if (same(name, field)) return true;
    }
    return false;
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

fn setSandboxStatusError(d: *D, msg: Str) void {
    const m = &d.catalog;
    var err_arena = std.heap.ArenaAllocator.init(d.a);
    const owned = err_arena.allocator().dupe(u8, msg) catch {
        err_arena.deinit();
        m.sandbox_test_result = null;
        m.sandbox_status = "Failed to load isolation backends";
        d.c.requestFrame();
        return;
    };
    m.sandbox_test_result = null;
    m.sandbox_status = owned;
    const dest = &m.arenas[@backingInt(Slot.sandbox_test)];
    if (dest.*) |*old| old.deinit();
    dest.* = err_arena;
    d.c.requestFrame();
}

fn fileSaved(d: *D, node: *const Item) !void {
    const active = d.pane.files.save_ticket == node.ticket;
    const files = if (active) &d.pane.files else d.project_drafts.pendingSave(node.ticket) orelse return;
    const open_next = active and files.switch_after_save;
    files.save_ticket = null;
    files.switch_after_save = false;
    defer d.c.requestFrame();
    const result = node.outcome.rpc catch |err| {
        d.notice(d.work.tr("Could not confirm the save. Your edits are still here.", "未确认保存结果，已保留编辑内容。"));
        if (!isTransientDaemonError(err)) d.noticeError(err);
        return;
    };
    if (result.response.value.@"error") |err| {
        if (same(err.message, "StaleWorkspaceRevision")) {
            d.notice(d.work.tr("Workspace changed. Your edits are still here. Reopen the file before saving.", "工作区已变化，编辑内容已保留。请重新打开文件并核对后再保存。"));
            d.store.refresh_snapshot = true;
        } else if (same(err.message, "DigestMismatch")) {
            d.notice(d.work.tr("The file changed on disk. Your edits are still here.", "磁盘上的文件已变化，保存失败，已保留编辑内容。"));
        } else {
            var buf: [384]u8 = undefined;
            d.notice(err.noticeText(&buf));
        }
        return;
    }
    var arena = std.heap.ArenaAllocator.init(d.a);
    defer arena.deinit();
    const a = arena.allocator();
    const request = try parse(p.File, a, node.params_json);
    const saved = try parse(p.File, a, result.response.value.result.bytes);
    if (saved.Digest.len == 0 or !same(request.Path, saved.Path) or !same(request.Text, saved.Text) or
        !try files.acceptSave(request.Digest, saved)) return error.InvalidSaveReply;
    if (open_next and !files.dirty()) {
        const path = files.pending_open_path orelse return;
        try @import("actions.zig").openDocument(d, path, files.pending_first, files.pending_last, false);
    }
}

const FingerprintJob = root.settings.FingerprintJob;

fn fingerprintById(d: *D, job_id: Str) ?*FingerprintJob {
    // An empty ID asks the daemon for its latest job, possibly another client's.
    if (job_id.len == 0) return null;
    var it = d.catalog.fingerprint_jobs.valueIterator();
    while (it.next()) |job| {
        if (job.status.isRunning() and same(job.status.job_id, job_id)) return job;
    }
    return null;
}

fn requestFingerprint(d: *D, job: *FingerprintJob, cancel: bool) !void {
    if (!job.status.isRunning() or job.status.job_id.len == 0) return;
    // Coalesce progress events while a status call is in flight. A cancel
    // supersedes that call, so its late reply can no longer restore progress.
    if (!cancel and job.ticket != null) {
        job.refresh = true;
        return;
    }
    const method = if (cancel) "providers.fingerprint.cancel" else "providers.fingerprint.status";
    job.ticket = try d.submit(method, p.ProviderFingerprintJobParams{ .job_id = job.status.job_id });
    job.refresh = false;
}

pub fn fingerprintAction(d: *D, job_id: Str, cancel: bool) !void {
    const job = fingerprintById(d, job_id) orelse return;
    try requestFingerprint(d, job, cancel);
}

fn fingerprintReply(d: *D, node: *const Item) !void {
    var it = d.catalog.fingerprint_jobs.valueIterator();
    const job = while (it.next()) |entry| {
        if (entry.ticket == node.ticket) break entry;
    } else return;
    job.ticket = null;
    const starting = same(node.method, "providers.fingerprint.start");
    defer if (d.modal.fingerprint_open) d.c.requestFrame();
    const reply = node.outcome.rpc catch |err| {
        if (!starting) return err;
        job.status = .{ .phase = "failed", .@"error" = @errorName(err) };
        return;
    };
    var arena = std.heap.ArenaAllocator.init(d.a);
    errdefer arena.deinit();
    const a = arena.allocator();
    const status: p.ProviderFingerprintStatus = if (reply.response.value.@"error") |err| blk: {
        if (!starting) {
            arena.deinit();
            d.notice(err.message);
            return;
        }
        break :blk .{ .phase = "failed", .@"error" = try a.dupe(u8, err.message) };
    } else blk: {
        const next = parse(p.ProviderFingerprintStatus, a, reply.response.value.result.bytes) catch |err| {
            if (starting) job.status = .{ .phase = "failed", .@"error" = @errorName(err) };
            return err;
        };
        // A restarted daemon may no longer own the requested job. Never
        // convert a stale status lookup into an implicit new round.
        if (next.job_id.len == 0 or same(next.phase, "idle"))
            break :blk .{ .phase = "failed", .@"error" = "FingerprintJobExpired" };
        if (!starting and !same(next.job_id, job.status.job_id)) {
            arena.deinit();
            return;
        }
        break :blk next;
    };
    job.deinit();
    job.arena = arena;
    arena = .init(d.a);
    job.status = status;
    // The first progress event can arrive before the start acknowledgement.
    if (starting or job.refresh) try requestFingerprint(d, job, false);
}

fn consume(d: *D, node: *const Item) !void {
    switch (node.outcome) {
        .events => |batch| {
            var workspace_dirty = false;
            var studio_dirty = false;
            var bot_dirty = false;
            // DAGRun* events change runs only: reload the run list, not the canvas.
            var dag_runs_dirty = false;
            var cli_dirty = false;
            var browser_dirty = false;
            var browser_reveal = false;
            var quota_dirty = false;
            var auth_dirty = false;
            var auth_finished = false;
            var pi_auth_finished = false;
            var auth_finished_rt: Str = "";
            var fingerprint_dirty = false;
            for (batch.value orelse &.{}) |ev| {
                if (same(ev.kind, "BotChanged") or std.mem.startsWith(u8, ev.kind, "Project") or
                    (same(ev.kind, "RunFinished") and d.bots.chatView().state.bots.len > 0) or
                    ((d.work.bot_active or d.bots.view.open) and bots.affectsState(ev.kind))) bot_dirty = true;
                quota_dirty = quota_dirty or same(ev.kind, "QuotaUpdated");
                browser_dirty = browser_dirty or same(ev.kind, "browser.updated") or same(ev.kind, "browser.handoff");
                browser_reveal = browser_reveal or ((same(ev.kind, "browser.handoff") or same(ev.kind, "browser.reveal")) and
                    same(ev.thread_id, d.store.active_thread));
                const dag_run_event = std.ascii.startsWithIgnoreCase(ev.kind, "dagrun");
                dag_runs_dirty = dag_runs_dirty or dag_run_event;
                studio_dirty = studio_dirty or (!dag_run_event and std.ascii.startsWithIgnoreCase(ev.kind, "dag")) or std.ascii.startsWithIgnoreCase(ev.kind, "board");
                cli_dirty = cli_dirty or std.ascii.startsWithIgnoreCase(ev.kind, "cli.");
                const finished = same(ev.kind, "RunFinished");
                if (finished) d.catalog.branches_dirty = true;
                workspace_dirty = workspace_dirty or finished or same(ev.kind, "FileSaved") or same(ev.kind, "FileDeleted") or same(ev.kind, "TurnChanges");
                if (same(ev.kind, "RuntimeAuthUpdated")) auth_dirty = true;
                if (same(ev.kind, "TailnetMatchChanged")) {
                    d.catalog.tailnet.status_ticket = 0;
                    @import("tailnet.zig").refresh(d) catch {};
                }
                if (d.subagentInspecting() and d.catalog.subagent_timeline_thread.len > 0 and same(ev.thread_id, d.catalog.subagent_timeline_thread)) {
                    d.catalog.subagent_timeline_dirty = true;
                }
                if (same(ev.kind, "RuntimeInstallFinished")) {
                    try d.rpc("runtime.install.status", null);
                    if (ev.thread_id.len > 0) {
                        try d.rpc("probe", p.ProbeParams{ .Runtime = ev.thread_id, .CachedOnly = true });
                    }
                    try d.rpc("probe", p.ProbeParams{ .Runtime = ev.thread_id, .Force = true });
                }
                if (same(ev.kind, "ComputerInstallFinished")) {
                    try d.rpc("computer.status", null);
                    try d.rpc("computer.check_update", .{ .force = false });
                }
                if (same(ev.kind, "RuntimeAuthFinished")) {
                    auth_dirty = true;
                    if (same(ev.thread_id, "pi")) {
                        pi_auth_finished = true;
                        continue;
                    }
                    auth_finished = true;
                    if (ev.thread_id.len > 0) auth_finished_rt = ev.thread_id;
                }
                if (same(ev.kind, "RuntimeAuthExpired")) {
                    auth_finished = true;
                    if (ev.thread_id.len > 0) auth_finished_rt = ev.thread_id;
                    try d.rpc("providers.oauth.status", null);
                }
                if (same(ev.kind, "ProviderFingerprintUpdated")) {
                    if (fingerprintById(d, ev.thread_id)) |job| {
                        job.refresh = true;
                        fingerprint_dirty = true;
                    }
                }
            }
            if (fingerprint_dirty) {
                var jobs = d.catalog.fingerprint_jobs.valueIterator();
                while (jobs.next()) |job| {
                    if (job.refresh) try requestFingerprint(d, job, false);
                }
            }
            if (bot_dirty) try bots.refresh(d);
            if (auth_dirty) try requestAuthStatus(d);
            if (pi_auth_finished) {
                // The daemon has already re-read auth.json. Show it on the fast
                // query lane, then refresh Pi's model list in the background.
                try d.rpc("probe", p.ProbeParams{ .Runtime = "pi", .CachedOnly = true });
                try d.rpc("probe", p.ProbeParams{ .Runtime = "pi" });
            }
            if (auth_finished) {
                if (auth_finished_rt.len > 0) {
                    if (same(auth_finished_rt, "codex")) {
                        // Show daemon's fast local auth.json refresh immediately while
                        // the full live quota/models probe runs in the background.
                        try d.rpc("probe", p.ProbeParams{ .Runtime = auth_finished_rt, .CachedOnly = true });
                    }
                    try d.rpc("probe", p.ProbeParams{ .Runtime = auth_finished_rt, .Force = true });
                } else {
                    try d.rpc("probe", p.ProbeParams{ .Force = true });
                }
            }
            if (quota_dirty and !d.store.refresh_catalog) {
                try d.rpc("probe", p.ProbeParams{ .CachedOnly = true });
                try d.rpc("providers.quotas", p.ProviderQuotasParams{ .cached_only = true });
            }
            if (browser_reveal) {
                // Use the foreground lane, ahead of slow Git and file reads.
                try d.rpc("browser.state", p.BrowserStatusParams{ .thread_id = d.store.active_thread });
            } else if (browser_dirty and d.work.workspace_open and d.pane.tab == .browser) try browserStatus(d);
            if (workspace_dirty and d.work.workspace_open and d.pane.tab != .terminal and d.pane.tab != .browser) try loadPane(d);
            if (workspace_dirty) d.refresh_change_summary = !(d.work.workspace_open and d.pane.tab == .changes);
            if (cli_dirty) try refreshCli(d);
            if (studio_dirty) {
                try loadStudio(d);
            } else if (dag_runs_dirty and d.worker != null) {
                // The sidebar lists DAG runs in every mode, so a deleted or
                // finished run must leave the list outside the DAG view too.
                try loadDagRuns(d);
            }
            return;
        },
        .connection => |err| {
            if (err != null and node.recovery_poll) d.recovery_due = true;
            return;
        },
        .history_loaded => return,
        .pending => unreachable,
        .rpc => {},
    }
    const method = node.method;
    if (!agentic.currentReply(d, method, node.params_json)) {
        // A binding delta may beat the RPC reply that caused it. Only
        // display the pending-turn notice for that exact *new* binding.
        if (same(method, "agenticfs.new") or same(method, "agenticfs.switch")) {
            if (node.outcome.rpc) |reply| {
                if (reply.response.value.@"error" != null) return;
                const change = try p.parse(p.WorkspaceSelection, d.a, reply.response.value.result.bytes);
                defer change.deinit();
                const selected = change.value.current orelse return;
                if (change.value.pending_next_turn and same(selected.WorkspaceToken, agentic.view(d, d.store.active_thread).token))
                    d.notice(d.work.tr("The next turn will use the selected workspace.", "下一轮将使用所选工作区。"));
            } else |_| {}
        }
        return;
    }
    if (same(method, "agenticfs.activate") and node.ticket == d.agentic.activation) {
        if (node.outcome.rpc) |reply| {
            if (reply.response.value.@"error" != null) d.agentic.activation = null;
        } else |_| d.agentic.activation = null;
    }
    if (same(method, "file.save")) return fileSaved(d, node);
    const document = if (same(method, "file")) d.file_request else null;
    if (same(method, "file")) {
        if (document == null or document.?.ticket != node.ticket or node.ticket < d.scope_start) return;
        d.file_request = null;
    }
    if (std.mem.startsWith(u8, method, "tailnet.")) return @import("tailnet.zig").complete(d, node);
    if (std.mem.startsWith(u8, method, "bot.")) return bots.complete(d, node);
    if (std.mem.startsWith(u8, method, "providers.fingerprint.")) return fingerprintReply(d, node);
    const m = &d.catalog;
    // Always reload the authoritative global setting, including after a
    // stale-revision rejection or a lost reply. It has no project snapshot.
    if (same(method, "agenticfs.configure")) d.store.refresh_settings = true;
    const settings_patch = same(method, "settings.patch") or same(method, "runtimes.save") or
        same(method, "providers.save") or same(method, "providers.delete");
    const project_patch = same(method, "project.settings.save") or same(method, "project.settings.reset");
    if (m.computer_poll == node.ticket) m.computer_poll = null;
    if (m.install_poll == node.ticket) m.install_poll = null;
    if (m.auth_poll == node.ticket) m.auth_poll = null;
    const agent_target = agentTarget(d, node.ticket);
    if (try agentAck(d, node, agent_target)) return;
    if (m.missing_models_probe == node.ticket) m.missing_models_probe = null;
    const github_load = gitHubLoad(d, method);
    if (github_load) |load| {
        if (node.ticket < d.scope_start or (load.ticket != 0 and load.ticket != node.ticket)) return;
        if (load == &d.pane.git.detail_load) {
            const selected = d.pane.git.selected_item orelse return;
            if ((selected.kind == .issues) != same(method, "github.issue.detail")) return;
            if (d.pane.git.pending_pr_link) |url| {
                defer d.pane.git.clearPRLink();
                if (!matchesPRLink(d, url, node)) {
                    d.pane.git.selected_item = null;
                    load.* = .{};
                    d.c.requestFrame();
                    // A different repo or an unavailable gh login must not
                    // redirect the user to an unrelated PR with the same ID.
                    if (d.work.workspace_open and d.pane.tab == .github) {
                        try root.ui.platform.openUrl(d.a, url);
                        try loadPane(d);
                    }
                    return;
                }
            }
        }
        // Decode failures and remote errors must leave a retryable state.
        if (load.ticket != 0) load.status = .failed;
        d.c.requestFrame();
    }
    const attach = same(method, "terminal.attach") or same(method, "cli.pty.attach");
    const cli_mutation = same(method, "cli.spawn") or same(method, "cli.reopen") or same(method, "cli.close") or same(method, "cli.focus");
    // A newer status can satisfy the same gate. Consume the request even on
    // error, so a retry or an unrelated refresh cannot acquire focus later.
    const focus_terminal = if (d.terminal_focus_ticket) |ticket|
        ticket == node.ticket or (same(method, "cli.status") and ticket == m.cli_status_pending_ticket and node.ticket > ticket)
    else
        false;
    if (focus_terminal) d.terminal_focus_ticket = null;
    // A tab can be closed and reselected while its first attach is still in flight.
    if (attach and node.ticket != d.terminal_attach_ticket) return;
    const is_manual_quota = m.manual_quota_pending > 0 and
        ((same(method, "providers.quotas") and std.mem.indexOf(u8, node.params_json, "\"force\":true") != null) or
            (same(method, "probe") and std.mem.indexOf(u8, node.params_json, "\"ManualQuota\":true") != null));
    var manual_quota_done = false;
    defer if (is_manual_quota and !manual_quota_done) finishManualQuotaRequest(d, "Invalid quota response");
    if (same(method, "providers.quotas")) {
        m.quota_requests -|= 1;
        d.work.quotas_loading = m.manual_quota_pending > 0;
    }
    const branch_query = same(method, "git.branches");
    const git_mutation = same(method, "git.action") or same(method, "git.sync") or same(method, "git.checkout");
    const worktree_request = branch_query or git_mutation or same(method, "files");
    if (worktree_request and node.ticket < m.worktree_scope_start) return;
    if (branch_query) {
        if (node.ticket < m.branch_ticket) return;
        m.branches_loading = false;
        d.c.requestFrame();
    }
    if (same(method, "runtime.commands")) return runtimeCommandsReply(d, node);
    if (provider_sync.consume(d, node)) return;
    const surface_ensure = same(method, "browser.ensure") and m.browser_recovery.ticket == node.ticket;
    if (!surface_ensure and same(method, "browser.ensure") and std.mem.indexOf(u8, node.params_json, "\"force\":true") == null) return;
    if (surface_ensure) {
        m.browser_recovery.ticket = null;
        d.c.requestFrame();
    }
    if (std.mem.startsWith(u8, method, "browser.") and node.ticket < d.scope_start) return;
    if (same(method, "browser.site_data")) return siteDataReply(d, node);
    if (same(method, "cli.spawn")) {
        d.cli_spawn_in_flight = false;
        if (node.outcome.rpc) |_| {} else |_| d.work.cli_starting = false;
    }
    if (same(method, "cli.status")) clearCliStatusPending(&m.cli_status_pending_ticket, node.ticket);
    if (same(method, "extensions.get") or same(method, "extensions.save")) {
        if (same(method, "extensions.save") and m.extensions_save_ticket == node.ticket) {
            m.extensions_save_ticket = null;
            if (node.ticket < m.extensions_ticket) {
                // A reload for the current project overtook a pending write.
                // Fetch that scope again without installing the old response.
                d.rpc("extensions.get", extensionsQuery(d)) catch {};
                return;
            }
        }
        if (node.ticket < m.extensions_ticket) return;
        if (same(method, "extensions.save")) {
            // Roll back optimistic values on a failed save. Refresh in case
            // an earlier edit succeeded while the latest one was pending.
            m.extensions_preview = null;
            d.c.requestFrame();
            const failed = if (node.outcome.rpc) |res| res.response.value.@"error" != null else |_| true;
            if (failed) d.rpc("extensions.get", extensionsQuery(d)) catch {};
        }
    }
    const result = node.outcome.rpc catch |err| {
        if (surface_ensure) return browser.failed(d, err);
        if (same(method, "updater.check")) {
            showUpdateHint(d);
            return;
        }
        if (same(method, "computer.list_tools") or same(method, "computer.install.status") or same(method, "thread.markers")) return;
        if (same(method, "history")) return childHistoryFailed(d, node.ticket);
        if (same(method, "files")) {
            const matches_refresh = d.files_refresh_ticket != 0 and node.ticket == d.files_refresh_ticket;
            if (matches_refresh) {
                d.files_refresh_ticket = 0;
                d.pane.files.files_refreshing = false;
            }
            if ((matches_refresh or !d.files_loaded_live) and
                d.work.workspace_open and d.pane.tab == .files and
                (isTransientDaemonError(err) or d.starter != null or d.restart_phase != .idle or !d.store.connected))
            {
                if (d.store.connected and d.starter == null and d.restart_phase == .idle) {
                    if (d.pane_reload_retries < 4) {
                        d.pane_reload_pending = true;
                        d.pane_reload_after_ms = std.Io.Clock.awake.now(d.io).toMilliseconds() + 250;
                        d.c.scheduleWake(0.25);
                    }
                } else {
                    d.pane_reload_pending = true;
                    d.pane_reload_after_ms = 0;
                }
                d.c.requestFrame();
                return;
            }
        }
        if (same(method, "changes")) d.pane.files.refreshing = false;
        if (same(method, "thread.generate_title")) {
            if (std.mem.indexOf(u8, node.params_json, "\"Force\":true") == null) return;
        }
        if (same(method, "codex.quota.reset")) {
            m.codex_reset_busy = false;
            m.codex_reset_error = @errorName(err);
        }
        if (is_manual_quota) {
            manual_quota_done = true;
            finishManualQuotaRequest(d, @errorName(err));
        }
        if (same(method, "sandbox.config.get") and (!isTransientDaemonError(err) or d.store.connected)) {
            setSandboxStatusError(d, @errorName(err));
        }
        if (same(method, "storage.maintain")) {
            var nbuf: [256]u8 = undefined;
            const prefix = d.modal.local("Database maintenance failed", "数据库维护失败");
            const msg = std.fmt.bufPrint(&nbuf, "{s}: {s}", .{ prefix, @errorName(err) }) catch prefix;
            setStorageMaintainResult(d, false, msg);
            return;
        }
        if (settings_patch or project_patch or same(method, "settings.save") or same(method, "cli.config.save")) d.store.refresh_settings = true;
        if (same(method, "shutdown")) {
            if (d.restart_phase != .shutdown) return;
            if (isTransientDaemonError(err)) {
                d.restart_phase = .queued;
                return;
            }
            d.restart_phase = .idle;
            d.noticeKind(.err, root.app.i18n.tr(d.modal.language(), .restart_failed));
            return;
        }
        if (attach) stopTerminal(d);
        if (cli_mutation) try refreshCli(d);
        if (isTransientDaemonError(err)) {
            if (same(method, "ping") and d.restart_phase == .reconnecting and !d.restart_ping_retried) {
                d.restart_ping_retried = true;
                d.store.refresh_info = true;
            }
            if (same(method, "probe")) m.catalog_refresh = true;
            if (isBootstrapRead(method) or d.starter != null or d.restart_phase != .idle or !d.store.connected) return;
        }
        return err;
    };
    if (result.response.value.@"error") |err| {
        if (surface_ensure) return browser.failed(d, error.BrowserEngineNotRunning);
        if (d.restart_phase != .idle and (same(method, "probe") or same(method, "providers.quotas")) and same(err.message, "Canceled")) return;
        // An older daemon has no layout or markers method; a gone terminal has no layout.
        if (same(method, "terminal.layout") or same(method, "cli.pty.layout") or same(method, "thread.markers")) return;
        // A CLI/session terminal that exited or closed on the daemon while an attach, input,
        // reopen, or pane command was in flight returns NotFound/PaneNotFound. Only tear down
        // the active terminal if this reply still targets the currently attached session/block.
        if (isTerminalSessionRpc(method) and isNotFoundRpcError(err)) {
            const matches_current = matchesCurrentTerminalReply(
                d.c.temp(),
                method,
                node.params_json,
                node.ticket,
                d.terminal_is_cli,
                d.terminal_target,
                d.terminal_attach_ticket,
                d.terminal_session_ticket,
            );
            if (matches_current and (attach or !same(err.message, "PaneNotFound"))) {
                stopTerminal(d);
            }
            if (std.mem.startsWith(u8, method, "cli.")) {
                if (matches_current) {
                    try refreshCliGated(d);
                } else {
                    try refreshCli(d);
                }
            }
            return;
        }
        if (same(method, "history")) return childHistoryFailed(d, node.ticket);
        if (same(method, "updater.check")) {
            showUpdateHint(d);
            return;
        }
        if (same(method, "computer.list_tools") or same(method, "thread.markers")) return;
        if (same(method, "files")) {
            const matches_refresh = d.files_refresh_ticket != 0 and node.ticket == d.files_refresh_ticket;
            if (matches_refresh) {
                d.files_refresh_ticket = 0;
                d.pane.files.files_refreshing = false;
            }
            if (same(err.message, "DaemonRestarting")) {
                if ((matches_refresh or !d.files_loaded_live) and
                    d.work.workspace_open and d.pane.tab == .files)
                {
                    if (d.pane_reload_retries < 4) {
                        d.pane_reload_pending = true;
                        d.pane_reload_after_ms = std.Io.Clock.awake.now(d.io).toMilliseconds() + 250;
                        d.c.scheduleWake(0.25);
                    }
                    d.c.requestFrame();
                }
                return;
            }
        }
        if (same(method, "changes")) d.pane.files.refreshing = false;
        if (same(method, "thread.generate_title")) {
            if (std.mem.indexOf(u8, node.params_json, "\"Force\":true") == null) return;
        }
        if (same(method, "codex.quota.reset")) {
            m.codex_reset_busy = false;
            var err_arena = std.heap.ArenaAllocator.init(d.a);
            m.codex_reset_error = err_arena.allocator().dupe(u8, err.message) catch "Reset failed";
            const dest = &m.arenas[@backingInt(Slot.codex_reset)];
            if (dest.*) |*old| old.deinit();
            dest.* = err_arena;
        }
        if (same(method, "sandbox.config.get")) {
            setSandboxStatusError(d, if (err.message.len > 0) err.message else err.code);
        }
        if (is_manual_quota) {
            manual_quota_done = true;
            finishManualQuotaRequest(d, if (err.message.len > 0) err.message else err.code);
        }
        if (same(method, "storage.maintain")) {
            var nbuf: [384]u8 = undefined;
            const detail = err.noticeText(&nbuf);
            setStorageMaintainResult(d, false, detail);
            return;
        }
        if (settings_patch or project_patch or same(method, "settings.save") or same(method, "cli.config.save")) d.store.refresh_settings = true;
        if (same(method, "shutdown")) {
            if (d.restart_phase != .shutdown) return;
            d.restart_phase = .idle;
            d.noticeKind(.err, root.app.i18n.tr(d.modal.language(), .restart_failed));
            return;
        }
        if (attach) stopTerminal(d);
        if (cli_mutation) try refreshCli(d);
        if (same(method, "thread.delete") and same(err.code, "conflict")) {
            d.notice(root.app.i18n.tr(d.modal.language(), .delete_session_running));
            return;
        }
        if (same(err.message, "MethodNotFound") and d.store.outdated_version) {
            d.notice(d.modal.local("Backend is outdated — click Restart in the top bar.", "后端版本较旧，请点击顶部重启图标更新后端。"));
        } else {
            // "GhCommandFailed: <first gh stderr line>" when the daemon sent a detail.
            var nbuf: [384]u8 = undefined;
            d.notice(err.noticeText(&nbuf));
        }
        return;
    }
    if (same(method, "shutdown")) {
        if (d.restart_phase == .shutdown) {
            if (result.peer_pid) |pid| d.restart_pid = pid;
            d.restart_phase = .queued;
        }
        return;
    }
    const bytes = result.response.value.result.bytes;
    if (same(method, "browser.visible")) return;
    if (same(method, "browser.status") and same(bytes, "null")) return;
    if ((d.work.bot_active or d.bots.view.open) and (settings_patch or same(method, "probe") or same(method, "providers.oauth.logout") or same(method, "providers.oauth.start"))) try bots.refresh(d);
    if (settings_patch) {
        // A compact acknowledgement avoids putting a full, potentially
        // credential-bearing SettingsState in the command receipt table.
        d.store.refresh_settings = true;
        const receipt = try p.parse(p.SettingsChange, d.a, bytes);
        defer receipt.deinit();
        if (receipt.value.probe) try d.rpc("probe", .{});
        if (receipt.value.quotas) try d.rpc("providers.quotas", .{});
        return;
    }
    if (project_patch) {
        invalidateRuntimeCommands(d);
        d.store.refresh_settings = true;
        try d.rpc("extensions.get", extensionsQuery(d));
        return;
    }
    if (same(method, "settings.get") or same(method, "settings.save")) {
        if (node.ticket < m.settings_ticket) return;
        if (m.cli_save_ticket) |cli_ticket| {
            if (same(method, "settings.get") and node.ticket > cli_ticket) {
                if (m.deferred_settings_save) return @import("actions.zig").resumeSettingsSave(d, bytes);
                m.cli_save_ticket = null;
            } else if (m.deferred_settings_save) return;
        }
        if (m.settings_json == null or !same(m.settings_json.?, bytes)) {
            m.replaceSettingsJson(d.a, try d.a.dupe(u8, bytes));
            d.c.requestFrame();
        }
        if (d.config.persist) d.bootstrap.updateSettings(d.a, bytes);
        m.settings_ticket = node.ticket;
        if (same(method, "settings.save")) {
            // Settings saves may invalidate the daemon's cached runtime catalogs.
            try d.rpc("probe", .{});
            try d.rpc("providers.quotas", .{});
        }
        return;
    }
    if (same(method, "snapshot")) {
        if (d.config.persist and d.store.snapshot != null and !d.store.timeline_pending and !d.store.bootstrap_hydrated) {
            // Defer compact tail serialization to `syncBootstrapSnapshot()` on startup flush,
            // idle settle, and exit so completed turns stay fresh without stalling frames.
            d.bootstrap.dirty = true;
        }
        // Browser state can arrive before the first project/thread snapshot.
        try projectBrowserTabs(d, m.browser_tabs);
        if (m.first_snapshot and d.store.snapshot != null) {
            m.first_snapshot = false;
            try checkHiddenHandoff(d);
            if (d.work.surface.usesSessions()) try refreshCli(d);
            const snap = if (d.store.snapshot) |s| s.value else return;
            const projects = snap.Projects orelse &.{};
            const threads = snap.Threads orelse &.{};
            const has_active_project = d.store.active_project.len != 0 and for (projects) |proj| {
                if (same(proj.ID, d.store.active_project)) break true;
            } else false;
            if (!has_active_project and projects.len != 0) {
                const thread_proj: ?Str = if (d.store.active_thread.len != 0) for (threads) |th| {
                    if (same(th.ID, d.store.active_thread) and th.ProjectID.len != 0) {
                        const valid = for (projects) |proj| {
                            if (same(proj.ID, th.ProjectID)) break true;
                        } else false;
                        if (valid) break th.ProjectID;
                    }
                } else null else null;
                if (thread_proj) |pid| {
                    try d.selectInitialProject(pid, d.store.active_thread);
                } else {
                    const id = projects[0].ID;
                    const tid = for (threads) |t| {
                        if (t.inSessionList() and same(t.ProjectID, id)) break t.ID;
                    } else "";
                    try d.selectInitialProject(id, tid);
                }
            } else if (d.work.workspace_open and d.pane.tab == .files and (d.files_loaded_live or d.files_refresh_ticket != 0)) {
                try syncTerminal(d);
                syncFileWatcher(d);
            } else {
                d.pane_reload_pending = false;
                d.pane_reload_retries = 0;
                d.pane_reload_after_ms = 0;
                try loadPane(d);
            }
        }
        return;
    }
    var arena = std.heap.ArenaAllocator.init(d.a);
    defer arena.deinit();
    const a = arena.allocator();
    if (same(method, "agenticfs.status")) {
        const req = try parse(struct { ThreadID: Str = "" }, a, node.params_json);
        if (!same(req.ThreadID, d.store.active_thread) or node.ticket < d.scope_start) return;
        const status = try parse(p.AgenticFSStatus, a, bytes);
        if (status.protocol != 1) return error.UnsupportedWorkspaceProtocol;
        if (!same(status.workspace_token, agentic.view(d, req.ThreadID).token)) {
            d.store.refresh_snapshot = true;
            return;
        }
        const dest = &m.arenas[@backingInt(Slot.agentic_status)];
        if (dest.*) |*old| old.deinit();
        dest.* = arena;
        arena = .init(d.a);
        d.work.workspace_status = status;
        d.c.requestFrame();
        return;
    }
    if (same(method, "agenticfs.configure")) {
        d.c.requestFrame();
        return;
    }
    if (std.mem.startsWith(u8, method, "agenticfs.")) {
        if (same(method, "agenticfs.preview")) {
            const merge_result = try parse(struct { clean: bool, changes: []const Str, conflicts: []const Str }, a, bytes);
            const msg = if (merge_result.clean)
                try std.fmt.allocPrint(a, "{s} · {d} {s}", .{ d.work.tr("Preview", "预览"), merge_result.changes.len, d.work.tr("files, no conflicts. Validation pending.", "个文件，无冲突，等待验证。") })
            else
                try std.fmt.allocPrint(a, "{s} · {d} {s}", .{ d.work.tr("Preview", "预览"), merge_result.conflicts.len, d.work.tr("conflicts. Target unchanged.", "个冲突，目标保持不变。") });
            d.notice(msg);
        } else if (same(method, "agenticfs.new") or same(method, "agenticfs.switch")) {
            const change = try parse(p.WorkspaceSelection, a, bytes);
            if (change.pending_next_turn) d.notice(d.work.tr("The next turn will use the selected workspace.", "下一轮将使用所选工作区。"));
        }
        d.store.refresh_snapshot = true;
        d.c.requestFrame();
        return;
    }
    if (same(method, "thread.delete")) {
        const params = try parse(p.DeleteThreadParams, a, node.params_json);
        try d.store.dropThread(params.ThreadID);
        // A deleted selection moves like an archived one: to the next thread of the project.
        if (same(params.ThreadID, d.store.active_thread)) try @import("actions.zig").projectSelect(d, d.store.active_project);
        return;
    }
    if (createsThread(method)) return threadCreated(d, node, bytes, null);
    if (same(method, "history")) {
        // The same child can be reselected while an earlier response is pending.
        if (m.subagent_ticket != node.ticket or same(m.subagent_timeline_thread, d.store.active_thread)) return;
        const hist = parse(p.History, a, bytes) catch return childHistoryFailed(d, node.ticket);
        m.subagent_ticket = null;
        const drawer = &d.work.subagent_drawer;
        if (m.subagent_native_run.len > 0) {
            const bytes_rev = hist.NativeBytes orelse hist.CodexBytes;
            const previous = m.subagent_gap;
            m.subagent_gap = null;
            // Never erase a visible child while walking an empty byte range.
            // Accept only a strictly decreasing cursor from the current ticket.
            if (hist.HasOlder and bytes_rev != null and hist.Entries != null and hist.Entries.?.len == 0) {
                const next = hist.Before orelse return;
                if (next <= 0 or (previous != null and next >= previous.?.before)) return;
                m.subagent_gap = .{ .before = next, .revision = if (previous) |gap| gap.revision else bytes_rev.? };
                m.subagent_timeline_dirty = true;
                d.c.requestFrame();
                return;
            }
            if (hist.Entries == null and bytes_rev != null and bytes_rev == m.subagent_bytes) return;
            if (hist.Entries == null and drawer.child_entries.len > 0) return;
            // A child may have appended rows during the backward walk.
            // Cache the tail revision we saw and request the newer tail.
            m.subagent_bytes = if (previous != null and bytes_rev != null) previous.?.revision else bytes_rev;
            if (m.subagent_bytes != bytes_rev) m.subagent_timeline_dirty = true;
            drawer.child_unavailable = bytes_rev == null and !drawer.native_running;
        }
        drawer.child_thread_id = m.subagent_timeline_thread;
        drawer.child_entries = hist.Entries orelse &.{};
        d.c.requestFrame();
        const dest = &m.arenas[@backingInt(Slot.subagent_timeline)];
        if (dest.*) |*old| old.deinit();
        dest.* = arena;
        arena = .init(d.a);
        return;
    }
    if (same(method, "thread.markers") or same(method, "thread.generate_title")) return;
    if (selectsOnReply(method)) {
        const proj = try parse(p.Project, a, bytes);
        d.store.refresh_snapshot = true;
        if (proj.ID.len != 0 and maySelect(d, node.ticket)) try d.select(proj.ID, "");
        return;
    }
    // These results belong to the daemon, even when startup selects a different thread.
    const global = same(method, "probe") or std.mem.startsWith(u8, method, "providers.") or std.mem.startsWith(u8, method, "cli.") or std.mem.startsWith(u8, method, "updater.") or std.mem.startsWith(u8, method, "computer.") or std.mem.startsWith(u8, method, "runtime.") or std.mem.startsWith(u8, method, "extensions.") or std.mem.startsWith(u8, method, "dag.") or std.mem.startsWith(u8, method, "sandbox.") or std.mem.startsWith(u8, method, "relay.") or std.mem.startsWith(u8, method, "storage.") or std.mem.startsWith(u8, method, "usage.") or attach or same(method, "terminal.stop");
    if (!global and !worktree_request and node.ticket < d.scope_start) return;
    // These polls only project the response body. A mutation that shares a
    // slot invalidates its comparison bytes when it replaces that slot below.
    const passive: ?Slot = inline for (.{
        .{ "updater.status", Slot.updater },                .{ "computer.status", Slot.computer },
        .{ "computer.list_tools", Slot.computer_tools },    .{ "runtime.auth.status", Slot.auth_jobs },
        .{ "runtime.install.status", Slot.install_status }, .{ "computer.install.status", Slot.computer_install },
    }) |entry| {
        if (same(method, entry[0])) break entry[1];
    } else null;
    if (std.mem.startsWith(u8, method, "runtime.auth.")) {
        // An empty completion poll can overtake the original "running" reply,
        // even when its body is identical to the preceding idle poll.
        if (node.ticket < m.auth_ticket) return;
        m.auth_ticket = node.ticket;
    }
    if (std.mem.startsWith(u8, method, "runtime.install")) {
        if (node.ticket < m.install_ticket) return;
        m.install_ticket = node.ticket;
    }
    const job_reply = same(method, "computer.install") or same(method, "computer.update") or same(method, "computer.install.cancel") or same(method, "computer.install.status");
    const driver_reply = same(method, "computer.status") or same(method, "computer.check_update") or same(method, "computer.set_enabled") or same(method, "computer.set_config") or same(method, "computer.grant_permissions");
    if (job_reply and node.ticket < @max(m.computer_install_ticket, m.computer_ticket)) return;
    if (driver_reply and node.ticket < m.computer_ticket) return;
    if (job_reply) m.computer_install_ticket = node.ticket;
    if (driver_reply) m.computer_ticket = node.ticket;
    const status_bytes = if (passive) |which| bytes_copy: {
        if (m.status_bytes[@backingInt(which)]) |old| if (same(old, bytes)) return;
        break :bytes_copy try a.dupe(u8, bytes);
    } else null;
    const PostCommit = union(enum) {
        none,
        sync_cli: bool,
        changes_diff: ?Str,
        git_commit_detail: Str,
        git_commit_diffs,
        dag_run_get: Str,
        dag_run_list,
        settings_get,
    };
    var post_commit: PostCommit = .none;
    var reveal: ?p.BrowserReveal = null;
    const slot: Slot = out: {
        if (same(method, "updater.status") or same(method, "updater.check") or same(method, "updater.download") or same(method, "updater.cancel")) {
            const st = try parse(p.AppUpdateState, a, bytes);
            m.updater = st;
            if (same(method, "updater.check")) reportUpdateCheck(d, node);
            break :out .updater;
        }
        if (job_reply) {
            const state = try parse(struct { install: p.ComputerInstallJob }, a, bytes);
            m.computer_install = state.install;
            // Even an identical full status must clear this progress override.
            m.status_bytes[@backingInt(Slot.computer)] = null;
            // A finished event may be lost during reconnect. Re-probe once
            // if the progress reply is the first indication of completion.
            if (!same(state.install.status, "running") and same(method, "computer.install.status") and m.computer_ticket < node.ticket)
                d.rpc("computer.status", null) catch {};
            break :out .computer_install;
        }
        if (driver_reply) {
            m.computer = try parse(p.ComputerState, a, bytes);
            if (node.ticket >= m.computer_install_ticket) {
                m.computer_install_ticket = node.ticket;
                m.computer_install = null;
                m.status_bytes[@backingInt(Slot.computer_install)] = null;
            }
            break :out .computer;
        }
        if (same(method, "computer.list_tools")) {
            const v = try parse(struct { tools: ?[]const struct { name: Str = "" } = null }, a, bytes);
            const raw = v.tools orelse &.{};
            const names = try a.alloc(Str, raw.len);
            for (raw, names) |tool, *dst| dst.* = tool.name;
            m.computer_tools = names;
            break :out .computer_tools;
        }
        if (same(method, "runtime.auth.status") or same(method, "runtime.auth.login") or same(method, "runtime.auth.logout") or same(method, "runtime.auth.cancel") or same(method, "runtime.auth.input")) {
            if (same(method, "runtime.auth.status")) {
                var v = try parse(p.AuthStatusResponse, a, bytes);
                m.auth_jobs = if (v.jobs) |*map| map.map.values() else &.{};
                syncAuth(d, m.auth_jobs, true);
                break :out .auth_jobs;
            }
            // Update auth_jobs immediately when the action RPC itself returns an AuthStatusResponse.
            if (parse(p.AuthStatusResponse, a, bytes)) |parsed_resp| {
                var v = parsed_resp;
                if (v.jobs) |*map| {
                    m.auth_jobs = map.map.values();
                    syncAuth(d, m.auth_jobs, false);
                    break :out .auth_jobs;
                }
            } else |_| {}
            try requestAuthStatus(d);
            return;
        }
        if (same(method, "runtime.install.status") or same(method, "runtime.install") or same(method, "runtime.install.cancel")) {
            const status = try parse(p.InstallStatusResponse, a, bytes);
            if (same(method, "runtime.install") and (status.jobs == null or status.jobs.?.map.count() == 0)) {
                if (agent_target) |i| d.modal.runtime_feedback[i].fail("MethodNotFound");
                d.notice(d.modal.local("Restart the backend to enable CLI updates.", "请重启后台服务以启用 CLI 更新。"));
                return;
            }
            m.install_status = status;
            syncInstall(d, status, same(method, "runtime.install.status"));
            break :out .install_status;
        }
        if (same(method, "providers.oauth.status") or same(method, "providers.oauth.start") or same(method, "providers.oauth.cancel") or same(method, "providers.oauth.logout")) {
            if (same(method, "providers.oauth.status")) {
                var v = try parse(p.ProviderOAuthStatusResponse, a, bytes);
                m.provider_oauth = if (v.providers) |*map| map.map.values() else &.{};
                break :out .provider_oauth;
            }
            try d.rpc("providers.oauth.status", .{});
            return;
        }
        if (same(method, "providers.detect_magpie")) {
            const v = try parse(struct { found: bool = false, base_url: Str = "", version: Str = "", @"error": Str = "" }, a, bytes);
            const magpie_status = if (v.found) try std.fmt.allocPrint(a, "Magpie {s} @ {s}", .{ fallback(v.version, "local"), v.base_url }) else fallback(v.@"error", "Magpie not detected locally");
            m.magpie_base_url = v.base_url;
            m.magpie_status = magpie_status;
            d.noticeKind(if (v.found) .success else .info, m.magpie_status);
            break :out .magpie;
        }
        if (same(method, "extensions.skill.read")) {
            const Req = struct { key: Str = "" };
            const req: Req = parse(Req, a, node.params_json) catch .{};
            const v = try parse(struct { content: Str = "", text: Str = "" }, a, bytes);
            m.skill_editor_key = req.key;
            m.skill_editor_content = fallback(v.content, v.text);
            break :out .skill_content;
        }
        if (same(method, "extensions.pi_market.check_compat")) {
            const Req = struct { spec: Str = "", name: Str = "" };
            const req: Req = parse(Req, a, node.params_json) catch .{};
            const compat = try parse(p.PiCompatReport, a, bytes);
            m.pi_compat_target = fallback(req.spec, req.name);
            m.pi_compat = compat;
            break :out .pi_compat;
        }
        if (branch_query) {
            const v = try parse(p.GitBranchesResult, a, bytes);
            m.branches = v.branches orelse &.{};
            m.branch_head = p.GitHead.resolve(v.current, v.detached, v.commit, m.branches);
            break :out .branches;
        }
        if (same(method, "review.get")) {
            const v = try parse(p.Review, a, bytes);
            const list = try a.alloc(p.Review, 1);
            list[0] = v;
            m.reviews = list;
            break :out .reviews;
        }
        if (same(method, "github.pr.check_log")) {
            const v = try parse(p.GitHubCheckLogResult, a, bytes);
            const v_name = if (v.CheckName.len > 0) v.CheckName else v.Name;
            var merged: std.ArrayList(p.GitHubCheckLogResult) = .empty;
            var replaced = false;
            for (m.check_logs) |old| {
                const old_name = if (old.CheckName.len > 0) old.CheckName else old.Name;
                if (same(old_name, v_name) and (v.RunID.len == 0 or same(old.RunID, v.RunID))) {
                    try merged.append(a, v);
                    replaced = true;
                } else {
                    try merged.append(a, .{
                        .Name = try a.dupe(u8, old.Name),
                        .CheckName = try a.dupe(u8, old.CheckName),
                        .RunID = try a.dupe(u8, old.RunID),
                        .Log = try a.dupe(u8, old.Log),
                        .Truncated = old.Truncated,
                        .Error = try a.dupe(u8, old.Error),
                    });
                }
            }
            if (!replaced) try merged.append(a, v);
            m.check_logs = try merged.toOwnedSlice(a);
            break :out .check_logs;
        }
        if (same(method, "probe")) {
            if (node.ticket < m.probe_ticket) return;
            var map = try parse(p.Map(p.RuntimeInfo), a, bytes);
            const runtimes = map.map.values();
            const params = try parse(p.ProbeParams, a, node.params_json);
            const missing_models = blk: {
                for (map.map.keys(), runtimes) |key, rt| {
                    if (!rt.Available) continue;
                    const is_core = same(key, "codex") or same(key, "agy") or same(key, "claude");
                    if (is_core and (rt.Models == null or rt.Models.?.len == 0)) break :blk true;
                }
                break :blk false;
            };
            if (params.CachedOnly) {
                // Multiple cached replies can describe the same incomplete
                // catalog while the first live probe is still queued or running.
                if (params.Runtime.len == 0 and (runtimes.len < 5 or missing_models) and m.missing_models_probe == null) {
                    m.missing_models_probe = try d.submit("probe", .{});
                }
                if (runtimes.len < m.runtimes.len) return;
            }
            const health = try a.alloc(root.studio.hud_dashboard.Health, runtimes.len);
            for (map.map.keys(), runtimes, health) |key, *rt, *dst| {
                rt.ID = key;
                dst.* = .{ .runtime = key, .available = rt.Available };
            }
            m.probe_ticket = node.ticket;
            d.studio.hud.health = health;
            m.runtimes = runtimes;
            d.work.runtimes = runtimes;
            d.modal.data.runtimes = runtimes;
            d.studio.dag.runtimes = runtimes;
            if (d.config.persist and runtimes.len > 0) d.bootstrap.updateProbe(d.a, bytes);
            if (m.model_refresh_ticket) |rt| if (node.ticket >= rt) {
                m.model_refresh_ticket = null;
                d.noticeKindIcon(.success, d.modal.local("Models refreshed", "模型列表已刷新"), .check_circle);
            };
            break :out .probe;
        }
        if (same(method, "cli.config.get") or same(method, "cli.config.save")) {
            if (same(method, "cli.config.save")) d.store.refresh_settings = true;
            m.config_caps = try parse(CliCapabilities, a, bytes);
            m.prefer_config_caps = true;
            projectCliLabels(d);
            break :out .cli_config;
        }
        if (same(method, "extensions.get") or same(method, "extensions.save")) {
            m.extensions = try parse(p.ExtensionsState, a, bytes);
            m.extensions_preview = null;
            m.extensions_ticket = node.ticket;
            invalidateRuntimeCommands(d);
            break :out .extensions;
        }
        if (same(method, "extensions.probe_mcp")) {
            const v = try parse(struct {
                ok: bool = false,
                server_name: Str = "",
                tools_count: usize = 0,
                latency_ms: i64 = 0,
                @"error": Str = "",
                message: Str = "",
            }, a, bytes);
            const msg = if (v.ok)
                try std.fmt.allocPrint(a, "MCP {s}: OK ({d} tools, {d} ms)", .{ fallback(v.server_name, "server"), v.tools_count, v.latency_ms })
            else
                fallback(v.@"error", fallback(v.message, "MCP probe failed"));
            m.mcp_probe_key = v.server_name;
            m.mcp_probe_status = msg;
            m.mcp_probe_ok = v.ok;
            d.noticeKind(if (v.ok) .success else .err, msg);
            break :out .mcp_probe;
        }
        if (same(method, "extensions.test_hook")) {
            const v = try parse(struct {
                ok: bool = false,
                exit_code: i32 = 0,
                stdout: Str = "",
                stderr: Str = "",
                @"error": Str = "",
            }, a, bytes);
            const msg = if (v.ok)
                try std.fmt.allocPrint(a, "Hook test passed (exit {d})", .{v.exit_code})
            else
                fallback(v.@"error", fallback(v.stderr, "Hook test failed"));
            m.hook_test_status = msg;
            m.hook_test_ok = v.ok;
            d.noticeKind(if (v.ok) .success else .err, msg);
            break :out .hook_test;
        }
        if (same(method, "extensions.pi_market.search")) {
            const v = try parse(struct { packages: ?[]const root.settings.MarketItem = null }, a, bytes);
            m.market = v.packages orelse &.{};
            break :out .market;
        }
        if (std.mem.startsWith(u8, method, "relay.")) {
            m.relay = try parse(p.RelayStatus, a, bytes);
            d.modal.relay_enabled_override = null;
            break :out .relay;
        }
        if (same(method, "sandbox.config.get")) {
            const v = parse(p.SandboxCapabilities, a, bytes) catch |err| {
                setSandboxStatusError(d, @errorName(err));
                return err;
            };
            m.backends = v.backends orelse &.{};
            m.sandbox_policy_preview = v.policy_preview;
            m.sandbox_status = if (m.backends.len == 0)
                d.modal.local("No isolation backends reported by daemon.", "后端未返回任何隔离后端。")
            else
                "";
            break :out .sandbox;
        }
        if (same(method, "providers.quotas")) {
            var q = try parse(p.ProviderQuotasResult, a, bytes);
            const quotas: []const p.ProviderQuotaInfo = if (q.providers) |*map| map.map.values() else &.{};
            const meters = try a.alloc(root.studio.hud_dashboard.Provider, quotas.len);
            for (meters, quotas) |*dst, v| {
                const buckets = if (v.quota) |quota| (quota.buckets orelse &.{}) else &.{};
                const is_builtin_rt = same(v.provider_id, "codex") or same(v.provider_id, "claude") or same(v.provider_id, "agy") or same(v.provider_id, "gemini") or same(v.provider_id, "pi") or same(v.provider_id, "dim");
                dst.* = .{
                    .id = v.provider_id,
                    .name = v.provider_name,
                    .plan = v.plan,
                    .balance = v.balance,
                    .bucket = if (buckets.len != 0) buckets[0] else null,
                    .buckets = buckets,
                    .note = v.balance,
                    .model_provider = !is_builtin_rt,
                    .settings_tab = if (is_builtin_rt) 1 else 10,
                };
            }
            m.quotas = quotas;
            d.work.quotas = quotas;
            d.studio.hud.providers = meters;
            break :out .quota;
        }
        if (same(method, "files")) {
            if (d.files_refresh_ticket != 0 and node.ticket == d.files_refresh_ticket) {
                d.files_refresh_ticket = 0;
                d.pane.files.files_refreshing = false;
            }
            const FilesReq = struct { Path: Str = "" };
            const req: FilesReq = parse(FilesReq, a, node.params_json) catch .{};
            const incoming = if (node.decoded == .files)
                (node.decoded.files.value orelse &.{})
            else
                ((try parse(?[]const p.FileNode, a, bytes)) orelse &.{});
            const nodes = try reconcileFileNodes(a, d.pane.files.nodes, req.Path, incoming);
            var paths: std.ArrayList(Str) = .empty;
            for (nodes) |file| if (!file.Directory and file.Path.len > 0) try paths.append(a, file.Path);
            d.pane.files.nodes = nodes;
            d.pane.files.pruneDirStates(nodes);
            if (d.pane.files.locate_target != null) {
                d.pane.files.ensureLocateAncestorsExpanded() catch {};
                d.c.requestFrame();
            }
            d.work.mention_files = paths.items;
            if (req.Path.len == 0) {
                d.files_loaded_live = true;
                d.pane_reload_pending = false;
                d.pane_reload_retries = 0;
                d.pane_reload_after_ms = 0;
            }
            break :out .files;
        }
        if (document) |request| {
            const incoming_file = try parse(p.File, a, bytes);
            if (incoming_file.Path.len == 0) return error.InvalidFilePath;
            const files = &d.pane.files;
            const same_doc = same(files.path, incoming_file.Path);
            if (request.reload and !same_doc) return;
            if (files.dirty() and (same_doc or request.discard_version != files.editor_version)) {
                if (!same_doc) {
                    try files.setPendingOpen(incoming_file.Path);
                    files.pending_first = request.first;
                    files.pending_last = request.last;
                    files.file_list_visible = false;
                    d.c.requestFrame();
                }
                return;
            }
            if (same_doc) {
                if (try files.reloadDocumentPreservingScroll(incoming_file)) d.c.requestFrame();
            } else {
                try files.loadDocument(incoming_file);
                d.c.requestFrame();
            }
            if (request.first > 0) {
                files.revealLines(request.first, request.last);
                d.c.requestFrame();
            }
            return;
        }
        if (same(method, "file.delete")) {
            if (node.ticket < d.scope_start) return;
            const DelRes = struct { Path: Str = "" };
            const res: DelRes = parse(DelRes, a, bytes) catch .{};
            if (res.Path.len > 0 and d.pane.files.path.len > 0 and (same(d.pane.files.path, res.Path) or isDescendantPath(d.pane.files.path, res.Path))) {
                try d.pane.files.loadDocument(.{});
                d.pane.files.file_list_visible = true;
            }
            d.refresh_change_summary = true;
            try refreshFilesTree(d);
            d.c.requestFrame();
            return;
        }
        if (same(method, "changes")) {
            const changes: []const p.Change = if (node.decoded == .changes) blk: {
                const src = node.decoded.changes.value orelse &.{};
                const dst = try a.alloc(p.Change, src.len);
                for (src, dst) |ch, *out_ch| {
                    out_ch.* = .{
                        .Path = if (ch.Path.len > 0) try a.dupe(u8, ch.Path) else "",
                        .Status = if (ch.Status.len > 0) try a.dupe(u8, ch.Status) else "",
                        .Added = ch.Added,
                        .Removed = ch.Removed,
                        .Binary = ch.Binary,
                    };
                }
                break :blk dst;
            } else ((try parse(?[]const p.Change, a, bytes)) orelse &.{});
            d.pane.files.refreshing = false;
            d.work.changes = .{ .files = changes.len };
            for (changes) |change| {
                d.work.changes.added += change.Added;
                d.work.changes.removed += change.Removed;
            }
            d.pane.files.changes = changes;
            if (d.work.workspace_open and d.pane.tab == .changes) {
                if (changes.len > 0) {
                    const idx = @min(d.pane.files.selected_change, changes.len - 1);
                    d.pane.files.selected_change = idx;
                    post_commit = .{ .changes_diff = changes[idx].Path };
                } else {
                    post_commit = .{ .changes_diff = null };
                }
            }
            break :out .changes;
        }
        if (same(method, "diff")) {
            const diff = if (node.decoded == .file_diff)
                node.decoded.file_diff.value
            else
                try parse(p.FileDiff, a, bytes);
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
            if (d.pane.files.changes.len > 0) {
                const idx = @min(d.pane.files.selected_change, d.pane.files.changes.len - 1);
                if (same(d.pane.files.changes[idx].Path, diff.Path)) {
                    try d.pane.files.diff.setPatch(raw);
                    d.c.requestFrame();
                }
            } else {
                try d.pane.files.diff.setPatch(try std.mem.join(a, "", m.diffs.values()));
                d.c.requestFrame();
            }
            return;
        }
        if (same(method, "git.log")) {
            const LogReq = struct { Skip: i64 = 0 };
            const req: LogReq = parse(LogReq, a, node.params_json) catch .{};
            var incoming = try parse(p.GitLogResult, a, bytes);
            if (req.Skip > 0) {
                if (d.pane.git.log.commits) |prev| if (prev.len > 0) {
                    const add = incoming.commits orelse &.{};
                    var merged = try std.ArrayList(p.GitCommitInfo).initCapacity(a, prev.len + add.len);
                    for (prev) |c_old| {
                        var dup = c_old;
                        dup.hash = try a.dupe(u8, c_old.hash);
                        dup.short_hash = try a.dupe(u8, c_old.short_hash);
                        dup.subject = try a.dupe(u8, c_old.subject);
                        dup.author_name = try a.dupe(u8, c_old.author_name);
                        dup.author_email = try a.dupe(u8, c_old.author_email);
                        if (c_old.parents) |ps| {
                            const ps_copy = try a.alloc(Str, ps.len);
                            for (ps, ps_copy) |par, *pdst| pdst.* = try a.dupe(u8, par);
                            dup.parents = ps_copy;
                        }
                        if (c_old.refs) |rs| {
                            const rs_copy = try a.alloc(@TypeOf(rs[0]), rs.len);
                            for (rs, rs_copy) |rb, *rdst| {
                                rdst.* = rb;
                                rdst.name = try a.dupe(u8, rb.name);
                                rdst.kind = try a.dupe(u8, rb.kind);
                            }
                            dup.refs = rs_copy;
                        }
                        merged.appendAssumeCapacity(dup);
                    }
                    for (add) |c_new| merged.appendAssumeCapacity(c_new);
                    incoming.commits = try merged.toOwnedSlice(a);
                };
            }
            d.pane.git.log = incoming;
            if (req.Skip == 0) {
                const commits = incoming.commits orelse &.{};
                if (commits.len > 0 and d.pane.git.selected_commit == null) {
                    d.pane.git.commit_index = 0;
                    d.pane.git.selected_commit = root.workspace.git_github.commitId(commits[0].hash);
                    d.pane.git.commit_detail = null;
                    d.pane.git.preview_ready = false;
                    d.pane.git.diff_open = false;
                    post_commit = .{ .git_commit_detail = commits[0].hash };
                }
            }
            break :out .log;
        }
        if (git_mutation) {
            if (parse(p.GitActionResult, a, bytes)) |res| {
                if (res.summary.len > 0) d.noticeKind(.success, res.summary);
            } else |_| {}
            try requestBranches(d, d.store.active_project, d.store.active_thread);
            d.refresh_change_summary = true;
            return;
        }
        if (same(method, "git.commit.detail")) {
            const v = try parse(p.GitCommitDetail, a, bytes);
            const hash_copy = try d.a.dupe(u8, v.hash);
            if (m.commit_hash) |old| d.a.free(old);
            m.commit_hash = hash_copy;
            m.clearCommitDiffs(d.a);
            d.pane.git.commit_detail = v;
            post_commit = .git_commit_diffs;
            break :out .commit_detail;
        }
        if (same(method, "git.commit.diff")) {
            const req = try parse(struct { Hash: Str }, a, node.params_json);
            const diff = if (node.decoded == .file_diff)
                node.decoded.file_diff.value
            else
                try parse(p.FileDiff, a, bytes);
            const raw = try patch(a, diff);
            if (m.commit_hash) |active_hash| {
                if (same(active_hash, req.Hash)) {
                    const val = try d.a.dupe(u8, raw);
                    errdefer d.a.free(val);
                    const k = try d.a.dupe(u8, diff.Path);
                    errdefer d.a.free(k);
                    const entry = try m.commit_diffs.getOrPut(d.a, k);
                    if (entry.found_existing) {
                        d.a.free(k);
                        d.a.free(entry.value_ptr.*);
                    }
                    entry.value_ptr.* = val;
                    if (try d.pane.git.setCommitPatch(req.Hash, try std.mem.join(a, "", m.commit_diffs.values()))) d.c.requestFrame();
                    return;
                }
            }
            if (try d.pane.git.setCommitPatch(req.Hash, raw)) d.c.requestFrame();
            return;
        }
        if (same(method, "github.issue.state")) {
            const git = &d.pane.git;
            try d.rpc("github.issue.list", .{ .ProjectID = d.store.active_project, .ThreadID = d.store.active_thread, .State = @tagName(git.hub_state), .Query = std.mem.trim(u8, git.hub_search.text(), " \t\r\n") });
            if (git.selected_item) |item| {
                if (item.kind == .issues) try gitHubDetail(d, item);
            }
            return;
        }
        if (same(method, "github.pr.list") or same(method, "github.issue.list")) {
            const Row = struct {
                Number: i64,
                Title: Str = "",
                Body: Str = "",
                State: Str = "",
                Author: Str = "",
                URL: Str = "",
                UpdatedAt: Str = "",
                IsDraft: bool = false,
                HeadRef: Str = "",
                BaseRef: Str = "",
                Additions: i64 = 0,
                Deletions: i64 = 0,
                ChangedFiles: i64 = 0,
                CommentsCount: i64 = 0,
                ReviewDecision: Str = "",
                CheckSummary: Str = "",
                IsCurrentBranch: bool = false,
                Labels: ?[]const Str = null,
            };
            const v = try parse(struct { PRs: ?[]const Row = null, Issues: ?[]const Row = null, AuthError: Str = "" }, a, bytes);
            const prs = same(method, "github.pr.list");
            const rows = (if (prs) v.PRs else v.Issues) orelse return error.InvalidGitHubList;
            // gh missing or not signed in: the panel shows the reason (same arena as the list).
            (if (prs) &d.pane.git.pr_auth_error else &d.pane.git.issue_auth_error).* = std.mem.trim(u8, v.AuthError, " \t\r\n");
            const items = try a.alloc(root.workspace.git_github.Item, rows.len);
            for (rows, items) |row, *dst| dst.* = .{
                .number = row.Number,
                .title = row.Title,
                .list_body = row.Body,
                .author = row.Author,
                .url = row.URL,
                .updated_at = row.UpdatedAt,
                .status = if (row.IsDraft) .draft else if (std.ascii.eqlIgnoreCase(row.State, "closed")) .closed else if (std.ascii.eqlIgnoreCase(row.State, "merged")) .merged else .open,
                .head_ref = row.HeadRef,
                .base_ref = row.BaseRef,
                .changed_files = row.ChangedFiles,
                .additions = row.Additions,
                .deletions = row.Deletions,
                .comments_count = row.CommentsCount,
                .review_decision = row.ReviewDecision,
                .check_summary = row.CheckSummary,
                .is_current_branch = row.IsCurrentBranch,
                .labels = row.Labels orelse &.{},
            };
            // A background list refresh can finish after the detail request. The
            // open item's body and comments belong to a separate detail arena.
            const list = if (prs) &d.pane.git.pull_requests else &d.pane.git.issues;
            for (list.*) |old| {
                if (old.loaded_at == null) continue;
                for (items) |*item| if (item.number == old.number) {
                    const unchanged = same(item.updated_at, old.updated_at) and item.status == old.status;
                    const selected = if (d.pane.git.selected_item) |key| (key.kind == .pull_requests) == prs and key.number == item.number else false;
                    const parent = if (d.pane.git.parent_issue) |issue| !prs and issue.number == item.number else false;
                    if (unchanged or selected or parent) {
                        item.body = old.body;
                        item.comments = old.comments;
                        item.related = old.related;
                        // A changed list row invalidates freshness, not the page being read.
                        item.loaded_at = old.loaded_at;
                        item.detail_stale = old.detail_stale or !unchanged;
                    }
                    break;
                };
                break;
            }
            list.* = items;
            break :out if (prs) .prs else .issues;
        }
        if (same(method, "github.pr.detail") or same(method, "github.issue.detail")) {
            const selected = d.pane.git.selected_item orelse return;
            if (same(method, "github.pr.detail")) {
                if (selected.kind != .pull_requests) return;
                const full = try parse(p.GitHubPRDetail, a, bytes);
                if (selected.number != full.Number) return;
                const checks = full.Checks orelse &.{};
                const projected = try a.alloc(root.workspace.git_github.Item, checks.len);
                for (projected, checks, 0..) |*dst, row, i| dst.* = .{
                    .number = @intCast(i + 1),
                    .title = row.Name,
                    .body = row.Summary,
                    .status = root.workspace.git_github.checkStatus(row),
                };
                try setGitHubConversation(a, d.pane.git.pull_requests, full.Number, full.Body, full.Comments orelse &.{}, null, d.c.now);
                m.pr_detail = full;
                d.pane.git.checks = projected;
                break :out .pr_detail;
            }
            if (selected.kind != .issues) return;
            const v = try parse(struct { Number: i64, Body: Str = "", Comments: ?[]const p.GitHubComment = null, RelatedPRs: ?[]const hub.RelatedPR = null }, a, bytes);
            if (selected.number != v.Number) return;
            try setGitHubConversation(a, d.pane.git.issues, v.Number, v.Body, v.Comments orelse &.{}, v.RelatedPRs, d.c.now);
            break :out .git_detail;
        }
        if (same(method, "board.list")) {
            try d.studio.board.load(d.a, try parse(p.BoardState, a, bytes));
            break :out .board;
        }
        // The Sync button is on both board tabs: show the synced issues, also when none is open.
        if (same(method, "board.sync_github")) {
            const state = try parse(p.BoardState, a, bytes);
            if (!same(state.project_id, d.store.active_project)) return loadStudio(d);
            try d.studio.board.load(d.a, state);
            d.studio.board.tab = .issues;
            d.studio.board.selected_card = null;
            break :out .board;
        }
        // dag.workflow.save and dag.workflow.delete answer with the studio state
        // of the saved workflow (or the first one after a delete).
        if (same(method, "dag.studio.get") or same(method, "dag.workflow.save") or same(method, "dag.workflow.delete")) {
            const v = try parse(p.DAGStudioState, a, bytes);
            try d.studio.dag.load(d.a, v.workflow);
            d.studio.dag.workflows = v.workflows orelse &.{};
            d.studio.dag.node_plugins = v.nodes orelse &.{};
            // load() cleared the run panel; a save or delete reply brings no runs.
            if (!same(method, "dag.studio.get")) post_commit = .dag_run_list;
            break :out .dag;
        }
        if (same(method, "dag.run.list")) {
            const v = try parse(p.DAGRunListResult, a, bytes);
            const rows = v.runs orelse &.{};
            m.dag_runs = rows;
            d.studio.dag.run_history = rows;
            // Keep the selected run when it is still listed; else select the newest.
            var pick: usize = 0;
            for (rows, 0..) |row, i| {
                if (same(row.id, d.studio.dag.run_id)) pick = i;
            }
            d.studio.dag.run_active = false;
            d.studio.dag.run_id = "";
            d.studio.dag.run_summary = "";
            if (rows.len != 0) {
                const row = rows[pick];
                d.studio.dag.run_id = row.id;
                d.studio.dag.run_active = same(row.state, "running") or same(row.state, "waiting") or same(row.state, "waiting_human");
                d.studio.dag.run_summary = row.summary;
                post_commit = .{ .dag_run_get = row.id };
            }
            break :out .dag_runs;
        }
        if (same(method, "dag.run.get")) {
            const snap = try parse(p.DAGRunSnapshot, a, bytes);
            if (!same(snap.run.id, d.studio.dag.run_id) and d.studio.dag.run_id.len != 0) return;
            try d.studio.dag.applyRunSnapshot(d.a, snap);
            break :out .dag_nodes;
        }
        if (same(method, "sandbox.test")) {
            const v = try parse(struct {
                backend: Str = "",
                ok: bool = false,
                command: Str = "",
                output: Str = "",
                @"error": Str = "",
                checks: ?[]const Str = null,
                duration_ms: i64 = 0,
                diagnostic: Str = "",
                message: Str = "",
            }, a, bytes);
            const detail = root.wb.fallback(v.@"error", root.wb.fallback(v.output, root.wb.fallback(v.message, v.diagnostic)));
            const sandbox_status = if (detail.len > 0)
                detail
            else if (v.ok and v.backend.len > 0)
                try std.fmt.allocPrint(a, "{s}: OK ({d} ms)", .{ v.backend, v.duration_ms })
            else if (v.ok)
                "Sandbox test passed"
            else
                "Sandbox test failed";
            m.sandbox_test_result = .{
                .backend = v.backend,
                .ok = v.ok,
                .command = v.command,
                .output = v.output,
                .@"error" = root.wb.fallback(v.@"error", root.wb.fallback(v.message, v.diagnostic)),
                .checks = v.checks,
                .duration_ms = v.duration_ms,
            };
            m.sandbox_status = sandbox_status;
            break :out .sandbox_test;
        }
        if (same(method, "sandbox.config.save")) {
            if (parse(p.SandboxCapabilities, a, bytes)) |v| {
                m.backends = v.backends orelse &.{};
                m.sandbox_policy_preview = v.policy_preview;
            } else |_| {}
            m.sandbox_test_result = null;
            m.sandbox_status = "";
            d.store.refresh_settings = true;
            post_commit = .settings_get;
            break :out .sandbox;
        }
        if (same(method, "codex.quota.reset")) {
            m.codex_reset_busy = false;
            m.codex_reset_error = "";
            d.noticeKind(.success, d.modal.local("Codex quota reset completed", "Codex 配额重置已完成"));
            return d.rpc("probe", .{ .Force = true, .ManualQuota = true });
        }
        if (std.mem.startsWith(u8, method, "runtime.")) return d.rpc("probe", .{ .Force = true });
        if (std.mem.startsWith(u8, method, "extensions.") and !same(method, "extensions.get") and !same(method, "extensions.save")) return d.rpc("extensions.get", extensionsQuery(d));
        if (same(method, "cli.status")) {
            // An older in-flight `cli.status` must not overwrite tabs or arm terminal
            // startup while a newer gated `cli.status` is still outstanding.
            if (m.cli_status_pending_ticket) |pending| {
                if (node.ticket < pending) return;
            }
            const requested = d.work.active_cli_block;
            try projectCliStatus(d, a, bytes);
            post_commit = .{ .sync_cli = focus_terminal and requested.len > 0 and same(requested, d.activeCliPtyBlock() orelse "") };
            try d.ensureTerminalSession();
            break :out .cli_status;
        }
        if (same(method, "cli.spawn")) {
            const tab = try parse(std.json.Value, a, bytes);
            const id = if (tab == .object) tab.object.get("block_id") orelse .null else std.json.Value.null;
            if (id == .string and id.string.len != 0) {
                try d.setActiveCliBlock(id.string);
                d.work.cli_composing = false;
                d.changed();
                return refreshOpenedCli(d, focus_terminal);
            }
            return refreshCli(d);
        }
        if (same(method, "cli.reopen")) {
            const req = try parse(struct { block_id: Str }, a, node.params_json);
            if (d.terminal_is_cli and same(req.block_id, d.terminal_target)) stopTerminal(d);
            return refreshOpenedCli(d, focus_terminal and same(req.block_id, d.work.active_cli_block));
        }
        if (same(method, "cli.close") or same(method, "cli.focus") or same(method, "cli.relaunch")) return refreshCli(d);
        if (same(method, "browser.status") or same(method, "browser.state") or same(method, "browser.ensure") or same(method, "browser.open") or
            same(method, "browser.return_control") or same(method, "browser.take_control") or same(method, "browser.stop_task"))
        {
            const v = try parse(shm.BrowserState, a, bytes);
            reveal = v.reveal;
            try projectBrowserTabs(d, v.tabs orelse &.{});
            d.pane.browser.engine = v.engine;
            // browser.open returns the state with the newly opened tab appended.
            // A later status poll must never take focus away from a selected tab.
            if (same(method, "browser.open") and d.pane.browser.tabs.len != 0) {
                const opened = d.pane.browser.tabs[d.pane.browser.tabs.len - 1];
                d.pane.browser.select(d.c, opened.snapshot.tab_id, .{});
            }
            if (same(method, "browser.ensure") and std.mem.indexOf(u8, node.params_json, "\"force\":true") != null)
                browser.stop(d);
            if (surface_ensure and same(v.engine.status, "stopped")) browser.failed(d, error.BrowserEngineNotRunning);
            break :out .browser;
        }
        if (same(method, "browser.bookmarks") or same(method, "browser.set_bookmark")) {
            d.pane.browser.bookmarks = (try parse(?[]const shm.BrowserBookmark, a, bytes)) orelse &.{};
            break :out .bookmarks;
        }
        if (same(method, "browser.history") or same(method, "browser.remove_history")) {
            d.pane.browser.history = (try parse(?[]const shm.BrowserHistoryEntry, a, bytes)) orelse &.{};
            break :out .history;
        }
        if (same(method, "browser.downloads") or same(method, "browser.download_action")) {
            d.pane.browser.downloads = (try parse(?[]const shm.BrowserDownload, a, bytes)) orelse &.{};
            break :out .downloads;
        }
        if (isPaneLayoutMethod(method)) {
            if (!d.terminal_ready) return;
            const req = parse(struct { ThreadID: Str = "", block_id: Str = "" }, a, node.params_json) catch return;
            const target = if (std.mem.startsWith(u8, method, "cli.pty.")) req.block_id else req.ThreadID;
            if (!same(target, d.terminal_target)) return;
            const parsed = std.json.parseFromSlice(std.json.Value, d.a, bytes, .{}) catch return;
            defer parsed.deinit();
            switch (try d.pane.terminal.setLayout(parsed.value)) {
                .stale => {},
                .applied => {
                    if (d.pane.terminal.active_pane > 0) d.terminal_pane = d.pane.terminal.active_pane;
                    try syncPaneStreams(d);
                    if (focus_terminal) d.focusTerminal();
                    if (d.pane.terminal.hasLayout() and d.pane.terminal.allPanesEnded()) try endTerminal(d);
                },
                .empty => try endTerminal(d),
            }
            d.c.requestFrame();
            return;
        }
        if (attach) {
            m.pending_terminal = false;
            d.c.requestFrame();
            d.terminal_attach_ticket = null;
            if (d.terminalVisible()) {
                errdefer stopTerminal(d);
                d.terminal_worker = try root.app.worker.AsyncWorker.createRpcOnly(d.a, d.worker.?.client, D.wake, d.window);
                d.terminal_ready = true;
                try subscribeTerminal(d);
                try requestTerminalLayout(d, null);
                const size = terminalSize(d);
                try @import("actions.zig").workspaceAction(d, .{ .terminal_resize = .{ .cols = size.Cols, .rows = size.Rows } });
                if (focus_terminal) d.focusTerminal();
            }
            return;
        }
        if (same(method, "terminal.stop")) {
            const req = try parse(struct { ThreadID: Str }, a, node.params_json);
            if (d.activeCliPtyBlock() != null or !d.terminalVisible() or !same(sessionTerminalTarget(d), req.ThreadID)) return;
            if (d.terminal_attach_ticket) |ticket| if (ticket > node.ticket) return;
            stopTerminal(d);
            try syncTerminal(d);
            if (focus_terminal) d.focusTerminal();
            return;
        }
        if (same(method, "providers.test_connection") or same(method, "providers.fetch_models")) {
            const zh = d.modal.language() != .en;
            if (same(method, "providers.test_connection")) {
                const v = try parse(p.TestProviderConnectionResult, a, bytes);
                if (v.ok) {
                    const msg = if (zh)
                        try std.fmt.allocPrint(a, "连接成功 · {d} ms", .{v.latency_ms})
                    else
                        try std.fmt.allocPrint(a, "Connected · {d} ms", .{v.latency_ms});
                    m.provider_status = msg;
                    d.noticeKindIcon(.success, msg, .check_circle);
                } else {
                    const err_msg = if (v.@"error".len > 0) v.@"error" else d.modal.local("Connection test failed", "连接测试失败");
                    m.provider_status = err_msg;
                    d.noticeKind(.err, err_msg);
                }
            } else {
                if (node.ticket != m.fetch_ticket) return;
                m.fetch_ticket = null;
                const v = try parse(p.FetchProviderModelsResult, a, bytes);
                if (v.@"error".len != 0) {
                    m.provider_status = v.@"error";
                    d.noticeKind(.err, v.@"error");
                } else {
                    const fetch_id = m.fetch_id orelse return;
                    const id = try a.dupe(u8, fetch_id);
                    const raw = try discoveredModels(a, m.settings_json, id, try parse(std.json.Value, a, bytes), null);
                    const models = try std.json.parseFromValueLeaky([]const p.CustomModelEntry, a, raw, p.parse_options);
                    const status = if (zh)
                        try std.fmt.allocPrint(a, "已刷新 {d} 个模型", .{models.len})
                    else
                        try std.fmt.allocPrint(a, "Refreshed {d} models", .{models.len});
                    m.store_projection_revision = null;
                    m.fetched_provider = id;
                    m.fetched_json = raw;
                    m.fetched_models = models;
                    m.provider_status = status;
                    d.noticeKindIcon(.success, status, .check_circle);
                    break :out .fetched_models;
                }
            }
            break :out .provider;
        }
        if (same(method, "run.edit") or same(method, "run.promote") or same(method, "run.reorder") or same(method, "run.steer") or same(method, "run.cancel")) {
            d.store.refresh_snapshot = true;
            d.c.requestFrame();
            return;
        }
        if (same(method, "storage.maintain")) {
            const parsed = parse(p.StorageMaintainResult, a, bytes) catch p.StorageMaintainResult{};
            const summary = try formatStorageMaintainSummary(d, a, parsed);
            setStorageMaintainResult(d, true, summary);
            return d.rpc("storage.stats", null);
        }
        // Run and terminal methods change runs, not the workflow on the canvas.
        if (std.mem.startsWith(u8, method, "dag.run.") or std.mem.startsWith(u8, method, "dag.trust.") or same(method, "dag.node.launch") or same(method, "dag.node.open_terminal") or same(method, "dag.node.confirm_timeout")) {
            if (d.worker != null and d.work.mode == .dag) try loadDagRuns(d);
            return;
        }
        if (std.mem.startsWith(u8, method, "board.") or std.mem.startsWith(u8, method, "dag.")) return loadStudio(d);
        if (std.mem.startsWith(u8, method, "git")) return loadPane(d);
        if (std.mem.startsWith(u8, method, "browser.") and !same(method, "browser.ensure")) return browserStatus(d);
        return;
    };
    d.c.requestFrame();
    const dest = &m.arenas[@backingInt(slot)];
    m.status_bytes[@backingInt(slot)] = if (passive == slot) status_bytes else null;
    if (dest.*) |*old| old.deinit();
    dest.* = arena;
    arena = .init(d.a);
    if (slot == .browser) {
        try revealBrowserHandoff(d);
        if (reveal) |req| try revealAgentBrowser(d, req);
    }
    if (github_load) |load| {
        load.status = .ready;
        load.completed = d.c.now;
    }
    if (is_manual_quota) {
        manual_quota_done = true;
        finishManualQuotaRequest(d, null);
    }
    // Run any fallible follow-up RPCs or native handles ONLY AFTER the slot arena
    // has been committed so persistent slices in d.*/m.* can never dangle on error.
    switch (post_commit) {
        .sync_cli => |focus| if (d.work.surface.usesSessions()) {
            try syncTerminal(d);
            if (focus) d.focusTerminal();
        },
        .none => {},
        .changes_diff => |path_opt| {
            m.clearDiffs(d.a);
            try d.pane.files.diff.setPatch("");
            if (path_opt) |path| try d.rpc("diff", p.FileParams{ .ProjectID = d.store.active_project, .ThreadID = d.store.active_thread, .Path = path });
        },
        .git_commit_detail => |hash| try d.rpc("git.commit.detail", .{ .ProjectID = d.store.active_project, .ThreadID = d.store.active_thread, .Dir = d.pane.git.activeRepoDir(), .Hash = hash }),
        .git_commit_diffs => {
            if (d.pane.git.commit_detail) |v| {
                const files = v.files orelse &.{};
                for (files[0..@min(files.len, 24)]) |f| {
                    try d.rpc("git.commit.diff", .{ .ProjectID = d.store.active_project, .ThreadID = d.store.active_thread, .Dir = d.pane.git.activeRepoDir(), .Hash = v.hash, .Path = f.path, .OldPath = f.old_path });
                }
            }
        },
        .dag_run_get => |run_id| try d.rpc("dag.run.get", .{ .run_id = run_id }),
        .dag_run_list => try loadDagRuns(d),
        .settings_get => try d.rpc("settings.get", null),
    }
}
fn patch(a: std.mem.Allocator, v: p.FileDiff) !Str {
    return rich.diff.generateUnifiedDiff(a, v.Path, v.Before, v.After);
}

// ── File explorer incremental reconciliation & live filesystem auto-watch ───

fn isDescendantPath(path: Str, dir: Str) bool {
    if (dir.len == 0) return path.len > 0;
    return path.len > dir.len and std.mem.startsWith(u8, path, dir) and (path[dir.len] == '/' or path[dir.len] == '\\');
}

fn cloneFileNode(a: std.mem.Allocator, node: p.FileNode) !p.FileNode {
    return .{
        .Name = try a.dupe(u8, node.Name),
        .Path = try a.dupe(u8, node.Path),
        .Directory = node.Directory,
    };
}

/// Reconciles a single-directory `files` RPC result (`dir_path == ""` for workspace root,
/// or a relative folder path like `"gui/src"`) into the existing preorder file tree:
/// - Adds newly created entries and removes deleted entries (and deleted folder subtrees)
/// - Preserves already-loaded deeper descendants under surviving directories
/// - Ignores stale replies for folders not present in a non-empty tree
pub fn reconcileFileNodes(
    a: std.mem.Allocator,
    existing: []const p.FileNode,
    dir_path: Str,
    incoming: []const p.FileNode,
) ![]const p.FileNode {
    const Span = struct { start: usize, end: usize };
    var merged: std.ArrayList(p.FileNode) = .empty;
    var seen = std.StringHashMapUnmanaged(void).empty;
    defer seen.deinit(a);

    if (dir_path.len == 0) {
        var desc_spans = std.StringHashMapUnmanaged(Span).empty;
        defer desc_spans.deinit(a);
        var i: usize = 0;
        while (i < existing.len) {
            const node = existing[i];
            if (node.Directory and std.mem.indexOfAny(u8, node.Path, "/\\") == null) {
                var end = i + 1;
                while (end < existing.len and isDescendantPath(existing[end].Path, node.Path)) : (end += 1) {}
                if (end > i + 1) try desc_spans.put(a, node.Path, .{ .start = i + 1, .end = end });
                i = end;
            } else {
                i += 1;
            }
        }
        for (incoming) |item| {
            const copy = try cloneFileNode(a, item);
            if (seen.contains(copy.Path)) continue;
            try seen.put(a, copy.Path, {});
            try merged.append(a, copy);
            if (copy.Directory) {
                if (desc_spans.get(copy.Path)) |span| {
                    for (existing[span.start..span.end]) |desc| {
                        const dcopy = try cloneFileNode(a, desc);
                        if (seen.contains(dcopy.Path)) continue;
                        try seen.put(a, dcopy.Path, {});
                        try merged.append(a, dcopy);
                    }
                }
            }
        }
        return try merged.toOwnedSlice(a);
    }

    const parent_idx_opt: ?usize = for (existing, 0..) |node, idx| {
        if (same(node.Path, dir_path)) break idx;
    } else null;

    if (parent_idx_opt == null) {
        if (existing.len > 0) {
            for (existing) |node| {
                const copy = try cloneFileNode(a, node);
                if (seen.contains(copy.Path)) continue;
                try seen.put(a, copy.Path, {});
                try merged.append(a, copy);
            }
            return try merged.toOwnedSlice(a);
        }
        for (incoming) |item| {
            const copy = try cloneFileNode(a, item);
            if (seen.contains(copy.Path)) continue;
            try seen.put(a, copy.Path, {});
            try merged.append(a, copy);
        }
        return try merged.toOwnedSlice(a);
    }

    const parent_idx = parent_idx_opt.?;
    var parent_end = parent_idx + 1;
    while (parent_end < existing.len and isDescendantPath(existing[parent_end].Path, dir_path)) : (parent_end += 1) {}

    var child_spans = std.StringHashMapUnmanaged(Span).empty;
    defer child_spans.deinit(a);
    var k: usize = parent_idx + 1;
    while (k < parent_end) {
        const node = existing[k];
        if (node.Directory) {
            const tail = node.Path[dir_path.len + 1 ..];
            if (std.mem.indexOfAny(u8, tail, "/\\") == null) {
                var end = k + 1;
                while (end < parent_end and isDescendantPath(existing[end].Path, node.Path)) : (end += 1) {}
                if (end > k + 1) try child_spans.put(a, node.Path, .{ .start = k + 1, .end = end });
                k = end;
                continue;
            }
        }
        k += 1;
    }

    for (existing[0 .. parent_idx + 1]) |node| {
        const copy = try cloneFileNode(a, node);
        if (seen.contains(copy.Path)) continue;
        try seen.put(a, copy.Path, {});
        try merged.append(a, copy);
    }
    for (incoming) |item| {
        const copy = try cloneFileNode(a, item);
        if (seen.contains(copy.Path)) continue;
        try seen.put(a, copy.Path, {});
        try merged.append(a, copy);
        if (copy.Directory) {
            if (child_spans.get(copy.Path)) |span| {
                for (existing[span.start..span.end]) |desc| {
                    const dcopy = try cloneFileNode(a, desc);
                    if (seen.contains(dcopy.Path)) continue;
                    try seen.put(a, dcopy.Path, {});
                    try merged.append(a, dcopy);
                }
            }
        }
    }
    for (existing[parent_end..]) |node| {
        const copy = try cloneFileNode(a, node);
        if (seen.contains(copy.Path)) continue;
        try seen.put(a, copy.Path, {});
        try merged.append(a, copy);
    }
    return try merged.toOwnedSlice(a);
}

fn stripDirsFromTree(d: *D, dirs: []const Str) !void {
    if (dirs.len == 0 or d.pane.files.nodes.len == 0) return;
    var arena = std.heap.ArenaAllocator.init(d.a);
    errdefer arena.deinit();
    const a = arena.allocator();
    var kept: std.ArrayList(p.FileNode) = .empty;
    var paths: std.ArrayList(Str) = .empty;
    for (d.pane.files.nodes) |node| {
        var drop = false;
        for (dirs) |dir| {
            if (isDescendantPath(node.Path, dir)) {
                drop = true;
                break;
            }
        }
        if (drop) continue;
        const copy = try cloneFileNode(a, node);
        try kept.append(a, copy);
        if (!copy.Directory and copy.Path.len > 0) try paths.append(a, copy.Path);
    }
    const next_nodes = try kept.toOwnedSlice(a);
    const next_mentions = try paths.toOwnedSlice(a);
    d.pane.files.nodes = next_nodes;
    d.work.mention_files = next_mentions;
    const dest = &d.catalog.arenas[@backingInt(Slot.files)];
    if (dest.*) |*old| old.deinit();
    dest.* = arena;
    d.c.requestFrame();
}

/// Refreshes the workspace root AND every currently visible expanded folder, while
/// evicting cached children of collapsed folders so they load fresh on next expand.
pub fn refreshFilesTree(d: *D) !void {
    if (d.worker == null) return;
    const pid = d.store.active_project;
    const tid = d.store.active_thread;
    if (pid.len == 0 and tid.len == 0) return;

    const evicted = try d.pane.files.invalidateCollapsedDirs(d.a);
    defer {
        for (evicted) |e| d.a.free(e);
        d.a.free(evicted);
    }
    if (evicted.len > 0) try stripDirsFromTree(d, evicted);

    d.files_refresh_ticket = try d.submit("files", p.FileParams{ .ProjectID = pid, .ThreadID = tid });
    d.pane.files.files_refreshing = true;

    const expanded = try d.pane.files.collectExpandedDirs(d.a);
    defer {
        for (expanded) |e| d.a.free(e);
        d.a.free(expanded);
    }
    const max_refresh_dirs: usize = 32;
    for (expanded[0..@min(expanded.len, max_refresh_dirs)]) |dir| {
        try d.rpc("files", p.FileParams{ .ProjectID = pid, .ThreadID = tid, .Path = dir });
    }
}

/// Loads `path` and any missing ancestor folders first (for breadcrumb navigation).
pub fn openDirChain(d: *D, path: Str) !void {
    if (d.worker == null) return;
    const pid = d.store.active_project;
    const tid = d.store.active_thread;
    if (pid.len == 0 and tid.len == 0) return;
    var i: usize = 0;
    while (i < path.len) : (i += 1) {
        if (path[i] != '/' and path[i] != '\\') continue;
        const anc = path[0..i];
        if (anc.len == 0) continue;
        const has_children = for (d.pane.files.nodes) |node| {
            if (isDescendantPath(node.Path, anc)) break true;
        } else false;
        if (!has_children) {
            try d.rpc("files", p.FileParams{ .ProjectID = pid, .ThreadID = tid, .Path = anc });
        }
    }
    try d.rpc("files", p.FileParams{ .ProjectID = pid, .ThreadID = tid, .Path = path });
}

pub fn syncFileWatcher(d: *D) void {
    const pane_shown = d.work.workspace_open and d.work.surface.chrome().workspace_pane;
    const want = pane_shown and (d.pane.tab == .files or d.pane.tab == .changes) and d.store.connected;
    if (!want) {
        d.fs_watcher.stop();
        return;
    }
    const root_dir = d.activeWorkspaceRoot();
    if (root_dir.len == 0) {
        d.fs_watcher.stop();
        return;
    }
    var targets: [root.fs_watch.max_targets]root.fs_watch.WatchTarget = undefined;
    var count: usize = 0;
    targets[count] = .{ .prefix = "", .path = root_dir };
    count += 1;
    // Multi-folder workspaces link bound folders as junctions/symlinks under `root_dir`,
    // which OS subtree watchers do not traverse automatically — watch each folder directly too.
    if (d.store.snapshot) |snap| {
        for (snap.value.Projects orelse &.{}) |pr| {
            if (!same(pr.ID, d.store.active_project)) continue;
            for (pr.Folders orelse &.{}) |folder| {
                if (count >= targets.len) break;
                if (folder.Path.len == 0 or same(folder.Path, root_dir)) continue;
                targets[count] = .{ .prefix = folder.Alias, .path = folder.Path };
                count += 1;
            }
            break;
        }
    }
    d.fs_watcher.sync(targets[0..count]) catch {};
}

pub fn drainFileWatcher(d: *D) !void {
    const batch = (try d.fs_watcher.takeBatch(d.a)) orelse return;
    defer batch.deinit(d.a);
    if (batch.isEmpty() or d.worker == null) return;
    const pane_shown = d.work.workspace_open and d.work.surface.chrome().workspace_pane;
    if (!pane_shown) return;
    const pid = d.store.active_project;
    const tid = d.store.active_thread;
    if (pid.len == 0 and tid.len == 0) return;

    if (d.pane.tab == .files) {
        if (batch.tree_overflow) {
            try refreshFilesTree(d);
        } else {
            var to_strip: std.ArrayList(Str) = .empty;
            defer to_strip.deinit(d.a);
            for (batch.dirty_dirs) |dir| {
                if (dir.len == 0) {
                    try d.rpc("files", p.FileParams{ .ProjectID = pid, .ThreadID = tid });
                } else if (d.pane.files.isDirExpanded(dir)) {
                    try d.rpc("files", p.FileParams{ .ProjectID = pid, .ThreadID = tid, .Path = dir });
                } else if (d.pane.files.invalidateDir(dir)) {
                    try to_strip.append(d.a, dir);
                }
            }
            if (to_strip.items.len > 0) try stripDirsFromTree(d, to_strip.items);
        }
        // Live-reload the currently open document when modified on disk and clean in editor.
        if ((d.file_request == null or d.file_request.?.reload) and d.pane.files.path.len > 0 and !d.pane.files.dirty() and !d.pane.files.file_list_visible) {
            if (batch.tree_overflow or batch.containsModifiedFile(d.pane.files.path)) {
                const ticket = try d.submit("file", p.FileParams{ .ProjectID = pid, .ThreadID = tid, .Path = d.pane.files.path });
                d.file_request = .{ .ticket = ticket, .reload = true };
            }
        }
    } else if (d.pane.tab == .changes and (batch.content_changed or batch.tree_overflow)) {
        if (d.c.now - d.last_watch_changes_at >= 1.0) {
            d.last_watch_changes_at = d.c.now;
            try d.rpc("changes", p.FileParams{ .ProjectID = pid, .ThreadID = tid });
            d.refresh_change_summary = false;
        }
    }
    if (batch.content_changed and d.pane.tab != .changes and d.c.now - d.last_watch_changes_at >= 2.0) {
        d.last_watch_changes_at = d.c.now;
        d.refresh_change_summary = true;
    }
}

test "PR links select the sidebar, verify the repository and ignore stale detail replies" {
    const t = std.testing;
    const url = "https://github.com/Viking602/Kephal/pull/70";
    const link = hub.PRLink.parse(url).?;
    try t.expect(link.tab == .conversation);
    try t.expect(link.matches("https://github.com/viking602/kephal/pull/70/"));
    try t.expect(!link.matches("https://github.com/another/Kephal/pull/70"));
    try t.expect(!link.matches("https://github.com/Viking602/Kephal/pull/71"));
    try t.expect(hub.PRLink.parse(url ++ "/checks").?.tab == .checks);
    try t.expect(hub.PRLink.parse(url ++ "/files").?.tab == .files);
    for ([_]Str{
        url ++ "#discussion_r123",                url ++ "/files#diff-abc",              url ++ "?check_run_id=12",
        "https://github.com/a/b/actions/runs/42", "https://github.com.evil/a/b/pull/70", "https://github.com/a/b/pull/0",
        "https://github.com/a/b/pull/-7",         "https://github.com/a/b/pull/1_2",
    }) |external| try t.expect(hub.PRLink.parse(external) == null);

    var d = try D.init(t.allocator, t.io, .{ .persist = false }, null);
    defer d.deinit();
    try d.c.beginFrame(960, 700, 1, 0);
    d.pane.git.hub_tab = .issues;
    d.work.workspace_open = false;
    try showPRLink(&d, link, try t.allocator.dupe(u8, url), 8);
    try t.expect(d.work.workspace_open and d.pane.tab == .github);
    try t.expect(d.pane.git.hub_tab == .pull_requests);
    try t.expectEqual(70, d.pane.git.selected_item.?.number);
    const reply = try root.app.ipc_client.framing.decodeResponse(t.allocator,
        \\{"version":1,"request_id":"pr","result":{"Number":70,"URL":"https://github.com/Viking602/Kephal/pull/70","Title":"target"}}
    , "pr");
    defer reply.deinit();
    var job = Item{ .allocator = t.allocator, .ticket = 7, .method = "github.pr.detail", .outcome = .{ .rpc = reply } };
    try t.expect(!matchesPRLink(&d, "https://github.com/another/Kephal/pull/70", &job));
    try consume(&d, &job);
    try t.expect(d.pane.git.pending_pr_link != null and d.catalog.pr_detail == null);
    job.ticket = 8;
    try consume(&d, &job);
    try t.expect(d.pane.git.pending_pr_link == null and d.pane.git.detail_load.status == .ready);
    try t.expectEqualStrings("target", d.catalog.pr_detail.?.Title);
}

test "replaying cached catalogs with missing models schedules one live probe and permits retry" {
    const t = std.testing;
    var d = try D.init(t.allocator, t.io, .{ .persist = false }, null);
    defer d.deinit();
    // No daemon. Deliver completions explicitly, independently of worker timing.
    d.worker = try root.app.worker.AsyncWorker.createRpcOnly(t.allocator, .{ .io = t.io, .data_dir = "" }, null, null);
    const reply = try root.app.ipc_client.framing.decodeResponse(t.allocator,
        \\{"version":1,"request_id":"cache","result":{"codex":{},"agy":{},"claude":{"Available":true,"Models":[]},"pi":{},"dim":{},"opencode":{}}}
    , "cache");
    defer reply.deinit();
    var cached = Item{ .allocator = t.allocator, .method = "probe", .params_json = "{\"CachedOnly\":true}", .outcome = .{ .rpc = reply } };
    for (0..37) |i| {
        cached.ticket = 10 + i;
        try consume(&d, &cached);
    }
    try t.expectEqual(1, d.request_id);
    const failed = Item{ .allocator = t.allocator, .method = "probe", .ticket = 1, .outcome = .{ .rpc = error.Timeout } };
    try consume(&d, &failed);
    cached.ticket += 1;
    try consume(&d, &cached);
    try t.expectEqual(2, d.request_id);
}

test "agent operations correlate acknowledgements, reject stale replies and keep other runtimes independent" {
    const t = std.testing;
    var d = try D.init(t.allocator, t.io, .{ .persist = false }, null);
    defer d.deinit();
    d.modal.show(.agents);
    const codex = &d.modal.runtime_feedback[ops.index("codex").?];
    const pi = &d.modal.runtime_feedback[ops.index("pi").?];
    try agentRequest(&d, "codex", .install, "", .start, "runtime.install", .{});
    try t.expectEqual(.failed, codex.phase);
    try t.expectEqualStrings("DaemonOffline", codex.code());
    codex.begin(.upgrade, "", 1);
    codex.ticket = 5;
    codex.request = .start;
    pi.begin(.logout, "example", 1);
    pi.ticket = 4;
    pi.request = .start;
    const decode = root.app.ipc_client.framing.decodeResponse;
    const running = try decode(t.allocator,
        \\{"version":1,"request_id":"a","result":{"jobs":{"codex":{"runtime":"codex","state":"running","action":"update","stage":"downloading","downloaded_bytes":1024}}}}
    , "a");
    defer running.deinit();
    const done = try decode(t.allocator,
        \\{"version":1,"request_id":"b","result":{"jobs":{"codex":{"runtime":"codex","state":"failed","action":"update","stage":"downloading","http_status":429}}}}
    , "b");
    defer done.deinit();
    const early = Item{ .allocator = t.allocator, .ticket = 3, .method = "runtime.install.status", .outcome = .{ .rpc = done } };
    try consume(&d, &early);
    try t.expect(codex.busy());
    const pending = Item{ .allocator = t.allocator, .ticket = 5, .method = "runtime.install", .outcome = .{ .rpc = running } };
    try consume(&d, &pending);
    try t.expectEqual(0, codex.ticket);
    try t.expectEqual(1024, d.catalog.install_status.?.jobs.?.map.get("codex").?.downloaded_bytes);
    const late = Item{ .allocator = t.allocator, .ticket = 6, .method = "runtime.install.status", .outcome = .{ .rpc = running } };
    const failure = Item{ .allocator = t.allocator, .ticket = 7, .method = "runtime.install.status", .outcome = .{ .rpc = done } };
    try consume(&d, &failure);
    try consume(&d, &late);
    try t.expectEqual(.failed, codex.phase);
    try t.expectEqual(429, d.catalog.install_status.?.jobs.?.map.get("codex").?.http_status);
    try t.expect(pi.busy());
    const failed = Item{ .allocator = t.allocator, .method = "runtime.auth.logout", .ticket = 4, .outcome = .{ .rpc = error.Timeout } };
    try consume(&d, &failed);
    try t.expectEqual(.failed, pi.phase);
    try t.expectEqualStrings("Timeout", pi.code());
    pi.begin(.login, "example", 2);
    pi.request = .input;
    pi.ticket = 8;
    const input = Item{ .allocator = t.allocator, .method = "runtime.auth.input", .ticket = 8, .outcome = .{ .rpc = error.Timeout } };
    try consume(&d, &input);
    try t.expect(pi.busy() and pi.request == .none and pi.ticket == 0);
    syncAuth(&d, &.{.{ .runtime = "pi", .action = "login", .state = "succeeded" }}, true);
    try t.expectEqual(.succeeded, pi.phase);
    try t.expectEqual(.failed, codex.phase);
    codex.begin(.install, "", 4);
    syncInstall(&d, .{ .jobs = .{} }, true);
    try t.expectEqual(.failed, codex.phase);
    try t.expectEqualStrings("InstallInterrupted", codex.code());
}

test "an unchanged driver status supersedes older installation progress" {
    const t = std.testing;
    var d = try D.init(t.allocator, t.io, .{ .persist = false }, null);
    defer d.deinit();
    const full = try root.app.ipc_client.framing.decodeResponse(t.allocator, "{\"version\":1,\"request_id\":\"f\",\"result\":{}}", "f");
    defer full.deinit();
    const job = try root.app.ipc_client.framing.decodeResponse(t.allocator, "{\"version\":1,\"request_id\":\"j\",\"result\":{\"install\":{\"status\":\"running\"}}}", "j");
    defer job.deinit();
    var status = Item{ .allocator = t.allocator, .ticket = 1, .method = "computer.status", .outcome = .{ .rpc = full } };
    const progress = Item{ .allocator = t.allocator, .ticket = 2, .method = "computer.install.status", .outcome = .{ .rpc = job } };
    try consume(&d, &status);
    try consume(&d, &progress);
    try t.expect(d.catalog.computer_install != null);
    status.ticket = 3;
    try consume(&d, &status);
    try consume(&d, &progress);
    try t.expect(d.catalog.computer_install == null);
}

test "reconcileFileNodes preserves expanded subtrees on root refresh and removes deleted items in subdirectories" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // 1. Initial root load
    const root_v1 = [_]p.FileNode{
        .{ .Name = "a", .Path = "a", .Directory = true },
        .{ .Name = "b", .Path = "b", .Directory = true },
        .{ .Name = "README.md", .Path = "README.md", .Directory = false },
    };
    const t1 = try reconcileFileNodes(a, &.{}, "", &root_v1);
    try t.expectEqual(@as(usize, 3), t1.len);

    // 2. Expand "a" and nested "a/sub"
    const a_v1 = [_]p.FileNode{
        .{ .Name = "sub", .Path = "a/sub", .Directory = true },
        .{ .Name = "old.zig", .Path = "a/old.zig", .Directory = false },
    };
    const t2 = try reconcileFileNodes(a, t1, "a", &a_v1);
    const sub_v1 = [_]p.FileNode{
        .{ .Name = "deep.zig", .Path = "a/sub/deep.zig", .Directory = false },
    };
    const t3 = try reconcileFileNodes(a, t2, "a/sub", &sub_v1);
    try t.expectEqual(@as(usize, 6), t3.len);
    try t.expectEqualStrings("a/sub/deep.zig", t3[2].Path);

    // 3. Subdirectory refresh on "a": deletes "a/old.zig", adds "a/new.zig", keeps "a/sub/deep.zig"!
    const a_v2 = [_]p.FileNode{
        .{ .Name = "sub", .Path = "a/sub", .Directory = true },
        .{ .Name = "new.zig", .Path = "a/new.zig", .Directory = false },
    };
    const t4 = try reconcileFileNodes(a, t3, "a", &a_v2);
    try t.expectEqual(@as(usize, 6), t4.len);
    try t.expectEqualStrings("a", t4[0].Path);
    try t.expectEqualStrings("a/sub", t4[1].Path);
    try t.expectEqualStrings("a/sub/deep.zig", t4[2].Path);
    try t.expectEqualStrings("a/new.zig", t4[3].Path);
    try t.expectEqualStrings("b", t4[4].Path);
    try t.expectEqualStrings("README.md", t4[5].Path);

    // 4. Root refresh: drops deleted "b", adds "c.txt", preserves expanded "a" subtree!
    const root_v2 = [_]p.FileNode{
        .{ .Name = "a", .Path = "a", .Directory = true },
        .{ .Name = "c.txt", .Path = "c.txt", .Directory = false },
        .{ .Name = "README.md", .Path = "README.md", .Directory = false },
    };
    const t5 = try reconcileFileNodes(a, t4, "", &root_v2);
    try t.expectEqual(@as(usize, 6), t5.len);
    try t.expectEqualStrings("a", t5[0].Path);
    try t.expectEqualStrings("a/sub", t5[1].Path);
    try t.expectEqualStrings("a/sub/deep.zig", t5[2].Path);
    try t.expectEqualStrings("a/new.zig", t5[3].Path);
    try t.expectEqualStrings("c.txt", t5[4].Path);
    try t.expectEqualStrings("README.md", t5[5].Path);

    // 5. Deleting "a/sub" removes both "a/sub" and its descendant "a/sub/deep.zig".
    const a_v3 = [_]p.FileNode{
        .{ .Name = "new.zig", .Path = "a/new.zig", .Directory = false },
    };
    const t6 = try reconcileFileNodes(a, t5, "a", &a_v3);
    try t.expectEqual(@as(usize, 4), t6.len);
    try t.expectEqualStrings("a", t6[0].Path);
    try t.expectEqualStrings("a/new.zig", t6[1].Path);
    try t.expectEqualStrings("c.txt", t6[2].Path);
    try t.expectEqualStrings("README.md", t6[3].Path);

    // 6. Stale reply for deleted directory "b" does not inject orphan nodes into the tree.
    const stale_b = [_]p.FileNode{.{ .Name = "ghost.txt", .Path = "b/ghost.txt", .Directory = false }};
    const t7 = try reconcileFileNodes(a, t6, "b", &stale_b);
    try t.expectEqual(@as(usize, 4), t7.len);
}

test "isTerminalSessionRpc and isNotFoundRpcError catch stale terminal NotFound races without hiding non-terminal errors" {
    const t = std.testing;
    const nf_code: root.app.ipc_client.framing.RpcError = .{ .code = "not_found", .message = "NotFound" };
    const pane_nf: root.app.ipc_client.framing.RpcError = .{ .code = "not_found", .message = "PaneNotFound" };
    const other_err: root.app.ipc_client.framing.RpcError = .{ .code = "internal", .message = "ForkFailed" };

    try t.expect(isNotFoundRpcError(nf_code));
    try t.expect(isNotFoundRpcError(pane_nf));
    try t.expect(!isNotFoundRpcError(other_err));

    try t.expect(isTerminalSessionRpc("cli.pty.attach"));
    try t.expect(isTerminalSessionRpc("cli.pty.input"));
    try t.expect(isTerminalSessionRpc("cli.pty.split"));
    try t.expect(isTerminalSessionRpc("cli.reopen"));
    try t.expect(isTerminalSessionRpc("terminal.attach"));
    try t.expect(isTerminalSessionRpc("terminal.input"));
    try t.expect(isTerminalSessionRpc("terminal.focus"));
    try t.expect(!isTerminalSessionRpc("cli.spawn"));
    try t.expect(!isTerminalSessionRpc("thread.delete"));
    try t.expect(!isTerminalSessionRpc("file.delete"));
}

test "matchesCurrentTerminalReply rejects stale tab/session replies and ticket-gated cli_status_pending ignores older completions" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Matching CLI input for the active block & generation
    try t.expect(matchesCurrentTerminalReply(a, "cli.pty.input", "{\"block_id\":\"blk-2\"}", 22, true, "blk-2", null, 20));
    // Stale CLI input from a previously closed/switched block must not stop blk-2
    try t.expect(!matchesCurrentTerminalReply(a, "cli.pty.input", "{\"block_id\":\"blk-1\"}", 22, true, "blk-2", null, 20));
    // Stale CLI input for the SAME block from an earlier attachment generation (before reopen) must not stop blk-2
    try t.expect(!matchesCurrentTerminalReply(a, "cli.pty.input", "{\"block_id\":\"blk-2\"}", 19, true, "blk-2", null, 20));
    // Stale cli.reopen for a background tab must not stop the active block
    try t.expect(!matchesCurrentTerminalReply(a, "cli.reopen", "{\"block_id\":\"blk-other\"}", 25, true, "blk-2", null, 20));
    // Session terminal reply must not stop a CLI terminal (even if IDs collided)
    try t.expect(!matchesCurrentTerminalReply(a, "terminal.input", "{\"ThreadID\":\"blk-2\"}", 25, true, "blk-2", null, 20));
    // Matching session terminal reply
    try t.expect(matchesCurrentTerminalReply(a, "terminal.input", "{\"ThreadID\":\"thr-9\"}", 31, false, "thr-9", null, 30));
    // Attach checks exact attach ticket
    try t.expect(matchesCurrentTerminalReply(a, "cli.pty.attach", "{\"block_id\":\"blk-2\"}", 20, true, "blk-2", 20, 20));
    try t.expect(!matchesCurrentTerminalReply(a, "cli.pty.attach", "{\"block_id\":\"blk-2\"}", 15, true, "blk-2", 20, 20));
    try t.expect(!matchesCurrentTerminalReply(a, "cli.pty.attach", "{\"block_id\":\"blk-2\"}", 20, true, "blk-2", null, 20));

    // Ticket-based cli_status_pending gate ignores older cli.status completions
    var pending: ?u64 = 42;
    clearCliStatusPending(&pending, 40);
    try t.expectEqual(@as(?u64, 42), pending);
    clearCliStatusPending(&pending, 42);
    try t.expectEqual(@as(?u64, null), pending);
}

test "native child history keeps unchanged rows and ignores obsolete replies" {
    const t = std.testing;
    var d = try D.init(t.allocator, t.io, .{ .persist = false }, null);
    defer d.deinit();
    d.bind(null);
    const drawer = &d.work.subagent_drawer;
    d.catalog.subagent_native_run = try d.a.dupe(u8, "run");
    d.catalog.subagent_timeline_thread = try d.a.dupe(u8, "child");
    d.catalog.subagent_ticket = 42;
    const reply = try root.app.ipc_client.framing.decodeResponse(t.allocator,
        \\{"version":1,"request_id":"c","result":{"CodexBytes":460,"Entries":[{"Kind":"assistant","Text":"hello"}]}}
    , "c");
    defer reply.deinit();
    var job = Item{ .allocator = t.allocator, .ticket = 41, .method = "history", .outcome = .{ .rpc = reply } };
    try consume(&d, &job);
    try t.expect(drawer.child_entries.len == 0 and d.catalog.subagent_ticket == 42);
    job.ticket = 42;
    try consume(&d, &job);
    try t.expectEqualStrings("hello", drawer.child_entries[0].Text);
    const same_size = try root.app.ipc_client.framing.decodeResponse(t.allocator,
        \\{"version":1,"request_id":"c","result":{"NativeBytes":460}}
    , "c");
    defer same_size.deinit();
    d.catalog.subagent_ticket = 43;
    job.ticket = 43;
    job.outcome = .{ .rpc = same_size };
    try consume(&d, &job);
    try t.expectEqualStrings("hello", drawer.child_entries[0].Text);
    const gap = try root.app.ipc_client.framing.decodeResponse(t.allocator,
        \\{"version":1,"request_id":"c","result":{"NativeBytes":9000000,"HasOlder":true,"Before":500000,"Entries":[]}}
    , "c");
    defer gap.deinit();
    d.catalog.subagent_ticket = 44;
    job.ticket = 44;
    job.outcome = .{ .rpc = gap };
    try consume(&d, &job);
    try t.expectEqualStrings("hello", drawer.child_entries[0].Text);
    try t.expectEqual(500000, d.catalog.subagent_gap.?.before);
    try t.expect(d.catalog.subagent_timeline_dirty);
    try t.expectEqual(460, d.catalog.subagent_bytes.?);
    d.catalog.subagent_timeline_dirty = false;
    d.catalog.subagent_ticket = 45;
    job.ticket = 45;
    try consume(&d, &job);
    try t.expect(!d.catalog.subagent_timeline_dirty and d.catalog.subagent_gap == null);
    try t.expectEqualStrings("hello", drawer.child_entries[0].Text);
    d.catalog.subagent_ticket = 46;
    job.ticket = 46;
    try consume(&d, &job);
    clearSubagentTimeline(&d);
    try t.expect(d.catalog.subagent_gap == null);
    job.outcome = .{ .rpc = reply };
    try consume(&d, &job);
    try t.expect(drawer.child_thread_id.len == 0 and drawer.child_entries.len == 0);
}

test "project selection skips closed subagents without deleting their history" {
    const t = std.testing;
    var d = try D.init(t.allocator, t.io, .{ .persist = false }, null);
    defer d.deinit();
    try d.store.applySnapshot(try p.parse(p.Snapshot, t.allocator,
        \\{"Threads":[{"ID":"child","ProjectID":"p","ParentThreadID":"parent","SubagentClosed":true},{"ID":"parent","ProjectID":"p"}]}
    ), "");
    try @import("actions.zig").projectSelect(&d, "p");
    try t.expectEqualStrings("parent", d.store.active_thread);
    try t.expectEqual(2, d.store.snapshot.?.value.Threads.?.len);
}

test "sibling conversations retain the file tree until refresh but another worktree starts empty" {
    const t = std.testing;
    var d = try D.init(t.allocator, t.io, .{ .persist = false }, null);
    defer d.deinit();
    try d.select("p", "a");
    try d.store.applySnapshot(try p.parse(p.Snapshot, t.allocator,
        \\{"Projects":[{"ID":"p","Path":"/work"}],"Threads":[
        \\{"ID":"a","ProjectID":"p"},{"ID":"b","ProjectID":"p"},{"ID":"c","ProjectID":"p","Worktree":"/other"}]}
    ), "a");
    const files = &d.pane.files;
    files.nodes = &.{ .{ .Path = "src", .Directory = true }, .{ .Path = "src/main.zig" } };
    d.work.mention_files = &.{"src/main.zig"};
    try files.markDirBranchExpanded("src");
    files.tree_scroll = 96;
    try files.setTreeCtxTarget("src", true);
    try files.setPendingDelete("src/main.zig", false);
    d.files_refresh_ticket = 7;
    files.files_refreshing = true;

    try d.select("p", "b");
    try t.expectEqual(7, d.files_refresh_ticket);
    try t.expect(files.files_refreshing);
    try t.expectEqual(2, files.nodes.len);
    try t.expect(files.isDirExpanded("src"));
    try t.expectEqual(96, files.tree_scroll);
    try t.expectEqualStrings("src/main.zig", d.work.mention_files[0]);
    try t.expect(files.tree_ctx_path == null and files.pending_delete_path == null);

    try d.select("p", "c");
    try t.expect(files.nodes.len == 0 and d.work.mention_files.len == 0);
    try t.expect(d.files_refresh_ticket == 0 and !files.files_refreshing);
    try t.expect(!files.isDirExpanded("src"));
    try t.expectEqual(0, files.tree_scroll);
}

test "a delayed directory listing follows the worktree, even across conversation tickets" {
    const t = std.testing;
    var d = try D.init(t.allocator, t.io, .{ .persist = false }, null);
    defer d.deinit();
    try d.select("p", "a");
    const ack = try root.app.ipc_client.framing.decodeResponse(t.allocator,
        \\{"version":1,"request_id":"a","result":[{"Path":"main.zig"}]}
    , "a");
    defer ack.deinit();
    const listing = Item{ .allocator = t.allocator, .method = "files", .ticket = 7, .params_json = "{}", .outcome = .{ .rpc = ack } };
    d.files_refresh_ticket = listing.ticket;
    d.scope_start = 8;
    try d.store.select("p", "b");
    try scopeChanged(&d, true, false);
    try consume(&d, &listing);
    try t.expect(d.files_loaded_live and d.files_refresh_ticket == 0);
    try t.expectEqualStrings("main.zig", d.pane.files.nodes[0].Path);
    d.scope_start = 9;
    try d.store.select("p", "c");
    try scopeChanged(&d, false, false);
    try consume(&d, &listing);
    try t.expect(!d.files_loaded_live and d.pane.files.nodes.len == 0);
}

test "project switch isolates workspace visibility and dock while sibling sessions share them" {
    const t = std.testing;
    var d = try D.init(t.allocator, t.io, .{ .persist = false }, null);
    defer d.deinit();
    try d.select("project-a", "a1");
    d.pane.tab = .github;
    d.pane.git.hub_tab = .issues;
    try d.pane.panels.append(d.a, .{ .tab = .changes });
    try d.pane.panels.append(d.a, .{ .tab = .github, .issues = true });
    d.work.workspace_bottom = true;
    d.work.workspace_fraction = 0.48;
    try d.togglePane();
    try d.select("project-a", "a2");
    try t.expect(d.work.workspace_open and d.pane.panels.items.len == 2);
    try d.select("project-b", "b1");
    try t.expect(!d.work.workspace_open);
    try t.expect(!d.work.workspace_bottom and d.pane.tab == .files);
    try t.expectEqual(0, d.pane.panels.items.len);
    try d.togglePane();
    try d.pane.panels.append(d.a, .{ .tab = .files });
    d.pane.launcher_open = true;
    try d.select("project-a", "a1");
    try t.expect(d.work.workspace_open and d.work.workspace_bottom);
    try t.expectApproxEqAbs(@as(f32, 0.48), d.work.workspace_fraction, 0.0001);
    try t.expect(!d.pane.launcher_open and d.pane.tab == .github and d.pane.git.hub_tab == .issues);
    try t.expectEqual(2, d.pane.panels.items.len);
    try t.expect(d.pane.panels.items[0].tab == .changes and d.pane.panels.items[1].issues);
    try d.togglePane();
    try d.select("project-b", "");
    try t.expect(d.work.workspace_open and d.pane.launcher_open);
    try t.expectEqual(1, d.pane.panels.items.len);
    try d.select("project-a", "");
    try t.expect(!d.work.workspace_open);
}

test "new CLI tab receives the first character and IME commit only after its own status refresh" {
    const t = std.testing;
    var d = try D.init(t.allocator, t.io, .{ .persist = false, .surface = .cli }, null);
    defer d.deinit();
    d.bind(null);
    d.c.scheduler.window_focused = true;
    d.work.cli_composing = false;
    try d.setActiveCliBlock("vpty-new");
    d.terminal_is_cli = true;
    d.terminal_target = try d.a.dupe(u8, "vpty-new");
    d.terminal_ready = true;
    d.terminal_focus_ticket = 42;
    d.catalog.cli_status_pending_ticket = 42;
    const prompt = root.wb.id("cli.prompt");
    d.c.layout.focused = prompt;
    const reply = try root.app.ipc_client.framing.decodeResponse(t.allocator,
        \\{"version":1,"request_id":"c","result":{"tabs":[{"block_id":"vpty-new","live":true}]}}
    , "c");
    defer reply.deinit();
    var job = Item{ .allocator = t.allocator, .ticket = 41, .method = "cli.status", .outcome = .{ .rpc = reply } };
    try consume(&d, &job);
    try t.expectEqual(prompt, d.c.layout.focused.?);
    try t.expectEqual(42, d.terminal_focus_ticket.?);
    job.ticket = 42;
    try consume(&d, &job);
    try t.expect(d.terminal_focus_ticket == null);
    const viewport = root.workspace.terminal_view.viewport_id;
    try t.expectEqual(viewport, d.c.layout.focused.?);
    try d.event(.{ .text_input = "a" });
    try d.event(.{ .ime_commit = "中" });
    try t.expectEqual(2, d.c.events.items.len);
    for (d.c.events.items) |event| try t.expectEqual(viewport, event.target.?);

    d.c.layout.focused = prompt;
    job.ticket = 43;
    try consume(&d, &job);
    try t.expectEqual(prompt, d.c.layout.focused.?);
}

test "opening the side terminal waits for attach and respects later focus changes" {
    const t = std.testing;
    var d = try D.init(t.allocator, t.io, .{ .persist = false }, null);
    defer d.deinit();
    d.bind(null);
    d.c.scheduler.window_focused = true;
    d.pane.tab = .terminal;
    d.work.workspace_open = false;
    d.terminal_target = try d.a.dupe(u8, sessionTerminalTarget(&d));
    d.catalog.pending_terminal = true;
    d.terminal_attach_ticket = 7;
    const editor = root.wb.id("composer.editor");
    d.c.layout.focused = editor;
    try d.togglePane();
    try t.expectEqual(editor, d.c.layout.focused.?);
    try t.expectEqual(7, d.terminal_focus_ticket.?);
    try d.event(.{ .pointer_down = .{ .button = .left, .at = .{ .x = 20, .y = 20 } } });
    try t.expect(d.terminal_focus_ticket == null);

    d.c.layout.focused = editor;
    d.terminal_ready = true;
    d.c.layout.focus_trap = 99;
    d.focusTerminal();
    try t.expectEqual(editor, d.c.layout.focused.?);
    d.c.layout.focus_trap = null;
    d.focusTerminal();
    try t.expectEqual(root.workspace.terminal_view.viewport_id, d.c.layout.focused.?);
}

const ProviderTest = struct {
    const t = std.testing;
    const initial =
        \\{"settings_api":2,"settings":{"model_providers":[]}}
    ;
    const snapshot =
        \\{"settings_api":2,"settings":{"model_providers":[{"id":"new","base_url":"http://localhost/v1","headers":{"X-Test":"present"},"api":"multi","models":[{"id":"kept","enabled":false,"agents":["pi"],"context_window":512},{"id":"obsolete"}]}]}}
    ;
    const discovered =
        \\{"models":[{"id":"kept","context_window":8192},{"id":"latest","name":"Latest","native_endpoints":["/v1/responses"]}]}
    ;
    fn reply(d: *D, method: Str, ticket: u64, payload: Str) !void {
        const raw = try std.fmt.allocPrint(d.c.temp(), "{{\"version\":1,\"request_id\":\"r\",\"result\":{s}}}", .{payload});
        const res = try root.app.ipc_client.framing.decodeResponse(t.allocator, raw, "r");
        defer res.deinit();
        const item = Item{ .allocator = d.a, .ticket = ticket, .method = method, .outcome = .{ .rpc = res } };
        try d.store.consumeCompletion(&item);
        try consume(d, &item);
    }
    fn take(d: *D, method: Str) !*Item {
        for (0..400) |_| {
            if (d.worker.?.take()) |item| {
                errdefer item.deinit();
                try t.expectEqualStrings(method, item.method);
                return item;
            }
            try t.io.sleep(.fromMilliseconds(5), .awake);
        }
        return error.MissingProviderRequest;
    }
};

test "skill switches reflect consecutive edits before save replies arrive" {
    const t = std.testing;
    var d = try D.init(t.allocator, t.io, .{ .persist = false }, null);
    defer d.deinit();
    const initial =
        \\{"settings":{"managed_skills":[{"id":"managed","enabled":true}]},"skills":[{"key":"shared:one","enabled":true},{"key":"managed:managed","enabled":true}]}
    ;
    try ProviderTest.reply(&d, "extensions.get", 1, initial);
    var settings = d.catalog.extensions.settings;
    var overrides: p.Map(p.ExtensionOverride) = .{};
    try overrides.map.put(d.c.temp(), "shared:one", .{ .disabled = true });
    settings.shared_skill_overrides = overrides;
    try previewExtensionSave(&d, 2, settings);
    try t.expect(!d.catalog.extensions_preview.?.skills.?[0].enabled);
    settings = d.catalog.extensions_preview.?.settings;
    settings.managed_skills = &.{.{ .id = "managed", .enabled = false }};
    try previewExtensionSave(&d, 3, settings);
    try ProviderTest.reply(&d, "extensions.save", 2, initial);
    const edited = d.catalog.extensions_preview.?.skills.?;
    try t.expect(!edited[0].enabled and !edited[1].enabled);
    try ProviderTest.reply(&d, "extensions.save", 3,
        \\{"skills":[{"key":"shared:one","enabled":false},{"key":"managed:managed","enabled":false}]}
    );
    try t.expect(d.catalog.extensions_preview == null);
    try t.expect(!d.catalog.extensions.skills.?[0].enabled and !d.catalog.extensions.skills.?[1].enabled);
}

test "a newer extensions query that overtakes a save is refreshed after the write" {
    const t = std.testing;
    var d = try D.init(t.allocator, t.io, .{ .persist = false }, null);
    defer d.deinit();
    d.worker = try root.app.worker.AsyncWorker.createRpcOnly(t.allocator, .{ .io = t.io, .data_dir = "" }, null, null);
    const initial =
        \\{"settings":{},"skills":[{"key":"shared:one","enabled":true}]}
    ;
    try ProviderTest.reply(&d, "extensions.get", 1, initial);
    try previewExtensionSave(&d, 2, d.catalog.extensions.settings);
    try ProviderTest.reply(&d, "extensions.get", 3, initial);
    try ProviderTest.reply(&d, "extensions.save", 2, "{}");
    const reload = try ProviderTest.take(&d, "extensions.get");
    defer reload.deinit();
    try t.expect(d.catalog.extensions_save_ticket == null);
    try t.expectEqual(3, d.catalog.extensions_ticket);
    try t.expect(d.catalog.extensions.skills.?[0].enabled);
    try ProviderTest.reply(&d, "extensions.get", 4,
        \\{"skills":[{"key":"shared:one","enabled":false}]}
    );
    try t.expect(!d.catalog.extensions.skills.?[0].enabled);
}

test "runtime command scopes retain long opaque paths and failed scans retry after five seconds" {
    const t = std.testing;
    var d = try D.init(t.allocator, t.io, .{ .persist = false }, null);
    defer d.deinit();
    d.worker = try root.app.worker.AsyncWorker.createRpcOnly(t.allocator, .{ .io = t.io, .data_dir = "" }, null, null);
    try d.select("p", "t");
    const long = try t.allocator.alloc(u8, 3100);
    defer t.allocator.free(long);
    @memset(long, 'z');
    const snapshot = try std.json.Stringify.valueAlloc(t.allocator, .{
        .Projects = &.{.{ .ID = "p", .Path = long }},
        .Threads = &.{.{ .ID = "t", .ProjectID = "p", .Worktree = "/feature|one" }},
    }, .{});
    defer t.allocator.free(snapshot);
    try d.store.applySnapshot(try p.parse(p.Snapshot, d.a, snapshot), "t");
    const rc = &d.catalog.runtime_commands;
    d.c.now = 11;
    try loadRuntimeCommands(&d, "codex");
    const scan = rc.pending.?;
    try t.expectEqualStrings("/feature|one", scan.scope.Worktree);
    try t.expectEqualStrings(long, scan.scope.ProjectPath);
    const failed = Item{ .allocator = d.a, .ticket = scan.ticket, .method = "runtime.commands", .outcome = .{ .rpc = error.DaemonOffline } };
    runtimeCommandsReply(&d, &failed);
    d.c.now = 15.99;
    try loadRuntimeCommands(&d, "codex");
    try t.expect(rc.pending == null);
    d.c.now = 16;
    try loadRuntimeCommands(&d, "codex");
    try t.expect(rc.pending.?.ticket > scan.ticket);
}

test "saving extensions drops the loaded skill menu and ignores a late scan for the same scope" {
    const t = std.testing;
    var d = try D.init(t.allocator, t.io, .{ .persist = false }, null);
    defer d.deinit();
    d.worker = try root.app.worker.AsyncWorker.createRpcOnly(t.allocator, .{ .io = t.io, .data_dir = "" }, null, null);
    const rc = &d.catalog.runtime_commands;
    const reply = try root.app.ipc_client.framing.decodeResponse(t.allocator,
        \\{"version":1,"request_id":"r","result":[{"kind":"skill","name":"demo"}]}
    , "r");
    defer reply.deinit();

    try loadRuntimeCommands(&d, "codex");
    const item = Item{
        .allocator = d.a,
        .ticket = rc.pending.?.ticket,
        .method = "runtime.commands",
        .params_json =
        \\{"Runtime":"codex"}
        ,
        .outcome = .{ .rpc = reply },
    };
    runtimeCommandsReply(&d, &item);
    projectRuntimeCommands(&d);
    try t.expectEqualStrings("demo", d.work.runtime_commands[0].name);
    try ProviderTest.reply(&d, "extensions.save", 2, "{}");
    try t.expectEqual(@as(usize, 0), d.work.runtime_commands.len);
    try t.expectEqualStrings("", d.work.runtime_commands_runtime);
    try loadRuntimeCommands(&d, "codex");
    const ticket = rc.pending.?.ticket;
    try t.expect(ticket > item.ticket);
    runtimeCommandsReply(&d, &item);
    try t.expectEqual(ticket, rc.pending.?.ticket);
    try t.expect(rc.loaded == null);
}

test "fingerprint reopening reads the same job and never starts another paid round" {
    const t = std.testing;
    const actions = @import("actions.zig");
    var d = try D.init(t.allocator, t.io, .{ .persist = false }, null);
    defer d.deinit();
    d.worker = try root.app.worker.AsyncWorker.createRpcOnly(t.allocator, .{ .io = t.io, .data_dir = "" }, null, null);
    d.modal.show(.model_providers);
    project(&d);
    const req = root.settings.ProviderFingerprintRequest{
        .provider = .{ .id = "codex_oauth" },
        .model = "gpt-6.3-astra",
        .codex_oauth = true,
        .effort = "medium",
    };
    const card = struct {
        fn open(app: *D, request: root.settings.ProviderFingerprintRequest) !void {
            var frame = root.settings.Frame{ .c = app.c, .s = &app.modal };
            try root.settings.fingerprint_modal.open(&frame, request);
            for (frame.actions.items) |act| try actions.settingsAction(app, act);
        }
    };
    const start = "providers.fingerprint.start";
    const status = "providers.fingerprint.status";
    try card.open(&d, req);
    const first = try ProviderTest.take(&d, start);
    defer first.deinit();
    d.modal.fingerprint_open = false;
    try card.open(&d, req);
    try actions.startProviderFingerprint(&d, req);
    try t.expectEqual(first.ticket + 1, d.worker.?.next_ticket);
    // Another provider with the same model starts independently. Its
    // selection survives a late acknowledgement for the first provider.
    const other = root.settings.ProviderFingerprintRequest{ .provider = .{ .id = "other" }, .model = req.model, .effort = req.effort };
    try card.open(&d, other);
    const second = try ProviderTest.take(&d, start);
    defer second.deinit();
    try ProviderTest.reply(&d, start, first.ticket,
        \\{"job_id":"a","phase":"loading_data","provider_id":"codex_oauth","model":"gpt-6.3-astra"}
    );
    const initial = try ProviderTest.take(&d, status);
    defer initial.deinit();
    try t.expectEqualStrings("", d.modal.fingerprintStatus().?.job_id);
    try ProviderTest.reply(&d, status, initial.ticket,
        \\{"job_id":"a","phase":"sampling","samples":[{"index":0,"state":"streaming","count":101,"expected_count":331}]}
    );
    try ProviderTest.reply(&d, start, second.ticket,
        \\{"job_id":"b","phase":"sampling"}
    );
    const b = try ProviderTest.take(&d, status);
    defer b.deinit();
    try card.open(&d, req);
    const reopened = try ProviderTest.take(&d, status);
    defer reopened.deinit();
    try t.expectEqualStrings("{\"job_id\":\"a\"}", reopened.params_json);
    try t.expectEqual(101, d.modal.fingerprintStatus().?.samples.?[0].count);
    try ProviderTest.reply(&d, status, b.ticket,
        \\{"job_id":"b","phase":"done","prediction":"other-result"}
    );
    try t.expectEqualStrings("a", d.modal.fingerprintStatus().?.job_id);
    try ProviderTest.reply(&d, status, reopened.ticket,
        \\{"job_id":"a","phase":"done","prediction":"first-result"}
    );
    try card.open(&d, req);
    try t.expectEqualStrings("first-result", d.modal.fingerprintStatus().?.prediction);
    try card.open(&d, other);
    try t.expectEqualStrings("other-result", d.modal.fingerprintStatus().?.prediction);
    try t.expectEqual(reopened.ticket + 1, d.worker.?.next_ticket);

    // A stale card action cannot replace a completed result either.
    try actions.startProviderFingerprint(&d, other);
    try t.expectEqual(reopened.ticket + 1, d.worker.?.next_ticket);
    var again = other;
    again.rerun = true;
    try actions.startProviderFingerprint(&d, again);
    const rerun = try ProviderTest.take(&d, start);
    defer rerun.deinit();
    try ProviderTest.reply(&d, start, rerun.ticket,
        \\{"job_id":"b2","phase":"sampling"}
    );
    const old = try ProviderTest.take(&d, status);
    defer old.deinit();
    try actions.settingsAction(&d, .{ .provider_fingerprint_cancel = "b2" });
    const cancel = try ProviderTest.take(&d, "providers.fingerprint.cancel");
    defer cancel.deinit();
    try t.expectEqualStrings("{\"job_id\":\"b2\"}", cancel.params_json);
    try ProviderTest.reply(&d, cancel.method, cancel.ticket,
        \\{"job_id":"b2","phase":"cancelled"}
    );
    try ProviderTest.reply(&d, status, old.ticket,
        \\{"job_id":"b2","phase":"sampling"}
    );
    try card.open(&d, other);
    try t.expectEqualStrings("cancelled", d.modal.fingerprintStatus().?.phase);
    try t.expectEqual(cancel.ticket + 1, d.worker.?.next_ticket);
}

test "first provider sync drops retired presets, keeps hand-added models, and preserves extensions" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const snapshot =
        \\{"settings":{"model_providers":[{"id":"new","models":[{"id":"kept","enabled":true,"agents":["agy"],"ext":42},{"id":"hand-added","enabled":false},{"id":"obsolete"}]}]}}
    ;
    const models = try discoveredModels(a, snapshot, "new", try parse(std.json.Value, a, ProviderTest.discovered), &.{.{ .id = "obsolete" }});
    try t.expectEqual(3, models.array.items.len);
    const kept = models.array.items[0].object;
    try t.expect(!kept.get("enabled").?.bool);
    try t.expectEqual(42, kept.get("ext").?.integer);
    try t.expectEqualStrings("hand-added", models.array.items[2].object.get("id").?.string);
    try t.expect(!models.array.items[2].object.get("enabled").?.bool);
}

test "rejected provider creation leaves the wizard retryable without fetching" {
    const t = std.testing;
    var d = try D.init(t.allocator, t.io, .{ .persist = false }, null);
    defer d.deinit();
    d.worker = try root.app.worker.AsyncWorker.createRpcOnly(t.allocator, .{ .io = t.io, .data_dir = "" }, null, null);
    d.modal.new_provider = 1;
    try ProviderTest.reply(&d, "settings.get", 0, ProviderTest.initial);
    try @import("actions.zig").saveProvider(&d, .{ .id = "custom-1" });
    const req = try ProviderTest.take(&d, "providers.save");
    defer req.deinit();
    const res = try root.app.ipc_client.framing.decodeResponse(t.allocator,
        \\{"version":1,"request_id":"r","error":{"code":"invalid","message":"invalid provider"}}
    , "r");
    defer res.deinit();
    try consume(&d, &.{ .allocator = d.a, .method = req.method, .ticket = req.ticket, .outcome = .{ .rpc = res } });
    try t.expect(d.catalog.provider_syncs.get("custom-1").?.phase == .save_failed);
    try t.expectEqual(1, d.modal.new_provider.?);
    try t.expectEqual(req.ticket + 1, d.worker.?.next_ticket);
}

test "new provider sync uses the confirmed connection once and waits for model persistence" {
    const t = std.testing;
    const h = ProviderTest;
    const actions = @import("actions.zig");
    var d = try D.init(t.allocator, t.io, .{ .persist = false }, null);
    defer d.deinit();
    d.worker = try root.app.worker.AsyncWorker.createRpcOnly(t.allocator, .{ .io = t.io, .data_dir = "" }, null, null);
    try h.reply(&d, "settings.get", 0, h.initial);
    try actions.saveProvider(&d, .{ .id = "new", .enabled = true });
    try actions.saveProvider(&d, .{ .id = "new", .enabled = true });
    const save = try h.take(&d, "providers.save");
    defer save.deinit();
    const job = d.catalog.provider_syncs.getPtr("new").?;
    try t.expect(job.phase == .saving);
    try h.reply(&d, "providers.save", save.ticket, "{\"probe\":true,\"quotas\":true}");
    try t.expect(d.store.refresh_settings and job.phase == .reading);
    try t.expectEqual(save.ticket + 1, d.worker.?.next_ticket);

    // Emulate a settings readback with no intervening frame projection.
    d.modal.provider = root.settings.model_studio.providerId("other", false);
    const read = try d.submit("settings.get", null);
    (try h.take(&d, "settings.get")).deinit();
    try h.reply(&d, "settings.get", read, h.snapshot);
    const request = try h.take(&d, "providers.fetch_models");
    defer request.deinit();
    const cfg = try parse(p.FetchProviderModelsParams, d.c.temp(), request.params_json);
    try t.expectEqualStrings("new", cfg.provider_id);
    try t.expectEqualStrings("http://localhost/v1", cfg.base_url);
    try t.expectEqualStrings("present", cfg.headers.?.map.get("X-Test").?);
    try t.expect(job.phase == .fetching);
    try h.reply(&d, "settings.get", read, h.snapshot);
    try actions.fetchProviderModelsEx(&d, .{ .id = "new" }, true);
    try t.expectEqual(request.ticket + 1, d.worker.?.next_ticket);
    try h.reply(&d, "providers.fetch_models", request.ticket, h.discovered);
    const write_req = try h.take(&d, "providers.save");
    defer write_req.deinit();
    const written = try parse(p.ProviderConfig, d.c.temp(), write_req.params_json);
    try t.expectEqualStrings("new", written.id);
    try t.expect(std.mem.indexOf(u8, write_req.params_json, "base_url") == null);
    const models = written.models.?;
    try t.expectEqual(2, models.len);
    try t.expectEqual(8192, models[0].context_window);
    try t.expect(!models[0].enabled and models[1].enabled);
    try t.expectEqualStrings("pi", models[0].agents.?[0]);
    try t.expectEqualStrings("latest", models[1].id);
    try t.expect(job.phase == .updating and !d.toast_active);
    try h.reply(&d, "providers.save", write_req.ticket, "{}");
    try t.expect(!d.toast_active);
    const updated = try std.fmt.allocPrint(d.c.temp(), "{{\"settings_api\":2,\"settings\":{{\"model_providers\":[{s}]}}}}", .{write_req.params_json});
    try h.reply(&d, "settings.get", write_req.ticket + 1, updated);
    try t.expect(job.phase == .ready and job.count == 2 and d.toast_active);
    try t.expectEqual(write_req.ticket + 1, d.worker.?.next_ticket);
    try t.expectEqual(root.settings.model_studio.providerId("other", false), d.modal.provider.?);
}

test "provider sync preserves models on empty or failed fetch and ignores canceled replies" {
    const t = std.testing;
    const h = ProviderTest;
    const actions = @import("actions.zig");
    var d = try D.init(t.allocator, t.io, .{ .persist = false }, null);
    defer d.deinit();
    d.worker = try root.app.worker.AsyncWorker.createRpcOnly(t.allocator, .{ .io = t.io, .data_dir = "" }, null, null);
    try h.reply(&d, "settings.get", 0, h.snapshot);
    const cfg = d.store.settings.?.value.settings.model_providers.?[0];
    for ([_]Str{ "{\"models\":[]}", "{\"error\":\"offline\"}", "{\"models\":[{}]}" }) |payload| {
        try actions.fetchProviderModelsEx(&d, cfg, true);
        const req = try h.take(&d, "providers.fetch_models");
        defer req.deinit();
        try h.reply(&d, "providers.fetch_models", req.ticket, payload);
        try t.expect(!provider_sync.busy(&d, "new"));
        try t.expectEqualStrings(h.snapshot, d.catalog.settings_json.?);
        try t.expectEqual(req.ticket + 1, d.worker.?.next_ticket);
    }
    try actions.fetchProviderModelsEx(&d, cfg, true);
    const req = try h.take(&d, "providers.fetch_models");
    defer req.deinit();
    try actions.deleteProvider(&d, "new");
    (try h.take(&d, "providers.delete")).deinit();
    const after = d.worker.?.next_ticket;
    try h.reply(&d, "providers.fetch_models", req.ticket, h.discovered);
    try t.expectEqual(after, d.worker.?.next_ticket);
    try t.expect(!d.catalog.provider_syncs.contains("new"));
}

test "empty browser panes need no engine or frame connection and late failures stay silent" {
    const t = std.testing;
    var d = try D.init(t.allocator, t.io, .{ .persist = false }, null);
    defer d.deinit();
    d.worker = try root.app.worker.AsyncWorker.createRpcOnly(t.allocator, .{ .io = t.io, .data_dir = "" }, null, null);
    d.store.connected = true;
    d.work.workspace_open = true;
    d.pane.tab = .browser;
    const b = &d.pane.browser;
    b.engine = .{ .status = "ready", .socket_path = "unused" };
    const before = d.worker.?.next_ticket;
    browser.sync(&d);
    try t.expect(d.catalog.surface == null);
    b.engine.status = "stopped";
    browser.sync(&d);
    try t.expectEqual(before, d.worker.?.next_ticket);
    b.tabs = &.{.{ .snapshot = .{ .tab_id = 1 } }};
    browser.sync(&d);
    try t.expect(d.catalog.browser_recovery.ticket != null);
    browser.sync(&d);
    try t.expectEqual(before + 1, d.worker.?.next_ticket);
    d.work.workspace_open = false;
    browser.sync(&d);
    browser.failed(&d, error.BrowserDisconnected);
    try t.expect(d.catalog.browser_recovery.ticket == null and d.catalog.browser_recovery.retry_at == null);
    try t.expect(!d.toast_active and !b.surface_unavailable);
}

test "a browser behind a modal keeps streaming until its viewport is replaced or hidden" {
    const t = std.testing;
    var d = try D.init(t.allocator, t.io, .{ .persist = false }, null);
    defer d.deinit();
    d.worker = try root.app.worker.AsyncWorker.createRpcOnly(t.allocator, .{ .io = t.io, .data_dir = "" }, null, null);
    d.store.connected = true;
    d.work.workspace_open = true;
    d.pane.tab = .browser;
    const b = &d.pane.browser;
    b.tabs = &.{.{ .snapshot = .{ .tab_id = 4 } }};
    syncBrowserVisibility(&d);
    try t.expectEqual(4, b.sent_visible_tab);
    const before = d.worker.?.next_ticket;
    d.modal.show(.agents);
    syncBrowserVisibility(&d);
    try t.expectEqual(before, d.worker.?.next_ticket);
    try t.expectEqual(4, b.sent_visible_tab);
    b.drawer = .bookmarks;
    syncBrowserVisibility(&d);
    try t.expectEqual(0, b.sent_visible_tab);
    b.drawer = null;
    syncBrowserVisibility(&d);
    try t.expectEqual(4, b.sent_visible_tab);
    d.c.scheduler.window_visible = false;
    d.reclaimBackground();
    try t.expectEqual(0, b.sent_visible_tab);
    d.c.scheduler.window_visible = true;
    syncBrowserVisibility(&d);
    try t.expectEqual(4, b.sent_visible_tab);
}

test "surface EOF discards late input and schedules a fresh browser connection" {
    const t = std.testing;
    const stream = root.app.local_stream;
    var random: [8]u8 = undefined;
    t.io.random(&random);
    const path = try std.fmt.allocPrint(t.allocator, if (builtin.os.tag == .windows) "C:\\Temp\\kephal-frame-{s}\\engine.sock" else "/tmp/kephal-frame-{s}.sock", .{std.fmt.bytesToHex(random, .lower)});
    defer t.allocator.free(path);
    var server = try stream.Server.bind(t.allocator, path);
    defer server.close();
    var d = try D.init(t.allocator, t.io, .{ .persist = false }, null);
    defer d.deinit();
    d.worker = try root.app.worker.AsyncWorker.createRpcOnly(t.allocator, .{ .io = t.io, .data_dir = "" }, null, null);
    d.store.connected = true;
    d.work.workspace_open = true;
    d.pane.tab = .browser;
    d.pane.browser.engine = .{ .status = "ready", .socket_path = path, .engine_pid = 101 };
    d.pane.browser.tabs = &.{.{ .snapshot = .{ .tab_id = 4 } }};
    syncBrowserVisibility(&d);
    try t.expectEqual(4, d.pane.browser.sent_visible_tab);
    const surface = d.catalog.surface.?;
    {
        var peer = try server.accept();
        defer peer.close();
        var reader = stream.LineReader.init(t.allocator, &peer, 8192);
        defer reader.deinit();
        try t.expect(std.mem.indexOf(u8, (try reader.nextLine()).?, "\"surface\"") != null);
    }
    for (0..200) |_| {
        surface.mutex.lockUncancelable(t.io);
        const failure = surface.failed;
        surface.mutex.unlock(t.io);
        if (failure != null) break;
        try t.io.sleep(.fromMilliseconds(5), .awake);
    } else return error.MissingSurfaceEOF;
    try surface.send(.{ .type = "late_input" });
    browser.drain(&d);
    try t.expect(d.catalog.surface == null and !d.toast_active);
    try t.expect(d.catalog.browser_recovery.retry_at != null);
}

test "a disconnected browser retries only ensure with bounded backoff and a manual retry" {
    const t = std.testing;
    var d = try D.init(t.allocator, t.io, .{ .persist = false }, null);
    defer d.deinit();
    // An empty data dir makes this test worker fail locally without a live daemon.
    d.worker = try root.app.worker.AsyncWorker.createRpcOnly(t.allocator, .{ .io = t.io, .data_dir = "" }, null, null);
    d.store.connected = true;
    d.work.workspace_open = true;
    d.pane.tab = .browser;
    const b = &d.pane.browser;
    b.tabs = &.{.{ .snapshot = .{ .tab_id = 2 } }};
    b.engine = .{ .status = "ready", .socket_path = "unused" };
    d.c.now = 3;
    browser.failed(&d, error.BrowserDisconnected);
    const recovery = &d.catalog.browser_recovery;
    for (0..3) |_| {
        const due = recovery.retry_at.?;
        try t.expect(due > d.c.now);
        browser.sync(&d);
        try t.expect(recovery.ticket == null and d.catalog.surface == null);
        d.c.now = due;
        browser.sync(&d);
        const ticket = recovery.ticket.?;
        browser.sync(&d);
        try t.expectEqual(ticket, recovery.ticket.?);
        const reply = for (0..200) |_| {
            if (d.worker.?.take()) |item| break item;
            try t.io.sleep(.fromMilliseconds(5), .awake);
        } else return error.MissingEnsure;
        defer reply.deinit();
        try t.expectEqualStrings("browser.ensure", reply.method);
        try t.expectEqualStrings("{}", reply.params_json);
        try consume(&d, reply);
    }
    try t.expect(!d.toast_active and b.surface_unavailable and recovery.retry_at == null);
    browser.sync(&d);
    try t.expect(recovery.ticket == null and d.catalog.surface == null);
    try @import("actions.zig").workspaceAction(&d, .{ .browser_engine_action = .retry });
    browser.sync(&d);
    try t.expect(!b.surface_unavailable and recovery.ticket != null);
}

test "browser replies project only sibling tabs and never focus another project's page" {
    const t = std.testing;
    var d = try D.init(t.allocator, t.io, .{ .persist = false }, null);
    defer d.deinit();
    try d.select("project-a", "a1");
    try d.store.applySnapshot(try p.parse(p.Snapshot, d.a,
        \\{"Projects":[{"ID":"project-a"},{"ID":"project-b"}],"Threads":[{"ID":"a1","ProjectID":"project-a"},{"ID":"a2","ProjectID":"project-a"},{"ID":"b1","ProjectID":"project-b"}]}
    ), "a1");
    const reply = try root.app.ipc_client.framing.decodeResponse(t.allocator,
        \\{"version":1,"request_id":"b","result":{"tabs":[{"thread_id":"a1","snapshot":{"tab_id":11}},{"thread_id":"a2","snapshot":{"tab_id":12}},{"thread_id":"b1","snapshot":{"tab_id":21}},{"thread_id":"missing","snapshot":{"tab_id":31}}]}}
    , "b");
    defer reply.deinit();
    var job = Item{ .allocator = t.allocator, .ticket = 3, .method = "browser.open", .outcome = .{ .rpc = reply } };
    try consume(&d, &job);
    const b = &d.pane.browser;
    try t.expectEqual(2, b.tabs.len);
    try t.expectEqual(12, b.active_tab);
    d.pane.tab = .browser;
    try d.togglePane();
    b.presented_tab = 12;
    b.captured_buttons = 1;
    b.find_open = true;
    try b.address.setText("https://a.example");
    try d.select("project-b", "b1");
    try t.expectEqual(1, b.tabs.len);
    try t.expectEqual(21, b.tabs[0].snapshot.tab_id);
    try t.expect(!b.find_open and b.captured_buttons == 0 and b.presented_tab == 0);
    try t.expectEqualStrings("", b.address.text());
    job.method = "browser.status";
    try consume(&d, &job);
    try t.expect(b.record(11) == null and b.record(12) == null);
    d.scope_start = 4;
    job.method = "browser.open";
    try consume(&d, &job);
    try t.expectEqual(1, b.tabs.len);
    try d.select("project-a", "a2");
    try t.expect(d.work.workspace_open and d.pane.tab == .browser);
    try t.expectEqual(12, b.active().snapshot.tab_id);
    try t.expect(b.record(21) == null);
}

test "agent reveal shows the requested chat tab once, never a sibling or the last tab" {
    const t = std.testing;
    var d = try D.init(t.allocator, t.io, .{ .persist = false }, null);
    defer d.deinit();
    try d.select("project", "one");
    try d.store.applySnapshot(try p.parse(p.Snapshot, d.a,
        \\{"Projects":[{"ID":"project"}],"Threads":[{"ID":"one","ProjectID":"project"},{"ID":"two","ProjectID":"project"}]}
    ), "one");
    const b = &d.pane.browser;
    d.work.workspace_open = false;
    d.work.workspace_bottom = true;
    d.pane.tab = .files;
    d.pane.launcher_open = true;
    const other = try root.app.ipc_client.framing.decodeResponse(t.allocator,
        \\{"version":1,"request_id":"a","result":{"reveal":{"id":4,"tab_id":3},"tabs":[{"thread_id":"two","snapshot":{"tab_id":3,"agent_driven":true}}]}}
    , "a");
    defer other.deinit();
    var item = Item{ .allocator = d.a, .ticket = 12, .method = "browser.state", .outcome = .{ .rpc = other } };
    try consume(&d, &item);
    try t.expect(!d.work.workspace_open and d.pane.launcher_open and d.pane.tab == .files);
    const opened = try root.app.ipc_client.framing.decodeResponse(t.allocator,
        \\{"version":1,"request_id":"b","result":{"reveal":{"id":5,"tab_id":7},"tabs":[
        \\  {"thread_id":"one","snapshot":{"tab_id":4}},
        \\  {"thread_id":"one","snapshot":{"tab_id":7,"url":"about:blank","agent_driven":true}},
        \\  {"thread_id":"two","snapshot":{"tab_id":8}}]}}
    , "b");
    defer opened.deinit();
    item.outcome = .{ .rpc = opened };
    b.drawer = .history;
    b.active_tab = 4;
    try consume(&d, &item);
    try t.expect(d.work.workspace_open and !d.work.workspace_bottom and !d.pane.launcher_open and d.pane.tab == .browser);
    try t.expectEqual(7, b.active_tab);
    try t.expect(b.drawer == null and !b.focus_address);
    try t.expectEqual(5, d.catalog.browser_reveal.?.id);
    browserFrameSubmitted(&d);
    try t.expect(d.catalog.browser_reveal != null);
    b.select(d.c, 4, .{});
    d.work.workspace_open = false;
    item.ticket += 1;
    try consume(&d, &item);
    try t.expect(!d.work.workspace_open and b.active_tab == 4);
    try d.select("project", "two");
    try t.expect(d.catalog.browser_reveal == null);
    try consume(&d, &item);
    try t.expect(!d.work.workspace_open and b.active_tab == 4);
}

test "browser handoff opens the current thread once and keeps the human's selected tab" {
    const t = std.testing;
    var d = try D.init(t.allocator, t.io, .{ .persist = false }, null);
    defer d.deinit();
    try d.select("project", "one");
    try d.store.applySnapshot(try p.parse(p.Snapshot, d.a,
        \\{"Projects":[{"ID":"project"}],"Threads":[{"ID":"one","ProjectID":"project"},{"ID":"two","ProjectID":"project"}]}
    ), "one");
    d.work.workspace_open = false;
    d.pane.tab = .files;
    const other = try root.app.ipc_client.framing.decodeResponse(t.allocator,
        \\{"version":1,"request_id":"a","result":{"tabs":[{"thread_id":"two","snapshot":{"tab_id":3},"handoff":{"id":"background","tab_id":3,"reason":"Sign in"}}]}}
    , "a");
    defer other.deinit();
    var job = Item{ .allocator = t.allocator, .ticket = 3, .method = "browser.status", .outcome = .{ .rpc = other } };
    try consume(&d, &job);
    try t.expect(!d.work.workspace_open and d.pane.tab == .files);
    const reply = try root.app.ipc_client.framing.decodeResponse(t.allocator,
        \\{"version":1,"request_id":"b","result":{"tabs":[
        \\{"thread_id":"two","snapshot":{"tab_id":3},"handoff":{"id":"background","tab_id":3,"reason":"Sign in"}},
        \\{"thread_id":"one","snapshot":{"tab_id":4},"handoff":{"id":"wait","tab_id":5,"reason":"Verify"}},
        \\{"thread_id":"one","snapshot":{"tab_id":5},"handoff":{"id":"wait","tab_id":5,"reason":"Verify"}}]}}
    , "b");
    defer reply.deinit();
    job.outcome = .{ .rpc = reply };
    job.ticket += 1;
    try consume(&d, &job);
    const b = &d.pane.browser;
    try t.expect(d.work.workspace_open and d.pane.tab == .browser);
    try t.expectEqual(5, b.active_tab);
    b.select(d.c, 4, .{});
    job.ticket += 1;
    try consume(&d, &job);
    try t.expectEqual(4, b.active_tab);
    try t.expectEqualStrings("one", browserOwner(&d));
    try t.expectEqualStrings("wait", b.active().handoff.?.id);
    b.select(d.c, 3, .{});
    try t.expectEqualStrings("one", browserOwner(&d));
    d.work.workspace_open = false;
    job.ticket += 1;
    try consume(&d, &job);
    try t.expect(!d.work.workspace_open);
}

test "equal PR numbers in two projects keep separate draft editors and file filters" {
    const t = std.testing;
    var d = try D.init(t.allocator, t.io, .{ .persist = false }, null);
    defer d.deinit();
    try d.select("alpha", "first");
    const key = hub.ItemKey{ .kind = .pull_requests, .number = 70 };
    const Editor = @TypeOf(d.pane.files.filter);
    try d.pane.git.drafts.put(d.a, key, try Editor.init(d.a, .{}));
    try d.pane.git.drafts.getPtr(key).?.setText("alpha review");
    try d.pane.files.filter.setText("alpha.zig");
    try d.pane.git.pr_title.setText("alpha draft");
    try d.select("beta", "second");
    try t.expect(!d.pane.git.drafts.contains(key));
    try t.expectEqualStrings("", d.pane.files.filter.text());
    try t.expectEqualStrings("", d.pane.git.pr_title.text());
    try d.pane.git.drafts.put(d.a, key, try Editor.init(d.a, .{}));
    try d.pane.git.drafts.getPtr(key).?.setText("beta review");
    try d.select("alpha", "third");
    try t.expectEqualStrings("alpha review", d.pane.git.drafts.getPtr(key).?.text());
    try t.expectEqualStrings("alpha.zig", d.pane.files.filter.text());
    try t.expectEqualStrings("alpha draft", d.pane.git.pr_title.text());
    try d.select("beta", "fourth");
    try t.expectEqualStrings("beta review", d.pane.git.drafts.getPtr(key).?.text());
}

test "empty installer acknowledgements affect only the initiating runtime and empty polls finish orphaned jobs" {
    const t = std.testing;
    var d = try D.init(t.allocator, t.io, .{ .persist = false }, null);
    defer d.deinit();
    d.modal.show(.agents);
    const codex = &d.modal.runtime_feedback[ops.index("codex").?];
    const pi = &d.modal.runtime_feedback[ops.index("pi").?];
    codex.begin(.upgrade, "", 1);
    pi.begin(.install, "", 2);
    pi.ticket = 7;
    pi.request = .start;
    const empty = try root.app.ipc_client.framing.decodeResponse(t.allocator,
        \\{"version":1,"request_id":"a","result":{}}
    , "a");
    defer empty.deinit();
    const ack = Item{ .allocator = t.allocator, .ticket = 7, .method = "runtime.install", .outcome = .{ .rpc = empty } };
    try consume(&d, &ack);
    try t.expectEqualStrings("MethodNotFound", pi.code());
    try t.expect(codex.busy());
    const poll = Item{ .allocator = t.allocator, .ticket = 8, .method = "runtime.install.status", .outcome = .{ .rpc = empty } };
    try consume(&d, &poll);
    try t.expectEqualStrings("InstallInterrupted", codex.code());
    try t.expectEqualStrings("MethodNotFound", pi.code());
}

test "late create, fork and project replies leave a later selection alone" {
    const t = std.testing;
    var d = try D.init(t.allocator, t.io, .{ .persist = false }, null);
    defer d.deinit();
    try d.select("beta", "current");
    d.scope_start = 12;
    const reply = try root.app.ipc_client.framing.decodeResponse(t.allocator,
        \\{"version":1,"request_id":"a","result":{"ID":"older","ProjectID":"alpha"}}
    , "a");
    defer reply.deinit();
    for ([_]Str{ "thread.create", "thread.fork", "project.clone", "project.create", "project.import" }) |method| {
        try consume(&d, &.{ .allocator = t.allocator, .method = method, .ticket = 11, .outcome = .{ .rpc = reply } });
        try t.expectEqualStrings("current", d.store.active_thread);
        try t.expectEqualStrings("beta", d.store.active_project);
    }
    try consume(&d, &.{ .allocator = t.allocator, .method = "thread.fork", .ticket = 13, .outcome = .{ .rpc = reply } });
    try t.expectEqualStrings("older", d.store.active_thread);
}

test "empty create response restores the draft instead of submitting a second create" {
    const t = std.testing;
    var d = try D.init(t.allocator, t.io, .{ .persist = false }, null);
    defer d.deinit();
    try d.select("alpha", "");
    d.worker = try root.app.worker.AsyncWorker.createRpcOnly(t.allocator, .{ .io = t.io, .data_dir = "missing-test-daemon" }, null, null);
    try d.send("alpha", .{ .Text = "retain this message" }, false);
    const ticket = d.worker.?.next_ticket - 1;
    try d.work.compose.restore(d.a, "alpha", .{ .Text = "typed later" });
    const reply = try root.app.ipc_client.framing.decodeResponse(t.allocator,
        \\{"version":1,"request_id":"a","result":{}}
    , "a");
    defer reply.deinit();
    completion(&d, &.{ .allocator = t.allocator, .method = "thread.create", .ticket = ticket, .outcome = .{ .rpc = reply } });
    try t.expectEqual(1, d.request_id);
    try t.expectEqual(0, d.messages.count());
    try t.expectEqualStrings("alpha", d.store.active_project);
    var it = d.work.compose.drafts.valueIterator();
    try t.expectEqualStrings("retain this message\ntyped later", it.next().?.editor.text());
}

test "async question answers fall back only on an explicit steer conflict" {
    const t = std.testing;
    var d = try D.init(t.allocator, t.io, .{ .persist = false }, null);
    defer d.deinit();
    d.worker = try root.app.worker.AsyncWorker.createRpcOnly(t.allocator, .{ .io = t.io, .data_dir = "missing-test-daemon" }, null, null);
    const answer = p.TextParams{ .ThreadID = "a", .RunID = "r", .Text = "continue", .AskReply = .{ .QuestionID = "q", .QuestionSeq = 3 } };
    try d.sendAsyncAskAnswer(answer);
    completion(&d, &.{ .allocator = t.allocator, .method = "run.steer", .ticket = d.worker.?.next_ticket - 1, .outcome = .{ .rpc = error.Timeout } });
    try t.expectEqual(1, d.request_id);
    const rejected = try root.app.ipc_client.framing.decodeResponse(t.allocator,
        \\{"version":1,"request_id":"a","error":{"code":"invalid_params","message":"InvalidParams"}}
    , "a");
    defer rejected.deinit();
    try d.sendAsyncAskAnswer(answer);
    completion(&d, &.{ .allocator = t.allocator, .method = "run.steer", .ticket = d.worker.?.next_ticket - 1, .outcome = .{ .rpc = rejected } });
    try t.expectEqual(2, d.request_id);
    const done = try root.app.ipc_client.framing.decodeResponse(t.allocator,
        \\{"version":1,"request_id":"a","error":{"code":"conflict","message":"Conflict"}}
    , "a");
    defer done.deinit();
    try d.sendAsyncAskAnswer(answer);
    completion(&d, &.{ .allocator = t.allocator, .method = "run.steer", .ticket = d.worker.?.next_ticket - 1, .outcome = .{ .rpc = done } });
    try t.expectEqual(4, d.request_id);
    try t.expectEqual(0, d.work.compose.drafts.count());
}

test "late file responses cannot discard newer edits" {
    const t = std.testing;
    var d = try D.init(t.allocator, t.io, .{ .persist = false }, null);
    defer d.deinit();
    const files = &d.pane.files;
    try files.loadDocument(.{ .Path = "a.txt", .Text = "original", .Digest = "d1" });
    d.file_request = .{ .ticket = 9, .first = 3, .last = 4 };
    try files.editor.setText("typing");
    const reply = try root.app.ipc_client.framing.decodeResponse(t.allocator,
        \\{"version":1,"request_id":"a","result":{"Path":"b.txt","Text":"another file","Digest":"d2"}}
    , "a");
    defer reply.deinit();
    try consume(&d, &.{ .allocator = t.allocator, .method = "file", .ticket = 9, .params_json = "{\"Path\":\"b.txt\"}", .outcome = .{ .rpc = reply } });
    try t.expectEqualStrings("a.txt", files.path);
    try t.expectEqualStrings("typing", files.editor.text());
    try t.expectEqualStrings("b.txt", files.pending_open_path.?);
    try t.expectEqual(3, files.pending_first);
    try t.expect(files.dirty());
}

test "returning to a project restores unsaved editor text without leaking it to the other project" {
    const t = std.testing;
    var d = try D.init(t.allocator, t.io, .{ .persist = false }, null);
    defer d.deinit();
    const files = &d.pane.files;
    try d.select("alpha", "a1");
    try files.loadDocument(.{ .Path = "same.txt", .Text = "first", .Digest = "a" });
    try files.editor.setText("alpha draft");
    try d.select("beta", "b1");
    try t.expectEqualStrings("", files.path);
    try files.loadDocument(.{ .Path = "same.txt", .Text = "second", .Digest = "b" });
    try files.editor.setText("beta draft");
    try d.select("alpha", "a1");
    try t.expectEqualStrings("alpha draft", files.editor.text());
    try t.expectEqualStrings("first", files.baseline);
    try t.expectEqualStrings("a", files.digest);
    try t.expect(files.dirty());
    try d.select("beta", "b1");
    try t.expectEqualStrings("beta draft", files.editor.text());
    try t.expectEqualStrings("b", files.digest);
}

test "save and switch waits for the matching acknowledgement and retains edits on failure or further input" {
    const t = std.testing;
    var d = try D.init(t.allocator, t.io, .{ .persist = false }, null);
    defer d.deinit();
    try d.select("p", "t");
    const files = &d.pane.files;
    try files.loadDocument(.{ .Path = "a.txt", .Text = "first", .Digest = "d1" });
    try files.editor.setText("second");
    try @import("actions.zig").openDocument(&d, "b.txt", 4, 6, false);
    try t.expectEqualStrings("b.txt", files.pending_open_path.?);
    d.worker = try root.app.worker.AsyncWorker.createRpcOnly(t.allocator, .{ .io = t.io, .data_dir = "missing-test-daemon" }, null, null);
    const save = root.workspace.WorkspaceAction{ .save_file = .{ .path = "a.txt", .text = "second", .digest = "d1", .switch_after = true } };
    try @import("actions.zig").workspaceAction(&d, save);
    try @import("actions.zig").workspaceAction(&d, save);
    try t.expectEqual(1, d.request_id);
    const failed = try root.app.ipc_client.framing.decodeResponse(t.allocator,
        \\{"version":1,"request_id":"a","error":{"code":"operation_failed","message":"DigestMismatch"}}
    , "a");
    defer failed.deinit();
    try consume(&d, &.{ .allocator = t.allocator, .method = "file.save", .ticket = files.save_ticket.?, .outcome = .{ .rpc = failed } });
    try t.expectEqual(1, d.request_id);
    try t.expect(files.save_ticket == null and files.dirty() and d.file_request == null);
    try t.expectEqualStrings("second", files.editor.text());
    try t.expectEqualStrings("b.txt", files.pending_open_path.?);

    const ack = try root.app.ipc_client.framing.decodeResponse(t.allocator,
        \\{"version":1,"request_id":"a","result":{"Path":"a.txt","Text":"second","Digest":"d2"}}
    , "a");
    defer ack.deinit();
    try @import("actions.zig").workspaceAction(&d, save);
    var node = Item{ .allocator = t.allocator, .method = "file.save", .ticket = files.save_ticket.?, .params_json =
        \\{"Path":"a.txt","Text":"second","Digest":"d1"}
    , .outcome = .{ .rpc = ack } };
    try files.editor.setText("typed while saving");
    try consume(&d, &node);
    try t.expectEqual(2, d.request_id);
    try t.expect(files.dirty() and d.file_request == null);
    try t.expectEqualStrings("typed while saving", files.editor.text());
    try t.expectEqualStrings("d2", files.digest);

    try files.loadDocument(.{ .Path = "a.txt", .Text = "first", .Digest = "d1" });
    try files.editor.setText("second");
    try @import("actions.zig").openDocument(&d, "b.txt", 4, 6, false);
    try @import("actions.zig").workspaceAction(&d, save);
    try consume(&d, &node);
    try t.expect(d.file_request == null and files.dirty());
    node.ticket = files.save_ticket.?;
    try consume(&d, &node);
    try t.expectEqual(4, d.request_id);
    try t.expect(!files.dirty() and files.pending_open_path == null);
    try t.expectEqual(4, d.file_request.?.first);
    try t.expectEqual(6, d.file_request.?.last);
}

test "a late save belongs to its worktree even when the open file has the same path and digest" {
    const t = std.testing;
    var d = try D.init(t.allocator, t.io, .{ .persist = false }, null);
    defer d.deinit();
    try d.select("p", "one");
    try d.store.applySnapshot(try p.parse(p.Snapshot, t.allocator,
        \\{"Projects":[{"ID":"p","Path":"repo"}],"Threads":[{"ID":"one","ProjectID":"p"},{"ID":"two","ProjectID":"p","Worktree":"other"},{"ID":"three","ProjectID":"p"}]}
    ), "one");
    const files = &d.pane.files;
    const file = p.File{ .Path = "a.txt", .Text = "first", .Digest = "d1" };
    try files.loadDocument(file);
    try files.editor.setText("second");
    try d.select("p", "three");
    try t.expectEqualStrings("second", files.editor.text());
    try files.setPendingOpen("next.txt");
    files.save_ticket = 41;
    files.switch_after_save = true;
    try files.editor.setText("third");
    try d.select("p", "two");
    try t.expectEqualStrings("", files.path);
    try files.loadDocument(file);
    try files.editor.setText("unrelated");
    const ack = try root.app.ipc_client.framing.decodeResponse(t.allocator,
        \\{"version":1,"request_id":"a","result":{"Path":"a.txt","Text":"second","Digest":"d2"}}
    , "a");
    defer ack.deinit();
    d.scope_start = 42;
    try consume(&d, &.{ .allocator = t.allocator, .method = "file.save", .ticket = 41, .params_json =
        \\{"Path":"a.txt","Text":"second","Digest":"d1"}
    , .outcome = .{ .rpc = ack } });
    try t.expectEqualStrings("unrelated", files.editor.text());
    try t.expectEqualStrings("d1", files.digest);
    try d.select("p", "one");
    try t.expectEqualStrings("third", files.editor.text());
    try t.expectEqualStrings("second", files.baseline);
    try t.expectEqualStrings("d2", files.digest);
    try t.expect(files.dirty() and files.save_ticket == null and files.pending_open_path == null and d.file_request == null);
}

test "a discard confirmation covers only the exact editor revision and navigation request" {
    const t = std.testing;
    var d = try D.init(t.allocator, t.io, .{ .persist = false }, null);
    defer d.deinit();
    const files = &d.pane.files;
    try files.loadDocument(.{ .Path = "a.txt", .Text = "original", .Digest = "d1" });
    try files.editor.setText("dirty");
    const reply = try root.app.ipc_client.framing.decodeResponse(t.allocator,
        \\{"version":1,"request_id":"a","result":{"Path":"b.txt","Text":"other","Digest":"d2"}}
    , "a");
    defer reply.deinit();
    var node = Item{ .allocator = t.allocator, .method = "file", .ticket = 4, .params_json = "{\"Path\":\"b.txt\"}", .outcome = .{ .rpc = reply } };
    d.file_request = .{ .ticket = 5, .discard_version = files.editor_version };
    try consume(&d, &node);
    try t.expectEqual(5, d.file_request.?.ticket);
    try t.expectEqualStrings("dirty", files.editor.text());
    try files.editor.setText("new edit");
    files.editor_version += 1;
    node.ticket = 5;
    try consume(&d, &node);
    try t.expectEqualStrings("new edit", files.editor.text());
    try t.expectEqualStrings("b.txt", files.pending_open_path.?);
    files.clearPendingOpen();
    d.file_request = .{ .ticket = 6, .discard_version = files.editor_version };
    node.ticket = 6;
    try consume(&d, &node);
    try t.expectEqualStrings("b.txt", files.path);
    try t.expectEqualStrings("other", files.editor.text());
    try t.expect(!files.dirty());
}

test "late thread creation still sends the first message, preserving the new selection and preferences" {
    const t = std.testing;
    var d = try D.init(t.allocator, t.io, .{ .persist = false }, null);
    defer d.deinit();
    try d.select("alpha", "");
    d.worker = try root.app.worker.AsyncWorker.createRpcOnly(t.allocator, .{ .io = t.io, .data_dir = "missing-test-daemon" }, null, null);
    d.modal.data.settings.title_generator.disabled = true;
    try d.send("alpha", .{ .Text = "belongs to alpha" }, false);
    const ticket = d.worker.?.next_ticket - 1;
    try d.select("beta", "newer");
    d.new_perm_mode = "restricted";
    const created = try root.app.ipc_client.framing.decodeResponse(t.allocator,
        \\{"version":1,"request_id":"a","result":{"ID":"new","ProjectID":"alpha"}}
    , "a");
    defer created.deinit();
    completion(&d, &.{ .allocator = t.allocator, .method = "thread.create", .ticket = ticket, .outcome = .{ .rpc = created } });
    try t.expectEqualStrings("newer", d.store.active_thread);
    try t.expectEqualStrings("restricted", d.new_perm_mode);
    try t.expectEqual(1, d.messages.count());
    const sent = d.messages.get(d.worker.?.next_ticket - 1).?.value;
    try t.expectEqualStrings("new", sent.params.ThreadID);
    try t.expectEqualStrings("alpha", sent.project);
    try t.expectEqualStrings("belongs to alpha", sent.params.Text);
}

test "agenticFS in-thread A to B to A parks unsaved files and rejects previous terminal completions" {
    const t = std.testing;
    var d = try D.init(t.allocator, t.io, .{ .persist = false }, null);
    defer d.deinit();
    try d.select("p", "t");
    try d.store.applySnapshot(try p.parse(p.Snapshot, d.a,
        \\{"Projects":[{"ID":"p","Path":"/original"}],"Threads":[{"ID":"t","ProjectID":"p","WorkspaceMode":"agenticfs","WorkspaceToken":"bind-1","WorkspaceID":"A","WorkspaceRevision":7}]}
    ), "t");
    try d.agentic.sync(&d);
    try t.expectEqualStrings("", d.activeWorkspaceRoot());
    try t.expectEqual(null, d.store.workspacePath("p", "t"));
    const files = &d.pane.files;
    try files.loadDocument(.{ .Path = "a.zig", .Digest = "d1", .Text = "initial", .WorkspaceRevision = 7 });
    try files.editor.setText("A draft");
    const req =
        \\{"ThreadID":"t","Path":"a.zig"}
    ;
    const bound = (try agentic.params(&d, "file.delete", req)).?;
    defer d.a.free(bound);
    try t.expect(std.mem.indexOf(u8, bound, "\"WorkspaceRevision\":7") != null);
    d.terminal_target = try d.a.dupe(u8, "t");
    d.terminal_binding = try d.a.dupe(u8, "bind-1");
    const old = (try agentic.params(&d, "terminal.input", req)).?;
    defer d.a.free(old);
    try t.expect(agentic.currentReply(&d, "terminal.attach", old));
    try d.store.applySnapshot(try p.parse(p.Snapshot, d.a,
        \\{"Projects":[{"ID":"p","Path":"/original"}],"Threads":[{"ID":"t","ProjectID":"p","WorkspaceMode":"agenticfs","WorkspaceToken":"bind-2","WorkspaceID":"B","WorkspaceRevision":1}]}
    ), "t");
    try t.expectError(error.StaleWorkspaceBinding, agentic.params(&d, "terminal.input", req));
    try d.agentic.sync(&d);
    try t.expectEqualStrings("", files.path);
    try t.expectEqualStrings("", d.terminal_binding);
    try files.loadDocument(.{ .Path = "a.zig", .Digest = "d2", .Text = "different", .WorkspaceRevision = 1 });
    try files.editor.setText("B draft");
    try d.store.applySnapshot(try p.parse(p.Snapshot, d.a,
        \\{"Projects":[{"ID":"p","Path":"/original"}],"Threads":[{"ID":"t","ProjectID":"p","WorkspaceMode":"agenticfs","WorkspaceToken":"bind-3","WorkspaceID":"A","WorkspaceRevision":10,"Worktree":"/isolated"}]}
    ), "t");
    try d.agentic.sync(&d);
    try t.expectEqualStrings("A draft", files.editor.text());
    try t.expectEqualStrings("d1", files.digest);
    try t.expectEqual(7, files.workspace_revision);
    try t.expectEqualStrings("/isolated", d.activeWorkspaceRoot());
    try t.expect(!agentic.currentReply(&d, "terminal.attach", old));
    try t.expect(!agentic.currentReply(&d, "file.delete", bound));
}

test "agenticFS settings action sends only the global switch and refreshes the current control" {
    const t = std.testing;
    const actions = @import("actions.zig");
    var d = try D.init(t.allocator, t.io, .{ .persist = false }, null);
    defer d.deinit();
    d.worker = try root.app.worker.AsyncWorker.createRpcOnly(t.allocator, .{ .io = t.io, .data_dir = "" }, null, null);

    try ProviderTest.reply(&d, "settings.get", 0,
        \\{"settings_api":2,"settings":{},"agenticfs":{"enabled":false,"revision":2}}
    );
    const before = root.settings.SettingsData.fromStore(&d.store);
    try t.expectEqual(@as(usize, 0), before.projects.len);
    try t.expect(!before.agenticfs.?.enabled);
    try actions.settingsAction(&d, .{ .set_agenticfs = .{ .enabled = true, .revision = before.agenticfs.?.revision } });
    const update = try ProviderTest.take(&d, "agenticfs.configure");
    defer update.deinit();
    // Strict decode rejects project, thread, binding and storage-policy keys.
    const req = try std.json.parseFromSlice(struct { enabled: bool, control_revision: u64 }, t.allocator, update.params_json, .{});
    defer req.deinit();
    try t.expect(req.value.enabled and req.value.control_revision == 2);
    d.store.refresh_settings = false;
    try ProviderTest.reply(&d, update.method, update.ticket,
        \\{"scope":"global","control":{"enabled":true,"revision":3},"preserved":true}
    );
    try t.expect(d.store.refresh_settings);
    try ProviderTest.reply(&d, "settings.get", update.ticket + 1,
        \\{"settings_api":2,"settings":{},"agenticfs":{"enabled":true,"revision":3}}
    );
    const after = root.settings.SettingsData.fromStore(&d.store);
    try t.expect(after.agenticfs.?.enabled and after.agenticfs.?.revision == 3);
    try d.store.select("p", "t");
    try d.store.applySnapshot(try p.parse(p.Snapshot, d.a,
        \\{"Projects":[{"ID":"p","Path":"/checkout"}],"Threads":[{"ID":"t","ProjectID":"p","Worktree":"/checkout"}]}
    ), "t");
    try actions.workAction(&d, .{ .workspace_action = .{ .kind = .create } });
    const create = try ProviderTest.take(&d, "agenticfs.new");
    defer create.deinit();
    const choice = try std.json.parseFromSlice(struct { ThreadID: Str, mode: Str, control_revision: u64 }, t.allocator, create.params_json, .{});
    defer choice.deinit();
    try t.expectEqualStrings("t", choice.value.ThreadID);
    try t.expectEqualStrings("agenticfs", choice.value.mode);
    try t.expectEqual(3, choice.value.control_revision);

    // A CLI change does not carry any project or thread identity.
    d.store.refresh_settings = false;
    d.store.applyEvent(.{ .seq = d.store.event_cursor + 1, .kind = "SettingsUpdated", .source = "agenticfs" });
    try t.expect(d.store.refresh_settings);
    try ProviderTest.reply(&d, "settings.get", create.ticket + 1,
        \\{"settings_api":2,"settings":{},"agenticfs":{"enabled":false,"revision":4}}
    );
    const off = root.settings.SettingsData.fromStore(&d.store);
    try t.expect(!off.agenticfs.?.enabled and off.agenticfs.?.revision == 4);
    const ticket = d.worker.?.next_ticket;
    try actions.workAction(&d, .{ .workspace_action = .{ .kind = .create } });
    try t.expectEqual(ticket, d.worker.?.next_ticket);
    try loadTab(&d, .data_storage);
    try t.expectEqual(ticket + 2, d.worker.?.next_ticket);
}
