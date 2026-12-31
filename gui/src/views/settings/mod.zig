//! Paint after the workbench. Consume returned intents before the next frame.
//! The host supplies borrowed snapshots and applies I/O actions on its worker.
const std = @import("std");
const ui = @import("ui");
const app = @import("app");
const core = @import("core");
const icons = @import("rich").icons;
const w = ui.widgets;
pub const protocol = app.protocol;
pub const model_name = app.model_name;
pub const runtime_ops = @import("runtime_ops.zig");
pub const model_studio = @import("model_studio.zig");
pub const model_picker = @import("model_picker.zig");
pub const fingerprint_modal = @import("fingerprint_modal.zig");
pub const controls = @import("controls.zig");
pub const release_notes = @import("release_notes.zig");
pub const Language = app.i18n.Language;
pub const Theme = ui.theme.Preset;
pub const Str = []const u8;
pub const SettingsTab = enum(u8) {
    appearance = 0,
    agents = 1,
    shortcuts = 2,
    data_storage = 3,
    usage = 4,
    projects = 5,
    extensions = 6,
    automation = 7,
    relay = 8,
    cli_terminal = 9,
    model_providers = 10,
    archived = 11,
    sandbox = 12,
    about = 13,

    pub fn label(t: SettingsTab, language: Language) Str {
        if (t == .about) return if (language == .en) "About" else "关于";
        const keys = [_]app.i18n.Key{ .general_appearance, .agent_providers, .shortcuts, .data_storage, .usage_stats, .projects, .extensions, .automation, .remote_access, .cli_terminal, .model_providers, .archived_sessions, .sandbox };
        return app.i18n.tr(language, keys[@backingInt(t)]);
    }
    pub fn icon(t: SettingsTab) icons.IconId {
        const values = [_]icons.IconId{ .palette, .bot, .keyboard, .hard_drive, .bar_chart, .panels_top_left, .blocks, .monitor, .wifi, .terminal, .layers, .archive, .shield_check, .info };
        return values[@backingInt(t)];
    }
};
pub const ModelChoice = struct {
    provider: Str,
    model: Str,
    effort: Str = "",
    source: Str = "",

    pub fn directRef(choice: ModelChoice) protocol.BotModelRef {
        return .{ .source = choice.source, .provider_id = choice.provider, .model_id = choice.model };
    }
};
pub const RuntimeDefault = struct {
    runtime: Str,
    model: Str,
    effort: Str,
    /// The explicit “Set as default agent” button also selects this runtime for new sessions.
    make_default: bool = false,
};
pub const PaletteTarget = union(enum) { command: Str, thread: Str, tab: SettingsTab, theme: Theme };

fn putJsonColor(obj: *std.json.ObjectMap, a: std.mem.Allocator, key: Str, rgb: [3]u8) !void {
    var col = std.json.ObjectMap.empty;
    try col.put(a, "R", .{ .integer = rgb[0] });
    try col.put(a, "G", .{ .integer = rgb[1] });
    try col.put(a, "B", .{ .integer = rgb[2] });
    try col.put(a, "A", .{ .integer = 255 });
    try obj.put(a, key, .{ .object = col });
}

fn putJsonPercent(obj: *std.json.ObjectMap, a: std.mem.Allocator, key: Str, percent: u8) !void {
    const member = try obj.getOrPut(a, key);
    if (!member.found_existing or member.value_ptr.* != .object) member.value_ptr.* = .{ .object = .empty };
    try member.value_ptr.object.put(a, "Set", .{ .bool = true });
    try member.value_ptr.object.put(a, "Value", .{ .integer = percent });
}

pub const Terminal = struct {
    font: Str = "",
    size: u8 = 13,
    cursor: Str = "program",
    theme: Str = "system",
    color_mode_dark: ?bool = null,
    background_transparency: ?u8 = null,
    cursor_opacity: ?u8 = null,
    foreground: ?[3]u8 = null,
    background: ?[3]u8 = null,
    cursor_color: ?[3]u8 = null,
    ansi_index: ?u8 = null,
    ansi_color: ?[3]u8 = null,
    reset_defaults: bool = false,

    /// Apply this intent to the owning preferences arena, keeping unrelated terminal members.
    pub fn apply(v: Terminal, prefs: *app.prefs.Prefs, a: std.mem.Allocator) !void {
        if (v.reset_defaults) {
            prefs.TerminalAppearance = .{ .object = .empty };
            return;
        }
        try prefs.setTerminalStyle(a, .{ .font = v.font, .size = v.size, .cursor = v.cursor, .theme = v.theme });
        const obj = &prefs.TerminalAppearance.?.object;
        if (v.background_transparency) |percent| try putJsonPercent(obj, a, "BackgroundTransparency", percent);
        if (v.cursor_opacity) |percent| try putJsonPercent(obj, a, "CursorOpacity", percent);
        const has_color_edit = v.foreground != null or v.background != null or v.cursor_color != null or (v.ansi_index != null and v.ansi_color != null);
        const color_target: *std.json.ObjectMap = if (has_color_edit) blk: {
            if (v.color_mode_dark) |is_dark| {
                const mode_key = if (is_dark) "Dark" else "Light";
                const entry = try obj.getOrPut(a, mode_key);
                if (!entry.found_existing or entry.value_ptr.* != .object) entry.value_ptr.* = .{ .object = .empty };
                break :blk &entry.value_ptr.object;
            }
            break :blk obj;
        } else obj;
        if (v.foreground) |rgb| try putJsonColor(color_target, a, "Foreground", rgb);
        if (v.background) |rgb| try putJsonColor(color_target, a, "Background", rgb);
        if (v.cursor_color) |rgb| try putJsonColor(color_target, a, "CursorColor", rgb);
        if (v.ansi_index) |idx| if (idx < 16) if (v.ansi_color) |rgb| {
            const entry = try color_target.getOrPut(a, "ANSI");
            if (!entry.found_existing or entry.value_ptr.* != .array) {
                var arr: std.json.Array = .empty;
                try arr.resize(a, 16);
                for (arr.items) |*slot| {
                    var zero = std.json.ObjectMap.empty;
                    try zero.put(a, "R", .{ .integer = 0 });
                    try zero.put(a, "G", .{ .integer = 0 });
                    try zero.put(a, "B", .{ .integer = 0 });
                    try zero.put(a, "A", .{ .integer = 0 });
                    slot.* = .{ .object = zero };
                }
                entry.value_ptr.* = .{ .array = arr };
            } else if (entry.value_ptr.array.items.len < 16) {
                const old_len = entry.value_ptr.array.items.len;
                try entry.value_ptr.array.resize(a, 16);
                for (entry.value_ptr.array.items[old_len..]) |*slot| {
                    var zero = std.json.ObjectMap.empty;
                    try zero.put(a, "R", .{ .integer = 0 });
                    try zero.put(a, "G", .{ .integer = 0 });
                    try zero.put(a, "B", .{ .integer = 0 });
                    try zero.put(a, "A", .{ .integer = 0 });
                    slot.* = .{ .object = zero };
                }
            }
            var col = std.json.ObjectMap.empty;
            try col.put(a, "R", .{ .integer = rgb[0] });
            try col.put(a, "G", .{ .integer = rgb[1] });
            try col.put(a, "B", .{ .integer = rgb[2] });
            try col.put(a, "A", .{ .integer = 255 });
            entry.value_ptr.array.items[idx] = .{ .object = col };
        };
    }
};
pub const Rule = struct { id: Str, name: Str, schedule: Str, enabled: bool };
pub const Toggle = struct { id: Str, enabled: bool };
pub const UsageSummary = struct { tokens: u64, cost_usd: ?f64 = null };
pub const Command = struct { id: Str, label: Str, zh: Str = "", shortcut: Str = "" };

