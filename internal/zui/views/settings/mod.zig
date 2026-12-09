//! Paint after the workbench. Consume returned intents before the next frame.
//! The host supplies borrowed snapshots and applies I/O actions on its worker.
const std = @import("std");
const ui = @import("ui");
const app = @import("app");
const core = @import("core");
const icons = @import("rich").icons;
const w = ui.widgets;
pub const protocol = app.protocol;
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
pub const ModelChoice = struct { provider: Str, model: Str, effort: Str = "" };
pub const RuntimeDefault = struct {
    runtime: Str,
    model: Str,
    effort: Str,
    /// The explicit “Set as default agent” button also selects this runtime for new sessions.
    make_default: bool = false,
};
pub const PaletteTarget = union(enum) { command: Str, thread: Str, tab: SettingsTab, theme: Theme };
pub const Terminal = struct {
    font: Str = "",
    size: u8 = 13,
    cursor: Str = "program",
    theme: Str = "system",
    cli_mode: bool = false,
    background_transparency: ?u8 = null,

    /// Apply this intent to the owning preferences arena, keeping unrelated terminal members.
    pub fn apply(v: Terminal, prefs: *app.prefs.Prefs, a: std.mem.Allocator) !void {
        try prefs.setTerminalStyle(a, .{ .font = v.font, .size = v.size, .cursor = v.cursor, .theme = v.theme });
        if (v.background_transparency) |percent| {
            const obj = &prefs.TerminalAppearance.?.object;
            const member = try obj.getOrPut(a, "BackgroundTransparency");
            if (!member.found_existing or member.value_ptr.* != .object) member.value_ptr.* = .{ .object = .empty };
            try member.value_ptr.object.put(a, "Set", .{ .bool = true });
            try member.value_ptr.object.put(a, "Value", .{ .integer = percent });
        }
        prefs.CLIMode = v.cli_mode;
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

pub const SettingsAction = union(enum) {
    close_settings,
    select_tab: SettingsTab,
    set_theme_preset: Theme,
    set_dark_mode: bool,
    set_appearance: app.prefs.AppearanceMode,
    set_glass_transparency: u8,
    set_wallpaper: Str,
    choose_wallpaper_file,
    set_wallpaper_fit: Str,
    set_wallpaper_blur: u8,
    set_wallpaper_clarity: u8,
    set_language: Language,
    set_reduce_motion: bool,
    set_chat_font_size: u8,
    set_ui_font: Str,
    set_code_font: Str,
    set_diff_split: bool,
    set_title_generator: protocol.TitleGeneratorConfig,
    set_notifications: NotificationConfig,
    test_notification,
    refresh_runtimes,
    open_releases,
    check_updates,
    runtime_login: Str,
    runtime_logout: Str,
    runtime_install: Str,
    runtime_set_default: RuntimeDefault,
    storage_maintain,
    restart_backend_daemon,
    refresh_usage,
    reset_codex_quota,
    project_import,
    project_create,
    project_clone,
    project_pin: Toggle,
    project_archive: Toggle,
    project_remove: Str,
    extension_reload,
    extension_search_market: Str,
    extension_probe: Str,
    extension_test_hook: Str,
    automation_set_enabled: Toggle,
    relay_pair_start,
    relay_invite_create,
    relay_peer_revoke: Str,
    refresh_cli_terminal,
    save_cli_terminal: protocol.CliTerminal,
    set_terminal: Terminal,
    provider_test_connection: protocol.ProviderConfig,
    provider_fetch_models: protocol.ProviderConfig,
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
};
pub const MarketItem = struct { name: Str, description: Str = "" };
pub const SettingsData = struct {
    // Projects are in most-recent-first order. Pinned entries retain that order.
    projects: []const protocol.Project = &.{},
    threads: []const protocol.Thread = &.{},
    runtimes: []const protocol.RuntimeInfo = &.{},
    settings: protocol.Settings = .{},
    storage: ?protocol.StorageStats = null,
    daemon: ?protocol.ConnectInfo = null,
    daemon_pid: ?u32 = null,
    snapshot_active_runs: usize = 0,
    restarting: bool = false,
    usage: [3]?UsageSummary = @splat(null),
    usage_stats: ?protocol.UsageStats = null,
    notifications: NotificationConfig = .{},
    quotas: []const protocol.ProviderQuotaInfo = &.{},
    extensions: protocol.ExtensionsState = .{},
    market: []const MarketItem = &.{},
    rules: []const Rule = &.{},
    relay: ?protocol.RelayStatus = null,
    terminal: Terminal = .{},
    cli_capabilities: protocol.CliTerminalCapabilities = .{},
    sandbox_backends: []const protocol.SandboxBackendOption = &.{},
    selected_model: ModelChoice = .{ .provider = "", .model = "" },
    favorites: []const ModelChoice = &.{},
    commands: []const Command = &.{},
    ui_fonts: []const Str = &.{ "", "Segoe UI", "Inter" },
    code_fonts: []const Str = &.{ "", "Cascadia Mono", "Consolas" },
    provider_status: Str = "",
    sandbox_status: Str = "",
    /// Refresh borrowed store projections after a store update and before painting.
    pub fn fromStore(store: *const app.AppStore) SettingsData {
        const snap = if (store.snapshot) |parsed| parsed.value else protocol.Snapshot{};
        var result = SettingsData{
            .projects = snap.Projects orelse &.{},
            .threads = snap.Threads orelse &.{},
            .settings = if (store.settings) |v| v.value.settings else .{},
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
pub const OverlayState = struct { open: bool = false, selected: usize = 0, first: usize = 0 };
pub const Editor = core.editor_core.EditorCore;
const BoundEditor = struct { value: Editor, source_hash: u64 };
pub const SettingsState = struct {
    allocator: std.mem.Allocator,
    open: bool = false,
    tab: SettingsTab = .appearance,
    prefs: app.prefs.Prefs = .{},
    data: SettingsData = .{},
    palette: OverlayState = .{},
    picker: OverlayState = .{},
    rail_filter_open: bool = false,
    rail_scroll: Scroll = .{},
    pages: [14]Scroll = @splat(.{}),
    provider_scroll: Scroll = .{},
    model_scroll: Scroll = .{},
    capability_filter: usize = 0,
    provider_config_open: bool = true,
    provider: ?u64 = null,
    pending_host: ?u64 = null,
    pending_shell: ?u64 = null,
    terminal_appearance_open: bool = false,
    terminal_preview_transparency: ?u8 = null,
    new_provider: ?u32 = null,
    next_provider_number: u32 = 1,
    extension_tab: usize = 0,
    runtime_index: usize = 0,
    menu: ?u64 = null,
    confirm_restart: bool = false,
    confirm_delete: ?u64 = null,
    sandbox_mode: ?u64 = null,
    sandbox_network: ?bool = null,
    editors: std.AutoHashMapUnmanaged(u64, BoundEditor) = .empty,

    pub fn init(allocator: std.mem.Allocator) SettingsState {
        return .{ .allocator = allocator };
    }
    pub fn deinit(s: *SettingsState) void {
        var it = s.editors.valueIterator();
        while (it.next()) |entry| entry.value.deinit();
        s.editors.deinit(s.allocator);
    }
    pub fn editor(s: *SettingsState, key: u64, initial: Str, multi: bool) !*Editor {
        const source_hash = id(initial);
        if (s.editors.getPtr(key)) |entry| {
            // Accept an asynchronous refresh when the user has no pending edit.
            if (entry.source_hash != source_hash) {
                if (id(entry.value.text()) == entry.source_hash) try entry.value.setText(initial);
                entry.source_hash = source_hash;
            }
            return &entry.value;
        }
        var e = try Editor.init(s.allocator, .{ .multiline = multi });
        errdefer e.deinit();
        try e.setText(initial);
        try s.editors.put(s.allocator, key, .{ .value = e, .source_hash = source_hash });
        return &s.editors.getPtr(key).?.value;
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
        if (!s.open) s.rail_filter_open = false;
        s.open = true;
        s.tab = tab;
        s.menu = null;
    }
    pub fn showPalette(s: *SettingsState) !void {
        try s.resetOverlay(&s.palette, "palette.search");
    }
    pub fn showProjectPicker(s: *SettingsState) !void {
        try s.resetOverlay(&s.picker, "picker.search");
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
pub const paintSettingsModal = @import("settings_modal.zig").paintSettingsModal;
pub const paintCommandPalette = @import("overlays.zig").paintCommandPalette;
pub const paintProjectPicker = @import("overlays.zig").paintProjectPicker;
test {
    _ = @import("settings_tests.zig");
}