/// Mirrors the daemon notification configuration. Its zero value enables every event.
pub const NotificationConfig = struct {
    disable_all: bool = false,
    disable_completed: bool = false,
    disable_waiting_input: bool = false,
    disable_error: bool = false,
    mute_sound: bool = false,
};

pub const CustomWallpaper = struct {
    ref: Str,
    name: Str = "",
    thumbnail_rgba: ?[]const u8 = null,
    thumb_w: u16 = 0,
    thumb_h: u16 = 0,
};

pub const RuntimeSaveConfig = struct {
    runtime: Str,
    config: protocol.RuntimeConfig,
};

pub const RuntimeAuthInput = struct {
    runtime: Str,
    text: Str,
};

pub const RuntimeInstallMethod = struct {
    runtime: Str,
    method: Str = "",
    upgrade: bool = false,
};

pub const ProviderOAuthStart = struct {
    provider_id: Str,
    base_url: Str = "",
};

pub const ProviderGlobalFlags = struct {
    auto_sync_local_magpie: bool = true,
    bridge_codex_to_pi: bool = false,
};

pub const SkillWriteParams = struct {
    key: Str = "",
    name: Str,
    description: Str = "",
    content: Str = "",
};

pub const HostImportKind = enum { skill, mcp, plugin, hook };
pub const HostImportCandidate = struct {
    kind: HostImportKind,
    key: Str,
};

pub const RelayClientPairParams = struct {
    relay_url: Str = "",
    qr_uri: Str = "",
    pairing_code: Str = "",
    label: Str = "",
};

pub const CodexQuotaResetParams = struct {
    credit_id: Str = "",
    idempotency_key: Str = "",
};

pub const ProjectImportPathParams = struct {
    path: Str,
};

pub const ProjectCreateNamedParams = struct {
    parent_dir: Str,
    name: Str,
};

pub const ProjectCloneRepoParams = struct {
    url: Str,
    parent_dir: Str = "",
};

pub const UpdaterOpenParams = struct {
    reveal: bool = false,
};

const tn = protocol.Tailnet;

pub const TailnetAction = union(enum) {
    show_machines,
    match: tn.MatchParams,
    config: tn.Config,
    login,
    logout,
    invite: tn.InviteParams,
    pair: tn.PairParams,
    revoke: Str,
    select: struct { peer_id: Str, thread_id: Str = "" },
    older,
    send: tn.RunParams,
    outbox: tn.OutboxParams,
    cancel: tn.RunParams,
    decide: tn.Decision,
    receipt,
    retry,
    dismiss,
};

pub const TailnetView = struct {
    pub const Catalog = struct {
        projects: []const tn.Project = &.{},
        threads: []const tn.Conversation = &.{},
    };

    status: tn.Status = .{},
    catalog: Catalog = .{},
    snapshot: ?tn.Snapshot = null,
    invite: ?tn.Invite = null,
    receipt: ?tn.Receipt = null,
    peer_id: Str = "",
    thread_id: Str = "",
    command_id: Str = "",
    error_name: Str = "",
    sync_error: Str = "",
    busy: bool = false,
    loading: bool = false,
    syncing: bool = false,
    cached: bool = false,
    saving: bool = false,
    verifying_local: bool = false,
    outbox_busy: bool = false,
    outbox_error: Str = "",
    deliveries: []const tn.Delivery = &.{},
    last_synced: f64 = 0,
    retry_at: f64 = 0,
    sync_started: f64 = 0,
    history_loading: bool = false,
    history_error: Str = "",
    restored_at: f64 = 0,

    pub fn slow(self: TailnetView, now: f64) bool {
        if (self.syncing and self.sync_started > 0 and now - self.sync_started > 6) return true;
        for (self.deliveries) |item| {
            if (item.pending() and (item.uncertain or item.attempts > 1)) return true;
        }
        return false;
    }

    pub fn canQueue(self: TailnetView) bool {
        const peer = self.host() orelse return false;
        if (!peer.control or self.thread_id.len == 0 or self.saving) return false;
        for ([_]Str{ "Forbidden", "WrongTarget", "Unpaired", "LocalIdentityChanged", "PeerChanged", "NotFound", "NodeExpired" }) |code|
            if (equal(self.sync_error, code)) return false;
        for (self.status.networks) |network| if (network.mode == peer.mode and network.enabled) return true;
        return false;
    }

    pub fn host(self: TailnetView) ?tn.Peer {
        for (self.status.peers) |peer| {
            if (peer.outgoing and !peer.pending and equal(peer.peer_id, self.peer_id)) return peer;
        }
        return null;
    }
};

/// A model card opens its latest round. Keep only the public status and
/// routing information, never the provider's credentials or sampled text.
pub const FingerprintJob = struct {
    pub const Map = std.AutoHashMapUnmanaged(u64, FingerprintJob);

    status: protocol.ProviderFingerprintStatus = .{ .phase = "loading_data" },
    arena: ?std.heap.ArenaAllocator = null,
    ticket: ?u64 = null,
    refresh: bool = false,

    pub fn key(provider: Str, model: Str, effort: Str, codex: bool) u64 {
        const source = id(if (codex) "fingerprint.codex" else "fingerprint.provider");
        return keyed(keyed(keyed(source, provider), model), effort);
    }

    pub fn deinit(job: *FingerprintJob) void {
        if (job.arena) |*ar| ar.deinit();
    }
};

pub const ProviderFingerprintRequest = struct {
    provider: protocol.ProviderConfig,
    model: Str,
    effort: Str = "",
    count: usize = 3,
    strict: bool = false,
    codex_oauth: bool = false,
    /// Only the explicit rerun button may replace a finished round.
    rerun: bool = false,

    pub fn target(req: ProviderFingerprintRequest) u64 {
        return FingerprintJob.key(if (req.codex_oauth) "codex_oauth" else req.provider.id, req.model, req.effort, req.codex_oauth);
    }
};
pub const SettingsAction = union(enum) {
    close_settings,
    select_tab: SettingsTab,
    set_theme_preset: Theme,
    set_dark_mode: bool,
    set_appearance: app.prefs.AppearanceMode,
    set_glass_transparency: u8,
    set_reduce_transparency: bool,
    set_wallpaper: Str,
    choose_wallpaper_file,
    wallpaper_paste_image,
    wallpaper_delete: Str,
    set_wallpaper_fit: Str,
    set_wallpaper_blur: u8,
    set_wallpaper_clarity: u8,
    set_language: Language,
    set_reduce_motion: bool,
    set_close_to_tray: bool,
    set_chat_font_size: u8,
    set_auto_fold: bool,
    set_stream_config: app.prefs.StreamTextPrefs,
    set_ui_font: Str,
    set_code_font: Str,
    set_diff_split: bool,
    set_title_generator: protocol.TitleGeneratorConfig,
    set_jev_config: protocol.JevConfig,
    set_notifications: NotificationConfig,
    test_notification,
    refresh_runtimes,
    refresh_models,
    open_releases,
    open_url: Str,
    copy_text: Str,
    check_updates,
    set_updater_config: protocol.UpdaterConfig,
    set_proxy_config: protocol.ProxyConfig,
    updater_download: Str,
    updater_cancel,
    updater_open_downloaded: UpdaterOpenParams,
    runtime_login: Str,
    runtime_logout: Str,
    runtime_check_status: Str,
    runtime_oauth_login: struct { runtime: Str, provider: Str },
    runtime_oauth_logout: struct { runtime: Str, provider: Str, credential_id: Str },
    runtime_install: Str,
    runtime_install_method: RuntimeInstallMethod,
    runtime_install_cancel: Str,
    runtime_auth_input: RuntimeAuthInput,
    runtime_auth_cancel: Str,
    runtime_browse_executable: Str,
    runtime_save_config: RuntimeSaveConfig,
    runtime_set_default: RuntimeDefault,
    storage_maintain,
    reveal_data_dir,
    restart_backend_daemon,
    shutdown_daemon_and_quit,
    refresh_usage,
    reset_codex_quota,
    reset_codex_quota_card: CodexQuotaResetParams,
    project_import,
    project_create,
    project_clone,
    project_import_path: ProjectImportPathParams,
    project_create_named: ProjectCreateNamedParams,
    project_clone_repo: ProjectCloneRepoParams,
    project_browse_parent: u64,
    project_update: protocol.ProjectUpdateParams,
    set_agenticfs: struct { enabled: bool, revision: u64 },
    project_pin: Toggle,
    project_archive: Toggle,
    project_remove: Str,
    extension_reload,
    extensions_save_settings: protocol.ExtensionSettings,
    project_extensions_save: struct {
        project_id: Str,
        overrides: ?protocol.ProjectExtensionOverride,
        legacy: protocol.ExtensionSettings,
    },
    extension_create_skill: SkillWriteParams,
    extension_read_skill: Str,
    extension_save_skill: SkillWriteParams,
    extension_delete_skill: Str,
    extension_save_mcp: protocol.MCPServerConfig,
    extension_import_mcp_json: Str,
    extension_delete_mcp: Str,
    extension_import_local_plugin,
    extension_plugin_reload: Str,
    extension_delete_plugin: Str,
    extension_search_market: Str,
    extension_pi_check_compat: Str,
    extension_pi_install: Str,
    extension_pi_update: Str,
    extension_probe: Str,
    extension_save_hook: protocol.HookConfig,
    extension_delete_hook: Str,
    extension_test_hook: Str,
    extension_import_host: HostImportCandidate,
    automation_set_enabled: Toggle,
    computer_refresh,
    computer_set_enabled: bool,
    computer_set_config: protocol.ComputerUseConfig,
    computer_check_update,
    computer_install,
    computer_update,
    computer_install_cancel,
    computer_grant_permissions,
    computer_list_tools,
    tailnet: TailnetAction,
    relay_refresh,
    relay_save_config: protocol.RelayConfig,
    relay_pair_start,
    relay_pair_cancel,
    relay_invite_create,
    relay_peer_revoke: Str,
    relay_client_connect: Str,
    relay_client_disconnect,
    relay_client_ping,
    relay_client_remove: Str,
    relay_client_pair: RelayClientPairParams,
    refresh_cli_terminal,
    save_cli_terminal: protocol.CliTerminal,
    set_terminal: Terminal,
    provider_detect_magpie,
    set_provider_global_flags: ProviderGlobalFlags,
    provider_oauth_start: ProviderOAuthStart,
    provider_oauth_cancel: Str,
    provider_oauth_logout: Str,
    provider_test_connection: protocol.ProviderConfig,
    provider_fetch_models: protocol.ProviderConfig,
    provider_fingerprint_start: ProviderFingerprintRequest,
    provider_fingerprint_status: Str,
    provider_fingerprint_cancel: Str,
    provider_save: protocol.ProviderConfig,
    provider_delete: Str,
    select_model_default: ModelChoice,
    toggle_favorite_model: ModelChoice,
    thread_unarchive: Str,
    thread_delete: Str,
    sandbox_save: protocol.SandboxConfig,
    sandbox_test: protocol.SandboxConfig,
    palette_execute: PaletteTarget,
    pick_project: Str,
    close_palette,
    close_project_picker,
    workspace_create: struct { name: Str, folders: []const protocol.WorkspaceFolder },
    workspace_update: struct { project_id: Str, name: Str, folders: []const protocol.WorkspaceFolder },
};
pub const MarketItem = struct {
    name: Str,
    description: Str = "",
    version: Str = "",
    author: Str = "",
    source: Str = "",
    category: Str = "",
    monthly_downloads: i64 = 0,
    updated_at: Str = "",
    installed_version: Str = "",
    installed: bool = false,
    update_available: bool = false,
    compat: ?protocol.PiCompatReport = null,
};
/// One entry per provider, independent of the selected card or wizard.
pub const ProviderSync = struct {
    pub const Map = std.array_hash_map.String(ProviderSync);
    pub const Phase = enum { idle, saving, reading, fetching, updating, ready, save_failed, fetch_failed, empty };

    phase: Phase = .idle,
    ticket: ?u64 = null,
    added: bool = false,
    /// Static preset entries distinguish wizard defaults from hand-added models.
    wizard_defaults: ?[]const protocol.CustomModelEntry = null,
    count: usize = 0,
    completed_at: f64 = 0,

    pub fn saving(self: ProviderSync) bool {
        return self.phase == .saving or self.phase == .reading;
    }

    pub fn busy(self: ProviderSync) bool {
        return self.saving() or self.phase == .fetching or self.phase == .updating;
    }
};

pub const SettingsData = struct {
    // Projects are in most-recent-first order. Pinned entries retain that order.
    projects: []const protocol.Project = &.{},
    threads: []const protocol.Thread = &.{},
    runtimes: []const protocol.RuntimeInfo = &.{},
    settings: protocol.Settings = .{},
    agenticfs: ?protocol.AgenticFSControl = null,
    data_dir: Str = "",
    connected: bool = false,
    active_project: Str = "",
    settings_syncing: bool = false,
    notification_permission_denied: bool = false,
    supports_tray: bool = false,
    tray_available: bool = false,
    storage: ?protocol.StorageStats = null,
    storage_maintaining: bool = false,
    storage_maintain_status: Str = "",
    storage_maintain_ok: ?bool = null,
    daemon: ?protocol.ConnectInfo = null,
    daemon_pid: ?u32 = null,
    snapshot_active_runs: usize = 0,
    active_jobs: i64 = 0,
    restarting: bool = false,
    usage: [3]?UsageSummary = @splat(null),
    usage_stats: ?protocol.UsageStats = null,
    notifications: NotificationConfig = .{},
    quotas: []const protocol.ProviderQuotaInfo = &.{},
    quotas_loading: bool = false,
    quotas_refresh_error: Str = "",
    quotas_refresh_ok: bool = false,
    codex_reset_busy: bool = false,
    codex_reset_error: Str = "",
    extensions: protocol.ExtensionsState = .{},
    market: []const MarketItem = &.{},
    market_loading: bool = false,
    market_error: Str = "",
    active_thread: Str = "",
    skill_editor_key: Str = "",
    skill_editor_content: Str = "",
    mcp_probe_key: Str = "",
    mcp_probe_status: Str = "",
    mcp_probe_ok: ?bool = null,
    hook_test_key: Str = "",
    hook_test_status: Str = "",
    hook_test_ok: ?bool = null,
    pi_compat_target: Str = "",
    pi_compat: ?protocol.PiCompatReport = null,
    rules: []const Rule = &.{},
    computer: ?protocol.ComputerState = null,
    computer_tools_count: usize = 0,
    computer_tools: []const Str = &.{},
    updater: ?protocol.AppUpdateState = null,
    auth_jobs: []const protocol.AuthJob = &.{},
    install_status: ?protocol.InstallStatusResponse = null,
    provider_oauth: []const protocol.ProviderOAuthStatus = &.{},
    fingerprint_jobs: ?*const FingerprintJob.Map = null,
    magpie_status: Str = "",
    magpie_base_url: Str = "",
    fetched_models: []const protocol.CustomModelEntry = &.{},
    fetched_provider_id: Str = "",
    tailnet: TailnetView = .{},
    relay: ?protocol.RelayStatus = null,
    relay_loading: bool = false,
    terminal: Terminal = .{},
    cli_capabilities: protocol.CliTerminalCapabilities = .{},
    sandbox_backends: []const protocol.SandboxBackendOption = &.{},
    sandbox_policy_preview: Str = "",
    selected_model: ModelChoice = .{ .provider = "", .model = "" },
    favorites: []const ModelChoice = &.{},
    commands: []const Command = &.{},
    ui_fonts: []const Str = &.{ "JetBrains Mono", "OpenSI Mono" },
    code_fonts: []const Str = &.{ "JetBrains Mono", "OpenSI Mono" },
    reduce_transparency: bool = false,
    system_reduce_transparency: bool = false,
    custom_wallpapers: []const CustomWallpaper = &.{},
    provider_status: Str = "",
    provider_syncs: ?*const ProviderSync.Map = null,
    sandbox_status: Str = "",
    sandbox_test_result: ?protocol.SandboxTestResult = null,
    proxy_status: ?protocol.ProxyStatus = null,

    pub fn providerSync(data: *const SettingsData, provider_id: Str) ProviderSync {
        const syncs = data.provider_syncs orelse return .{};
        return syncs.get(provider_id) orelse .{};
    }

    /// Refresh borrowed store projections after a store update and before painting.
    pub fn fromStore(store: *const app.AppStore) SettingsData {
        const snap = if (store.snapshot) |parsed| parsed.value else protocol.Snapshot{};
        var result = SettingsData{
            .connected = store.connected,
            .active_project = store.active_project,
            .active_thread = store.active_thread,
            .settings_syncing = store.refresh_settings,
            .projects = snap.Projects orelse &.{},
            .threads = snap.Threads orelse &.{},
            .settings = if (store.settings) |v| v.value.settings else .{},
            .agenticfs = if (store.settings) |v| v.value.agenticfs else null,
            .data_dir = if (store.settings) |v| v.value.data_dir else "",
            .proxy_status = if (store.settings) |v| v.value.proxy_status else null,
            .usage_stats = if (store.usage) |v| v.value else null,
            .storage = if (store.storage) |v| v.value else null,
            .daemon = if (store.daemon) |v| v.value else null,
            .daemon_pid = store.daemon_pid,
            .snapshot_active_runs = store.active_runs.len,
        };
        result.cli_capabilities = if (store.cli_capabilities) |v| v.value else .{ .config = result.settings.cli_terminal };
        // The store returns chronological local-day buckets ending today.
        if (store.usage) |usage| if (usage.value.daily) |days| {
            for ([_]usize{ 1, 7, 30 }, &result.usage) |window, *summary| {
                if (days.len < window) continue;
                var tokens: u64 = 0;
                for (days[days.len - window ..]) |day| tokens +|= @intCast(@max(0, day.total_tokens));
                summary.* = .{ .tokens = tokens };
            }
        };
        return result;
    }
};
pub const Scroll = struct { offset: f32 = 0, height: f32 = 0, grab: f32 = 0 };
pub const workspace_tab = 5;
pub const workspace_folder_tab = 6;
pub const PaletteRow = struct { key: u64, y: f32 };
pub const OverlayState = struct { open: bool = false, selected: usize = 0, first: usize = 0 };
pub const Editor = core.editor_core.EditorCore;
const BoundEditor = struct { value: Editor, source_hash: u64 };
pub const PickerDirEntry = struct {
    name: []u8,
    hidden: bool = false,
};
const runtime_count = @import("tabs_general.zig").runtime_ids.len;

pub const StreamPreviewState = struct {
    start_at: f64 = -1,
    settled_at: f64 = -1,
    config_sig: u64 = 0,
    sample_mode: u8 = 0, // 0 = Chat + Code, 1 = Prose, 2 = Code
    bursty: bool = true,
    loop: bool = false,
    prose_pacer: ui.stream_text.StreamPacer = .{},
    code_pacer: ui.stream_text.StreamPacer = .{},
    prose_rev: u64 = 0,
    code_rev: u64 = 0,

    pub fn restart(self: *StreamPreviewState, now: f64) void {
        self.start_at = now;
        self.settled_at = -1;
        self.prose_pacer = .{};
        self.code_pacer = .{};
        self.prose_rev = 0;
        self.code_rev = 0;
    }
};

pub const SettingsState = struct {
    allocator: std.mem.Allocator,
    open: bool = false,
    tab: SettingsTab = .appearance,
    painted_tab: ?SettingsTab = null,
    prefs: app.prefs.Prefs = .{},
    data: SettingsData = .{},
    palette: OverlayState = .{},
    picker: OverlayState = .{},
    palette_scroll: Scroll = .{},
    palette_rows: [12]PaletteRow = undefined,
    palette_row_count: usize = 0,
    palette_exits: [12]PaletteRow = undefined,
    palette_exit_count: usize = 0,
    palette_filter: u64 = 0,
    palette_filtered_at: f64 = -1,
    picker_focus_page: ?u8 = null,
    picker_tab: u8 = 0,
    ws_edit_id: ?[]u8 = null,
    ws_folders: std.ArrayList(OwnedWsFolder) = .empty,
    ws_scroll: Scroll = .{},
    ws_quick_scroll: Scroll = .{},
    ws_reveal: ?usize = null,
    picker_dir_scroll: Scroll = .{},
    picker_dir_index: isize = -1,
    picker_dir_initialized: bool = false,
    picker_dir_truncated: bool = false,
    picker_dir_cache_valid: bool = false,
    picker_dir_cache_path: [512]u8 = @splat(0),
    picker_dir_cache_len: usize = 0,
    picker_dir_entries: std.ArrayList(PickerDirEntry) = .empty,
    rail_filter_open: bool = false,
    rail_scroll: Scroll = .{},
    pages: [14]Scroll = @splat(.{}),
    provider_scroll: Scroll = .{},
    model_scroll: Scroll = .{},
    font_picker_open: ?u64 = null,
    font_picker_scroll: Scroll = .{},
    model_picker: model_picker.PickerState,
    reduce_transparency_override: ?bool = null,
    system_reduce_transparency: bool = false,
    capability_filter: usize = 0,
    provider_config_open: bool = true,
    provider_wizard_step: u8 = 0,
    provider_wizard_defaults: []const protocol.CustomModelEntry = &.{},
    reveal_added_provider: bool = false,
    provider_show_key: bool = false,
    provider_headers_open: bool = false,
    provider_header_rows: usize = 0,
    provider_header_synced: u64 = 0,
    provider_add_model_open: bool = false,
    provider_fetch_drawer_open: bool = false,
    provider_fetch_show_all: bool = false,
    provider_editing_model: ?u64 = null,
    provider_draft_agents: u32 = 0,
    provider_draft_agents_key: u64 = 0,
    provider_draft_enabled: ?bool = null,
    provider_draft_enabled_key: u64 = 0,
    provider_draft_image_compat: ?@import("model_studio.zig").ImageCompat = null,
    provider_draft_image_compat_key: u64 = 0,
    provider_models_key: u64 = 0,
    provider_models_source_hash: u64 = 0,
    provider_models_draft: std.ArrayList(protocol.CustomModelEntry) = .empty,
    provider_models_arena: ?std.heap.ArenaAllocator = null,
    provider: ?u64 = null,
    provider_agent_filter: usize = 0,
    saving_provider: ?u64 = null,
    pending_host: ?u64 = null,
    pending_shell: ?u64 = null,
    terminal_appearance_open: bool = false,
    terminal_preview_transparency: ?u8 = null,
    terminal_cursor_opacity: ?u8 = null,
    terminal_ansi_open: bool = false,
    terminal_ansi_edit_idx: ?usize = null,
    new_provider: ?u32 = null,
    next_provider_number: u32 = 1,
    extension_tab: usize = 0,
    ext_previews: [5]std.ArrayList(@import("extensions_tab.zig").DescriptionPreview) = @splat(.empty),
    ext_agent_filter: usize = 0,
    ext_origin_filter: usize = 0,
    market_category: usize = 0,
    market_sort: usize = 0,
    market_compatible: bool = false,
    ext_market_open: bool = false,
    ext_scope_menu: ?u64 = null,
    project_extensions_open: ?u64 = null,
    project_extension_tab: usize = 0,
    terminal_color_open: ?u64 = null,
    ext_create_skill_open: bool = false,
    ext_edit_skill_key: ?u64 = null,
    ext_mcp_form_open: bool = false,
    ext_mcp_import_open: bool = false,
    ext_mcp_edit_key: ?u64 = null,
    ext_mcp_transport: usize = 0,
    ext_hook_form_open: bool = false,
    ext_hook_edit_key: ?u64 = null,
    ext_hook_event: usize = 0,
    ext_host_open: bool = false,
    usage_filter: usize = 0,
    usage_target: ?u64 = null,
    usage_highlight: ?u64 = null,
    usage_highlight_until: f64 = 0,
    trend_range: usize = 1,
    trend_tokens: bool = false,
    reset_scroll: Scroll = .{},
    usage_compact: bool = false,
    usage_schedule_filter: usize = 0,
    usage_schedule_expanded: bool = false,
    usage_agent_sessions: bool = false,
    usage_selected_day: ?usize = null,
    usage_group_page: [8]usize = @splat(0),
    archived_expanded: std.AutoHashMapUnmanaged(u64, void) = .empty,
    computer_logs_scroll: Scroll = .{},
    computer_log_job: u64 = 0,
    updater_notes_scroll: Scroll = .{},
    release_document: ?ui.static_markdown.Document = null,
    remote_page: ?usize = null,
    remote_controls: Scroll = .{},
    tailnet_advanced: bool = false,
    tailnet_mode: tn.Mode = .system,
    tailnet_device: u64 = 0,
    tailnet_scope: u64 = 0,
    tailnet_control: bool = false,
    tailnet_approve: bool = false,
    tailnet_confirm: u64 = 0,
    tailnet_expand_queue: bool = false,
    relay_enabled_override: ?bool = null,
    relay_reg_key_visible: bool = false,
    relay_refresh_deadline: f64 = 0,
    relay_refresh_snapshot: usize = 0,
    relay_client_pair_mode: usize = 0,
    qr_cache_hash: u64 = 0,
    qr_cache_uv: ?ui.scene.Rect = null,
    qr_cache_engine: usize = 0,
    wp_thumb_cache: std.AutoHashMapUnmanaged(u64, ui.scene.Rect) = .empty,
    wp_thumb_engine: usize = 0,
    runtime_index: usize = 0,
    runtime_feedback: [runtime_count]runtime_ops.Feedback = @splat(.{}),
    runtime_refresh_ticket: ?u64 = null,
    runtime_subtab: usize = 0,
    runtime_env_expanded: [runtime_count]bool = @splat(false),
    runtime_install_method: [runtime_count]usize = @splat(0),
    runtime_env_rows: [runtime_count]usize = @splat(0),
    runtime_env_synced: [runtime_count]u64 = @splat(0),
    cua_details_open: bool = false,
    selected_project: ?u64 = null,
    project_scope_open: bool = false,
    project_scope_scroll: Scroll = .{},
    project_icon_pop_open: bool = false,
    project_archive_target: ?u64 = null,
    project_exit: ?struct { key: u64, frame: u64, tween: core.motion.Tween } = null,
    project_confirm_delete: ?u64 = null,
    provider_confirm_delete_id: [128]u8 = @splat(0),
    provider_confirm_delete_id_len: usize = 0,
    provider_confirm_delete_name: [128]u8 = @splat(0),
    provider_confirm_delete_name_len: usize = 0,
    fingerprint_open: bool = false,
    fingerprint_target: u64 = 0,
    fingerprint_scroll: Scroll = .{},
    fingerprint_provider_id: [128]u8 = @splat(0),
    fingerprint_provider_id_len: usize = 0,
    fingerprint_model: [256]u8 = @splat(0),
    fingerprint_model_len: usize = 0,
    fingerprint_effort: [32]u8 = @splat(0),
    fingerprint_effort_len: usize = 0,
    fingerprint_codex_oauth: bool = false,
    menu: ?u64 = null,
    confirm_restart: bool = false,
    confirm_shutdown: bool = false,
    confirm_reset_open: bool = false,
    reset_selected_card: [128]u8 = @splat(0),
    reset_selected_card_len: usize = 0,
    reset_attempt_nonce: [48]u8 = @splat(0),
    reset_attempt_nonce_len: usize = 0,
    reset_attempt_seq: u64 = 0,
    confirm_delete: ?u64 = null,
    sandbox_mode: ?u64 = null,
    sandbox_network: ?bool = null,
    sandbox_ssh_agent: ?bool = null,
    sandbox_gpu: ?bool = null,
    sandbox_project_idx: usize = 0,
    sandbox_project_backend: ?u64 = null,
    sandbox_project_read: ?bool = null,
    sandbox_new_access: usize = 0,
    stream_preview: StreamPreviewState = .{},
    editors: std.AutoHashMapUnmanaged(u64, *BoundEditor) = .empty,

    pub fn init(allocator: std.mem.Allocator) SettingsState {
        return .{
            .allocator = allocator,
            .model_picker = model_picker.PickerState.init(allocator),
        };
    }
    pub fn deinit(s: *SettingsState) void {
        s.model_picker.deinit();
        if (s.release_document) |*doc| doc.deinit();
        var it = s.editors.valueIterator();
        while (it.next()) |entry| {
            entry.*.value.deinit();
            s.allocator.destroy(entry.*);
        }
        s.editors.deinit(s.allocator);
        s.provider_models_draft.deinit(s.allocator);
        if (s.provider_models_arena) |*arena| arena.deinit();
        s.wp_thumb_cache.deinit(s.allocator);
        for (&s.ext_previews) |*previews| previews.deinit(s.allocator);
        s.archived_expanded.deinit(s.allocator);
        for (s.picker_dir_entries.items) |entry| s.allocator.free(entry.name);
        s.picker_dir_entries.deinit(s.allocator);
        s.clearWorkspaceDraft();
        s.ws_folders.deinit(s.allocator);
    }

    pub fn setProviderConfirmDelete(s: *SettingsState, provider_id: Str, provider_name: Str) void {
        const id_n = @min(provider_id.len, s.provider_confirm_delete_id.len);
        @memcpy(s.provider_confirm_delete_id[0..id_n], provider_id[0..id_n]);
        s.provider_confirm_delete_id_len = id_n;
        const name_n = @min(provider_name.len, s.provider_confirm_delete_name.len);
        @memcpy(s.provider_confirm_delete_name[0..name_n], provider_name[0..name_n]);
        s.provider_confirm_delete_name_len = name_n;
    }

    pub fn clearProviderConfirmDelete(s: *SettingsState) void {
        s.provider_confirm_delete_id_len = 0;
        s.provider_confirm_delete_name_len = 0;
    }

    pub fn providerConfirmDeleteId(s: *const SettingsState) Str {
        return s.provider_confirm_delete_id[0..s.provider_confirm_delete_id_len];
    }

    pub fn providerConfirmDeleteName(s: *const SettingsState) Str {
        return s.provider_confirm_delete_name[0..s.provider_confirm_delete_name_len];
    }
    pub fn setFingerprintTarget(s: *SettingsState, provider_id: Str, model: Str, effort: Str, codex_oauth: bool) void {
        const target = FingerprintJob.key(provider_id, model, effort, codex_oauth);
        if (s.fingerprint_target != target) s.fingerprint_scroll = .{};
        s.fingerprint_target = target;
        const plen = @min(provider_id.len, s.fingerprint_provider_id.len);
        @memcpy(s.fingerprint_provider_id[0..plen], provider_id[0..plen]);
        s.fingerprint_provider_id_len = plen;
        const mlen = @min(model.len, s.fingerprint_model.len);
        @memcpy(s.fingerprint_model[0..mlen], model[0..mlen]);
        s.fingerprint_model_len = mlen;
        const elen = @min(effort.len, s.fingerprint_effort.len);
        @memcpy(s.fingerprint_effort[0..elen], effort[0..elen]);
        s.fingerprint_effort_len = elen;
        s.fingerprint_codex_oauth = codex_oauth;
    }
    pub fn fingerprintStatus(s: *const SettingsState) ?protocol.ProviderFingerprintStatus {
        const jobs = s.data.fingerprint_jobs orelse return null;
        const job = jobs.getPtr(s.fingerprint_target) orelse return null;
        return job.status;
    }
    pub fn fingerprintProviderId(s: *const SettingsState) Str {
        return s.fingerprint_provider_id[0..s.fingerprint_provider_id_len];
    }
    pub fn fingerprintModel(s: *const SettingsState) Str {
        return s.fingerprint_model[0..s.fingerprint_model_len];
    }
    pub fn fingerprintEffort(s: *const SettingsState) Str {
        return s.fingerprint_effort[0..s.fingerprint_effort_len];
    }

    pub const OwnedWsFolder = struct { alias: []u8, path: []u8 };

    pub fn clearWorkspaceDraft(s: *SettingsState) void {
        if (s.ws_edit_id) |eid| {
            s.allocator.free(eid);
            s.ws_edit_id = null;
        }
        for (s.ws_folders.items) |f| {
            s.allocator.free(f.alias);
            s.allocator.free(f.path);
        }
        s.ws_folders.clearRetainingCapacity();
        s.ws_scroll = .{};
        s.ws_quick_scroll = .{};
        s.ws_reveal = null;
    }

    pub fn workspaceFolderIndex(s: *const SettingsState, path: Str) ?usize {
        const windows = @import("builtin").os.tag == .windows;
        const separators = if (windows) "/\\" else "/";
        const target = std.mem.trimEnd(u8, path, separators);
        for (s.ws_folders.items, 0..) |existing, i| {
            const bound = std.mem.trimEnd(u8, existing.path, separators);
            if (!windows) {
                if (equal(bound, target)) return i;
                continue;
            }
            if (bound.len != target.len) continue;
            for (bound, target) |a, b| {
                if (std.ascii.toLower(a) != std.ascii.toLower(b) and
                    !(std.fs.path.isSep(a) and std.fs.path.isSep(b))) break;
            } else return i;
        }
        return null;
    }

    pub fn addWorkspaceFolder(s: *SettingsState, alias: Str, path: Str) !void {
        const trimmed = std.mem.trim(u8, path, " \t\r\n");
        if (trimmed.len == 0) return;
        if (s.workspaceFolderIndex(trimmed)) |idx| {
            s.ws_reveal = idx;
            return;
        }
        const a_dup = try s.allocator.dupe(u8, std.mem.trim(u8, alias, " \t\r\n"));
        errdefer s.allocator.free(a_dup);
        const p_dup = try s.allocator.dupe(u8, trimmed);
        errdefer s.allocator.free(p_dup);
        try s.ws_folders.append(s.allocator, .{ .alias = a_dup, .path = p_dup });
        s.ws_reveal = s.ws_folders.items.len - 1;
    }

    pub fn removeWorkspaceFolder(s: *SettingsState, idx: usize) void {
        if (idx >= s.ws_folders.items.len) return;
        const removed = s.ws_folders.orderedRemove(idx);
        s.ws_reveal = null;
        s.allocator.free(removed.alias);
        s.allocator.free(removed.path);
    }

    pub fn showWorkspaceModal(s: *SettingsState, existing: ?protocol.Project) !void {
        try s.showProjectPicker();
        s.picker_tab = workspace_tab;
        if (existing) |proj| {
            s.ws_edit_id = try s.allocator.dupe(u8, proj.ID);
            try (try s.editor(id("picker.ws.name"), "", false)).setText(proj.Name);
            if (proj.Folders) |folders| {
                for (folders) |fl| try s.addWorkspaceFolder(fl.Alias, fl.Path);
            }
            s.ws_reveal = null;
        } else {
            try (try s.editor(id("picker.ws.name"), "", false)).setText("");
        }
    }
    pub fn editor(s: *SettingsState, key: u64, initial: Str, multi: bool) !*Editor {
        const source_hash = id(initial);
        if (s.editors.get(key)) |entry| {
            // Accept an asynchronous refresh when the user has no pending edit.
            if (entry.source_hash != source_hash) {
                if (id(entry.value.text()) == entry.source_hash) try entry.value.setText(initial);
                entry.source_hash = source_hash;
            }
            return &entry.value;
        }
        const slot = try s.allocator.create(BoundEditor);
        errdefer s.allocator.destroy(slot);
        slot.* = .{ .value = try Editor.init(s.allocator, .{ .multiline = multi }), .source_hash = source_hash };
        errdefer slot.value.deinit();
        try slot.value.setText(initial);
        try s.editors.put(s.allocator, key, slot);
        return &slot.value;
    }
    pub fn ensureResetNonce(s: *SettingsState) Str {
        if (s.reset_attempt_nonce_len == 0) {
            s.reset_attempt_seq +%= 1;
            const now_ns: u64 = @truncate(@as(u96, @bitCast(std.Io.Clock.real.now(std.Io.Threaded.global_single_threaded.io()).toNanoseconds())));
            const h1 = std.hash.Wyhash.hash(now_ns, std.mem.asBytes(&s.reset_attempt_seq));
            const h2 = std.hash.Wyhash.hash(h1 ^ 0x9e3779b97f4a7c15, std.mem.asBytes(&@intFromPtr(s)));
            const written = std.fmt.bufPrint(&s.reset_attempt_nonce, "codex-reset-{x:0>16}{x:0>16}", .{ h1, h2 }) catch "codex-reset-nonce";
            s.reset_attempt_nonce_len = written.len;
        }
        return s.reset_attempt_nonce[0..s.reset_attempt_nonce_len];
    }
    pub fn clearResetAttempt(s: *SettingsState) void {
        s.reset_attempt_nonce_len = 0;
        s.reset_selected_card_len = 0;
        s.confirm_reset_open = false;
    }
    pub fn selectedResetCard(s: *const SettingsState) Str {
        return s.reset_selected_card[0..s.reset_selected_card_len];
    }
    pub fn setSelectedResetCard(s: *SettingsState, card_id: Str) void {
        const n = @min(card_id.len, s.reset_selected_card.len);
        @memcpy(s.reset_selected_card[0..n], card_id[0..n]);
        s.reset_selected_card_len = n;
    }
    pub fn reduceTransparency(s: *const SettingsState) bool {
        return s.system_reduce_transparency or s.data.system_reduce_transparency or (s.reduce_transparency_override orelse s.data.reduce_transparency);
    }
    pub fn language(s: *const SettingsState) Language {
        return .fromPreference(s.prefs.Language);
    }
    /// Resolve the same appearance for the base scene and modal. The host may
    /// call this before beginFrame to apply preference changes to the workbench.
    pub fn appearancePalette(s: *const SettingsState, system_dark: bool) ui.theme.Palette {
        const presets = @import("tabs_general.zig");
        const i = @import("controls.zig").selected(&presets.theme_names, s.prefs.Theme);
        const mode = fallback(s.prefs.Appearance, "system");
        const dark = if (equal(mode, "system")) system_dark else equal(mode, "dark");
        var colors = ui.theme.palette(presets.presets[i], dark);
        if (s.prefs.GlassTransparency) |v| colors.glass_level = percent(v);
        if (s.reduceTransparency() or s.prefs.ReduceTransparency or ui.theme.system_high_contrast) colors.glass_level = 0;
        if (s.prefs.WallpaperBlur) |v| colors.wallpaper_blur = percent(v);
        if (s.prefs.WallpaperTextClarity) |v| colors.wallpaper_clarity = percent(v);
        return colors;
    }
    fn percent(v: i32) f32 {
        return ui.scene.number(std.math.clamp(v, 0, 100)) / 100;
    }
    pub fn tr(s: *const SettingsState, key: app.i18n.Key) Str {
        return app.i18n.tr(s.language(), key);
    }
    pub fn local(s: *const SettingsState, en: Str, zh: Str) Str {
        return if (s.language() == .en) en else zh;
    }
    pub fn show(s: *SettingsState, tab: SettingsTab) void {
        if (!s.open) {
            s.rail_filter_open = false;
        }
        s.open = true;
        s.tab = tab;
        s.menu = null;
        s.font_picker_open = null;
        s.project_icon_pop_open = false;
    }
    pub fn showPalette(s: *SettingsState) !void {
        s.palette_scroll = .{};
        s.palette_row_count = 0;
        s.palette_exit_count = 0;
        s.palette_filter = 0;
        s.palette_filtered_at = -1;
        try s.resetOverlay(&s.palette, "palette.search");
    }
    pub fn showProjectPicker(s: *SettingsState) !void {
        s.clearWorkspaceDraft();
        s.picker_tab = 0;
        s.picker_focus_page = null;
        s.picker_dir_scroll = .{};
        s.picker_dir_index = -1;
        s.picker_dir_initialized = false;
        s.picker_dir_cache_len = 0;
        s.picker_dir_cache_valid = false;
        s.picker_dir_truncated = false;
        try s.resetOverlay(&s.picker, "picker.search");
    }
    pub fn backFromFolderPicker(s: *SettingsState) void {
        s.picker_tab = if (s.picker_tab == workspace_folder_tab) workspace_tab else 0;
        s.picker_dir_index = -1;
        s.picker_dir_scroll = .{};
    }
    pub fn dismissProjectPicker(s: *SettingsState) void {
        if (s.picker_tab == workspace_folder_tab) {
            s.backFromFolderPicker();
            s.picker.open = true;
        } else s.picker.open = false;
    }
    fn resetOverlay(s: *SettingsState, overlay: *OverlayState, name: Str) !void {
        try (try s.editor(id(name), "", false)).setText("");
        overlay.* = .{ .open = true };
    }
};
pub fn id(key: Str) u64 {
    return std.hash.Wyhash.hash(0x53657474696e6773, key);
}
pub fn keyed(base: u64, key: Str) u64 {
    return std.hash.Wyhash.hash(base, key);
}
pub fn equal(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}
pub fn fallback(value: Str, other: Str) Str {
    return if (value.len > 0) value else other;
}
pub const Frame = struct {
    s: *SettingsState,
    c: *w.UiContext,
    actions: std.ArrayList(SettingsAction) = .empty,
    pub fn get(c: *w.UiContext) *Frame {
        return @ptrCast(@alignCast(c.user_data.?));
    }
    pub fn emit(f: *Frame, action: SettingsAction) !void {
        try f.actions.append(f.c.temp(), action);
        f.c.requestFrame();
    }
    pub fn fmt(f: *Frame, comptime pattern: Str, args: anytype) !Str {
        return std.fmt.allocPrint(f.c.temp(), pattern, args);
    }
};
pub const paintDeliveryPopover = @import("tailnet_tab.zig").paintDeliveryPopover;
pub const paintSettingsModal = @import("settings_modal.zig").paintSettingsModal;
pub const sheetRect = @import("settings_modal.zig").sheetRect;
pub const settingsScrimColor = @import("settings_modal.zig").settingsScrimColor;
pub const dialogScrimColor = @import("overlays.zig").dialogScrimColor;
pub const paintCommandPalette = @import("overlays.zig").paintCommandPalette;
pub const paintProjectPicker = @import("overlays.zig").paintProjectPicker;

test {
    _ = release_notes;
    _ = @import("extensions_tab.zig");
    _ = @import("overlays.zig");
    _ = @import("sandbox_projects.zig");
    _ = @import("project_git.zig");
    _ = @import("settings_modal.zig");
    _ = @import("appearance_previews.zig");
    _ = model_studio;
    _ = model_picker;
    _ = fingerprint_modal;
}
