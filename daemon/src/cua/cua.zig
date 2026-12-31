//! Computer Use Agent (CUA) Subsystem:
//! - `@embedFile assets.cua_schemas_json` for `computer.list_tools` (optional name filtering)
//! - Cross-platform standalone `cua-driver` binary discovery (override -> env -> install paths -> fresh PATH)
//! - Live `--version`, `status` (daemon running + PID), and macOS `permissions status --json` probing
//! - GitHub release version & asset HEAD checking with 10-minute in-memory cache
//! - Async install / update / cancel job manager streaming logs
//! - `settings.json` `computer_use` config extraction & persistence
const std = @import("std");
const builtin = @import("builtin");
const assets = @import("assets");
const shared = @import("shared");
const http = @import("../net/http.zig");
const discover = @import("../runtime/discover.zig");
const version = @import("../runtime/version.zig");
const command_process = @import("../runtime/command_process.zig");
const Allocator = std.mem.Allocator;

const is_windows = builtin.os.tag == .windows;
const is_macos = builtin.os.tag == .macos;

pub const mac_app_bundle_path = "/Applications/CuaDriver.app";
pub const mac_app_binary_path = "/Applications/CuaDriver.app/Contents/MacOS/cua-driver";
const driver_env_override = "KEPHAL_CUA_DRIVER";

const cua_published_version_url = "https://raw.githubusercontent.com/trycua/cua/main/.github/release-state/cua-driver-rs-published-version";
const cua_release_base_url = "https://github.com/trycua/cua/releases/download";
const cua_unix_install_url = "https://raw.githubusercontent.com/trycua/cua/main/libs/cua-driver/scripts/install.sh";
const cua_win_install_url = "https://raw.githubusercontent.com/trycua/cua/main/libs/cua-driver/scripts/install.ps1";
const max_installer_script_bytes: usize = 1024 * 1024;

const update_cache_ttl_ms: i64 = 10 * 60 * 1000;

pub const ComputerUseConfig = struct {
    enabled: bool = false,
    driver_path: []const u8 = "",
    disable_auto_check: bool = false,
};

pub const PermissionState = struct {
    platform: []const u8 = "",
    required: bool = false,
    status: []const u8 = "not_required",
    accessibility: []const u8 = "not_required",
    screen_recording: []const u8 = "not_required",
    screen_recording_capturable: []const u8 = "not_required",
    stale_screen_recording_grant: bool = false,
    attribution: []const u8 = "",
    can_grant: bool = false,
    guidance: []const u8 = "",
};

pub const DriverStatus = struct {
    installed: bool = false,
    binary_path: []const u8 = "",
    app_bundle_path: []const u8 = "",
    version: []const u8 = "",
    daemon_running: bool = false,
    daemon_pid: i64 = 0,
    permission_state: PermissionState = .{},
    err_msg: []const u8 = "",
};

pub const UpdateInfo = struct {
    current_version: []const u8 = "",
    latest_version: []const u8 = "",
    update_available: bool = false,
    asset_name: []const u8 = "",
    asset_url: []const u8 = "",
    err_msg: []const u8 = "",
};

// ── Static Update Cache & Install Job State (zero test-allocator leaks) ──────

const FixedStr = struct {
    buf: [512]u8 = @splat(0),
    len: usize = 0,

    fn slice(self: *const FixedStr) []const u8 {
        return self.buf[0..self.len];
    }

    fn set(self: *FixedStr, s: []const u8) void {
        var out_len: usize = 0;
        var i: usize = 0;
        while (i < s.len and out_len < self.buf.len) {
            const c = s[i];
            if (c < 0x80) {
                self.buf[out_len] = c;
                out_len += 1;
                i += 1;
                continue;
            }
            const seq_len = std.unicode.utf8ByteSequenceLength(c) catch 0;
            if (seq_len >= 2 and i + seq_len <= s.len) {
                if (std.unicode.utf8Decode(s[i .. i + seq_len])) |_| {
                    if (out_len + seq_len > self.buf.len) break;
                    @memcpy(self.buf[out_len .. out_len + seq_len], s[i .. i + seq_len]);
                    out_len += seq_len;
                    i += seq_len;
                    continue;
                } else |_| {}
            }
            // Replace invalid UTF-8 bytes (e.g. non-UTF-8 OEM/GBK console output) with U+FFFD.
            if (out_len + 3 > self.buf.len) break;
            @memcpy(self.buf[out_len .. out_len + 3], "\xef\xbf\xbd");
            out_len += 3;
            i += 1;
        }
        self.len = out_len;
    }

    fn clear(self: *FixedStr) void {
        self.len = 0;
    }
};

const UpdateCache = struct {
    latest: FixedStr = .{},
    asset_name: FixedStr = .{},
    asset_url: FixedStr = .{},
    err_msg: FixedStr = .{},
    fetched_ms: i64 = 0,
    valid: bool = false,
};

const max_log_lines: usize = 128;

const InstallState = struct {
    seq: u64 = 0,
    id: FixedStr = .{},
    action: FixedStr = .{},
    status: FixedStr = .{},
    target_version: FixedStr = .{},
    err_msg: FixedStr = .{},
    logs: [max_log_lines]FixedStr = @splat(.{}),
    log_count: usize = 0,
    log_start: usize = 0,
    partial: [2]FixedStr = @splat(.{}),
    carriage_return: [2]bool = @splat(false),
    cancel_requested: bool = false,
    activating: bool = false,

    fn statusSlice(self: *const InstallState) []const u8 {
        const s = self.status.slice();
        return if (s.len > 0) s else "idle";
    }

    fn pushLog(self: *InstallState, raw: []const u8) void {
        const line = std.mem.trimEnd(u8, raw, " \t\r\n");
        if (std.mem.trim(u8, line, " \t").len == 0) return;
        self.logs[(self.log_start + self.log_count) % max_log_lines].set(line);
        if (self.log_count < max_log_lines) self.log_count += 1 else self.log_start = (self.log_start + 1) % max_log_lines;
    }

    fn flushPending(self: *InstallState) void {
        for (&self.partial) |*line| {
            self.pushLog(line.slice());
            line.clear();
        }
        self.carriage_return = @splat(false);
    }

    fn lastDiagnosticLine(self: *const InstallState) []const u8 {
        const limit = @min(self.log_count, 16);
        var fallback: []const u8 = "";
        var offset: usize = 0;
        while (offset < limit) : (offset += 1) {
            const idx = self.log_count - 1 - offset;
            const line = std.mem.trim(u8, self.logs[(self.log_start + idx) % max_log_lines].slice(), " \t");
            if (line.len == 0 or isProgressLogLine(line) or isPreambleLogLine(line)) continue;
            if (fallback.len == 0) fallback = line;
            if (looksLikeErrorLogLine(line)) return line;
        }
        return fallback;
    }

    fn append(self: *InstallState, stream: usize, bytes: []const u8) void {
        const line = &self.partial[stream];
        for (bytes) |byte| {
            // curl rewrites the same progress bar with CR. Show the pending
            // line between writes without evicting real diagnostics. Treat
            // CRLF as one newline even when split across pipe reads.
            if (byte == '\r') {
                self.carriage_return[stream] = true;
                continue;
            }
            if (self.carriage_return[stream] and byte != '\n') line.clear();
            self.carriage_return[stream] = false;
            if (byte == '\n') {
                self.pushLog(line.slice());
                line.clear();
            } else if (line.len < line.buf.len and (byte >= 32 or byte == '\t')) {
                // Retain raw bytes across pipe reads, including split UTF-8.
                line.buf[line.len] = byte;
                line.len += 1;
            }
        }
    }
};

var update_mu: std.Io.Mutex = .init;
var update_cache: UpdateCache = .{};

var install_mu: std.Io.Mutex = .init;
var install_state: InstallState = .{};
var install_cancel: std.atomic.Value(bool) = .init(false);

pub const NotifyFn = *const fn (ctx: *anyopaque) void;
var notify_cv: std.Io.Condition = .init;
var notify_ctx: ?*anyopaque = null;
var notify_fn: ?NotifyFn = null;
var notify_in_flight: usize = 0;

pub fn setNotify(ctx: *anyopaque, cb: NotifyFn) void {
    const io = std.Io.Threaded.global_single_threaded.io();
    install_mu.lockUncancelable(io);
    defer install_mu.unlock(io);
    notify_ctx = ctx;
    notify_fn = cb;
}

pub fn clearNotify(ctx: *anyopaque) void {
    const io = std.Io.Threaded.global_single_threaded.io();
    install_mu.lockUncancelable(io);
    defer install_mu.unlock(io);
    if (notify_ctx == ctx) {
        notify_ctx = null;
        notify_fn = null;
    }
    while (notify_in_flight > 0) {
        notify_cv.waitUncancelable(io, &install_mu);
    }
}

pub fn invalidateUpdateCache() void {
    const io = std.Io.Threaded.global_single_threaded.io();
    update_mu.lockUncancelable(io);
    defer update_mu.unlock(io);
    update_cache = .{};
}

// ── Tool Catalog & Workflow Guidance ─────────────────────────────────────────

/// Host workflow guidance returned by `computer.list_tools` (aligned with Cindy's computer MCP).
pub const workflow_guidance =
    "Start with status (and check_permissions on macOS). Reuse these schemas; CLI flags are not MCP arguments. " ++
    "Find open windows with list_windows using query, process_name, workspace_root, pid, or on_screen_only; reuse known pid/window_id instead of guessing app names and read identity.hints. " ++
    "To find or launch an app, use list_apps (optionally with query or running_only) and launch_app: on Windows prefer aumid for UWP/packaged apps or launch_path/path for desktop apps; on macOS prefer bundle_id; name is a portable fallback. " ++
    "Inspect one exact window with get_window_state (include_screenshot:false for fast text/AX reads, since:\"latest\" for incremental diffs, timeout_ms if a large tree truncates), then act with observe:{} to return the next usable snapshot in the same call (observe:{include_screenshot:true} for visual evidence), or postcondition for an explicit assertion. " ++
    "Keep query/max_elements/max_depth stable; narrow with query and broaden only if needed. On macOS window input is strictly background by default. Foreground input, bring_to_front, desktop clicks/drags and replay require a fresh one-time user approval. Never escalate a failed background action automatically. Stop on FOREGROUND_NOT_APPROVED, FOREGROUND_BUSY or USER_INPUT_ACTIVE. " ++
    "Window actions require pid; include window_id whenever known, always for coordinates within the window. Use invoke_menu for native application menus and set_window_frame to move/resize windows without moving the real pointer. " ++
    "Menu-bar/status items outside windows require get_desktop_state followed by an explicit desktop target and its capture_id for click/drag; foreground control requires user authorization. Never retry a refused window action automatically as desktop input. " ++
    "Prefer the latest element_token (<data.snapshot_id>:<row>) or snapshot_id plus element_index. Re-observe on STALE_SNAPSHOT. A delivered/unverifiable action is not proof of success: assess the observation before continuing. " ++
    "This MCP manages a persistent driver session automatically; the native cua-driver CLI/MCP, osascript keystrokes, cliclick, CGEvent, SendKeys/SendInput scripts and clipboard paste are not alternatives — if an input is refused (background_unavailable, type_text_incomplete, HOTKEY_BLOCKED, SECURE_FIELD), report it and stop. " ++
    "Text in Electron, browser or other web-content fields: prefer set_value on the field's element_token (or type_text with x/y when the web control ignores value writes). " ++
    "iOS Simulator and Device Hub windows do not receive synthetic input: drive them with xcrun simctl or AXe instead. " ++
    "Foreground input is refused while the person is using this computer (USER_INPUT_ACTIVE). Keep working without their pointer: background delivery, window-local coordinates, double_click, invoke_menu, set_value, set_window_frame, or files and CLI tools; wait or ask them only when none of these can do it. " ++
    "Never replay input after cancellation or uncertain delivery. Record/replay only when explicitly requested.";

/// Missing tools are not callable.
pub fn toolReadOnly(a: Allocator, name: []const u8) !?bool {
    const Entry = struct { name: []const u8, readOnly: bool = false };
    const catalog = try std.json.parseFromSlice([]const Entry, a, assets.cua_schemas_json, .{ .ignore_unknown_fields = true });
    defer catalog.deinit();
    for (catalog.value) |entry| {
        if (std.mem.eql(u8, name, entry.name)) return entry.readOnly;
    }
    return null;
}

/// Compact summary array for unfiltered `computer.list_tools` (~5 KB instead of ~49 KB):
/// each entry carries `name`, `description`, `readOnly`, and optional `required` field names.
pub fn listToolsSummaryJsonAlloc(a: Allocator) ![]u8 {
    const parsed = try std.json.parseFromSlice(std.json.Value, a, assets.cua_schemas_json, .{});
    defer parsed.deinit();
    if (parsed.value != .array) return a.dupe(u8, "[]");

    var rb: shared.json_raw.RawBuilder = .{};
    errdefer rb.deinit(a);
    try rb.beginArray(a);
    var first_item = true;
    for (parsed.value.array.items) |item| {
        if (item != .object) continue;
        const obj = item.object;
        const name = if (obj.get("name")) |nv| (if (nv == .string) nv.string else "") else "";
        if (name.len == 0) continue;
        const desc = if (obj.get("description")) |dv| (if (dv == .string) dv.string else "") else "";
        const read_only = if (obj.get("readOnly")) |rv| (rv == .bool and rv.bool) else false;

        if (!first_item) try rb.appendByte(a, ',') else first_item = false;
        var f = true;
        try rb.beginObject(a);
        try rb.fieldString(a, &f, "name", name);
        try rb.fieldString(a, &f, "description", desc);
        try rb.fieldBool(a, &f, "readOnly", read_only);
        if (obj.get("inputSchema")) |sv| if (sv == .object) {
            if (sv.object.get("required")) |req_v| if (req_v == .array and req_v.array.items.len > 0) {
                const req_json = try std.json.Stringify.valueAlloc(a, req_v, .{});
                defer a.free(req_json);
                try rb.fieldRaw(a, &f, "required", req_json);
            };
        };
        try rb.endObject(a);
    }
    try rb.endArray(a);
    return rb.buf.toOwnedSlice(a);
}

/// Progressive-disclosure `computer.list_tools`: returns either full catalog or filtered schemas.
pub fn listToolsJsonAlloc(a: Allocator, filter_names: []const []const u8) ![]u8 {
    if (filter_names.len == 0) return a.dupe(u8, assets.cua_schemas_json);

    const parsed = try std.json.parseFromSlice(std.json.Value, a, assets.cua_schemas_json, .{});
    defer parsed.deinit();
    if (parsed.value != .array) return a.dupe(u8, "[]");

    var rb: shared.json_raw.RawBuilder = .{};
    errdefer rb.deinit(a);
    try rb.beginArray(a);
    var first = true;
    for (parsed.value.array.items) |item| {
        if (item != .object) continue;
        const name = if (item.object.get("name")) |nv| (if (nv == .string) nv.string else "") else "";
        var matched = false;
        for (filter_names) |want| {
            if (std.mem.eql(u8, want, name)) {
                matched = true;
                break;
            }
        }
        if (!matched) continue;
        const enc = try std.json.Stringify.valueAlloc(a, item, .{});
        defer a.free(enc);
        try rb.appendArrayRawItem(a, &first, enc);
    }
    try rb.endArray(a);
    return rb.buf.toOwnedSlice(a);
}

/// Build the full `computer.list_tools` response envelope with `ok`, `enabled`, `tools`,
/// and `workflow` guidance. Unfiltered calls without `full=true` emit compact tool summaries
/// (~5 KB instead of ~49 KB) with a hint to request specific schemas via `names`.
pub fn listToolsResponseJsonAlloc(a: Allocator, filter_names: []const []const u8, full: bool, enabled: bool) ![]u8 {
    const compact = filter_names.len == 0 and !full;
    const raw_arr = if (compact)
        try listToolsSummaryJsonAlloc(a)
    else
        try listToolsJsonAlloc(a, filter_names);
    defer a.free(raw_arr);

    var rb: shared.json_raw.RawBuilder = .{};
    errdefer rb.deinit(a);
    var f = true;
    try rb.beginObject(a);
    try rb.fieldBool(a, &f, "ok", true);
    try rb.fieldBool(a, &f, "enabled", enabled);
    try rb.fieldRaw(a, &f, "tools", raw_arr);
    try rb.fieldString(a, &f, "workflow", workflow_guidance);
    if (compact) {
        try rb.fieldString(a, &f, "hint", "Compact tool index returned to save context. Pass names:[...] to list_tools to fetch full parameter inputSchemas for only the tools you need (e.g. [\"list_windows\",\"get_window_state\",\"click\",\"set_value\"]).");
    }
    try rb.endObject(a);
    return rb.buf.toOwnedSlice(a);
}

// ── Settings JSON Extraction & Merge ─────────────────────────────────────────

pub fn extractConfigAlloc(a: Allocator, settings_wrapper_json: []const u8) !struct {
    cfg: ComputerUseConfig,
    driver_path_owned: []u8,

    pub fn deinit(self: @This(), alloc: Allocator) void {
        alloc.free(self.driver_path_owned);
    }
} {
    var cfg = ComputerUseConfig{};
    var owned_path = try a.dupe(u8, "");
    errdefer a.free(owned_path);

    const trimmed = std.mem.trim(u8, settings_wrapper_json, " \t\r\n");
    if (trimmed.len == 0 or trimmed[0] != '{') {
        return .{ .cfg = cfg, .driver_path_owned = owned_path };
    }
    const parsed = std.json.parseFromSlice(std.json.Value, a, trimmed, .{}) catch {
        return .{ .cfg = cfg, .driver_path_owned = owned_path };
    };
    defer parsed.deinit();
    if (parsed.value != .object) return .{ .cfg = cfg, .driver_path_owned = owned_path };

    const settings_obj = blk: {
        if (parsed.value.object.get("settings")) |inner| {
            if (inner == .object) break :blk inner.object;
        }
        break :blk parsed.value.object;
    };
    const cua_val = settings_obj.get("computer_use") orelse return .{ .cfg = cfg, .driver_path_owned = owned_path };
    if (cua_val != .object) return .{ .cfg = cfg, .driver_path_owned = owned_path };
    const co = cua_val.object;
    if (co.get("enabled")) |v| if (v == .bool) {
        cfg.enabled = v.bool;
    };
    if (co.get("disable_auto_check")) |v| if (v == .bool) {
        cfg.disable_auto_check = v.bool;
    };
    if (co.get("driver_path")) |v| if (v == .string) {
        const dp = std.mem.trim(u8, v.string, " \t\r\n");
        a.free(owned_path);
        owned_path = try a.dupe(u8, dp);
        cfg.driver_path = owned_path;
    };
    return .{ .cfg = cfg, .driver_path_owned = owned_path };
}

pub fn configToJsonAlloc(a: Allocator, cfg: ComputerUseConfig) ![]u8 {
    var rb: shared.json_raw.RawBuilder = .{};
    errdefer rb.deinit(a);
    var f = true;
    try rb.beginObject(a);
    try rb.fieldBool(a, &f, "enabled", cfg.enabled);
    if (cfg.driver_path.len > 0) try rb.fieldString(a, &f, "driver_path", cfg.driver_path);
    try rb.fieldBool(a, &f, "disable_auto_check", cfg.disable_auto_check);
    try rb.endObject(a);
    return rb.buf.toOwnedSlice(a);
}

// ── Binary Resolution ────────────────────────────────────────────────────────

fn platformTag() []const u8 {
    return switch (builtin.os.tag) {
        .macos => "darwin",
        .windows => "windows",
        .linux => "linux",
        else => "unknown",
    };
}

fn isFileRegular(path: []const u8) bool {
    if (path.len == 0) return false;
    const io = std.Io.Threaded.global_single_threaded.io();
    const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    if (st.kind != .file) return false;
    if (!is_windows) {
        std.Io.Dir.cwd().access(io, path, .{ .execute = true }) catch return false;
    }
    return true;
}

fn isDirExists(path: []const u8) bool {
    if (path.len == 0) return false;
    const io = std.Io.Threaded.global_single_threaded.io();
    var d = std.Io.Dir.cwd().openDir(io, path, .{}) catch return false;
    d.close(io);
    return true;
}

fn expandHomeAlloc(a: Allocator, raw: []const u8, home: ?[]const u8) ![]u8 {
    const t = std.mem.trim(u8, raw, " \t\r\n");
    if (home) |h| {
        if (h.len > 0) {
            if (std.mem.eql(u8, t, "~")) return a.dupe(u8, h);
            if (std.mem.startsWith(u8, t, "~/") or std.mem.startsWith(u8, t, "~\\")) {
                return std.fs.path.join(a, &.{ h, t[2..] });
            }
        }
    }
    return a.dupe(u8, t);
}

pub const ResolvedBinary = struct {
    binary_path: ?[]u8 = null,
    app_bundle_path: ?[]u8 = null,

    pub fn deinit(self: ResolvedBinary, a: Allocator) void {
        if (self.binary_path) |p| a.free(p);
        if (self.app_bundle_path) |p| a.free(p);
    }
};

pub fn resolveDriverWithEnvAlloc(a: Allocator, override: []const u8, env: *const discover.Env) !ResolvedBinary {
    var res = ResolvedBinary{};
    errdefer res.deinit(a);

    if (is_macos and isDirExists(mac_app_bundle_path)) {
        res.app_bundle_path = try a.dupe(u8, mac_app_bundle_path);
    }

    const home = if (is_windows) (env.get("USERPROFILE") orelse env.get("HOME")) else env.get("HOME");

    var candidates: std.ArrayList([]u8) = .empty;
    defer {
        for (candidates.items) |c| a.free(c);
        candidates.deinit(a);
    }

    const trim_ov = std.mem.trim(u8, override, " \t\r\n");
    if (trim_ov.len > 0) {
        try candidates.append(a, try expandHomeAlloc(a, trim_ov, home));
    }
    if (env.get(driver_env_override)) |ev| {
        const tev = std.mem.trim(u8, ev, " \t\r\n");
        if (tev.len > 0) try candidates.append(a, try expandHomeAlloc(a, tev, home));
    }

    if (is_windows) {
        if (env.get("LOCALAPPDATA")) |local| {
            const tl = std.mem.trim(u8, local, " \t\r\n");
            if (tl.len > 0) {
                try candidates.append(a, try std.fs.path.join(a, &.{ tl, "Programs", "Cua", "cua-driver", "bin", "cua-driver.exe" }));
                try candidates.append(a, try std.fs.path.join(a, &.{ tl, "Programs", "trycua", "cua-driver-rs", "bin", "cua-driver.exe" }));
                try candidates.append(a, try std.fs.path.join(a, &.{ tl, "cua-driver", "cua-driver.exe" }));
            }
        }
        if (home) |h| {
            try candidates.append(a, try std.fs.path.join(a, &.{ h, ".local", "bin", "cua-driver.exe" }));
            try candidates.append(a, try std.fs.path.join(a, &.{ h, ".cua-driver", "bin", "cua-driver.exe" }));
            try candidates.append(a, try std.fs.path.join(a, &.{ h, ".cargo", "bin", "cua-driver.exe" }));
        }
    } else if (is_macos) {
        if (home) |h| {
            try candidates.append(a, try std.fs.path.join(a, &.{ h, ".local", "bin", "cua-driver" }));
        }
        try candidates.append(a, try a.dupe(u8, "/opt/homebrew/bin/cua-driver"));
        try candidates.append(a, try a.dupe(u8, "/usr/local/bin/cua-driver"));
        try candidates.append(a, try a.dupe(u8, mac_app_binary_path));
    } else {
        if (home) |h| {
            try candidates.append(a, try std.fs.path.join(a, &.{ h, ".local", "bin", "cua-driver" }));
        }
        try candidates.append(a, try a.dupe(u8, "/usr/local/bin/cua-driver"));
        try candidates.append(a, try a.dupe(u8, "/usr/bin/cua-driver"));
    }

    for (candidates.items) |cand| {
        if (isFileRegular(cand)) {
            res.binary_path = try a.dupe(u8, cand);
            return res;
        }
    }

    // Fallback: search PATH + Windows live registry PATH.
    const dirs = try discover.searchDirsAlloc(a, env);
    defer {
        for (dirs) |d| a.free(d);
        a.free(dirs);
    }
    if (try discover.resolveInDirsAlloc(a, "cua-driver", dirs, env.get("PATHEXT"))) |found| {
        res.binary_path = found;
    }
    return res;
}

pub fn resolveDriverBinaryAlloc(a: Allocator, override: []const u8) !?[]u8 {
    var env = try discover.Env.initProcess(a);
    defer env.deinit();
    var res = try resolveDriverWithEnvAlloc(a, override, &env);
    const bin = res.binary_path;
    res.binary_path = null;
    res.deinit(a);
    return bin;
}

// ── Subprocess Probing (--version, status, macOS permissions) ────────────────

fn runShortCmdAlloc(a: Allocator, env_map: *const std.process.Environ.Map, timeout_ms: i64, argv: []const []const u8, cancel: command_process.Cancel) !struct { ok: bool, out: []u8 } {
    const run = command_process.run(a, .{
        .argv = argv,
        .environ_map = env_map,
        .timeout_ms = timeout_ms,
        .cancel = cancel,
    }, null) catch |err| {
        if (err == error.Canceled) return err;
        return .{ .ok = false, .out = try a.dupe(u8, @errorName(err)) };
    };
    defer a.free(run.stdout);
    defer a.free(run.stderr);

    const code: u32 = switch (run.term) {
        .exited => |c| c,
        else => 255,
    };
    const stdout_t = std.mem.trim(u8, run.stdout, " \t\r\n");
    const stderr_t = std.mem.trim(u8, run.stderr, " \t\r\n");
    const combined = if (stdout_t.len > 0) stdout_t else stderr_t;
    return .{ .ok = code == 0, .out = try a.dupe(u8, combined) };
}

pub fn parseDriverVersion(raw: []const u8) []const u8 {
    const sv = version.extractSemver(raw);
    if (sv.len > 0) return sv;
    const t = std.mem.trim(u8, raw, " \t\r\n");
    if (std.mem.indexOfScalar(u8, t, '\n')) |nl| return std.mem.trim(u8, t[0..nl], " \t\r");
    return t;
}

pub fn parseDaemonStatusText(raw: []const u8) struct { running: bool, pid: i64 } {
    // Match case-insensitive `pid: <digits>`
    var i: usize = 0;
    while (i + 3 < raw.len) : (i += 1) {
        const at_word_start = (i == 0) or !std.ascii.isAlphanumeric(raw[i - 1]);
        if (at_word_start and std.ascii.eqlIgnoreCase(raw[i .. i + 3], "pid")) {
            var j = i + 3;
            while (j < raw.len and (raw[j] == ' ' or raw[j] == '\t')) j += 1;
            if (j < raw.len and raw[j] == ':') {
                j += 1;
                while (j < raw.len and (raw[j] == ' ' or raw[j] == '\t')) j += 1;
                const dstart = j;
                while (j < raw.len and std.ascii.isDigit(raw[j])) j += 1;
                if (j > dstart) {
                    if (std.fmt.parseInt(i64, raw[dstart..j], 10)) |pid| {
                        if (pid > 0) return .{ .running = true, .pid = pid };
                    } else |_| {}
                }
            }
        }
    }
    const has_running = std.ascii.findIgnoreCase(raw, "running") != null;
    const has_not_running = std.ascii.findIgnoreCase(raw, "not running") != null;
    const has_stopped = std.ascii.findIgnoreCase(raw, "stopped") != null;
    if (has_running and !has_not_running and !has_stopped) {
        return .{ .running = true, .pid = 0 };
    }
    return .{ .running = false, .pid = 0 };
}

fn defaultPermissionState() PermissionState {
    if (!is_macos) {
        return .{
            .platform = platformTag(),
            .required = false,
            .status = "not_required",
            .accessibility = "not_required",
            .screen_recording = "not_required",
            .screen_recording_capturable = "not_required",
            .can_grant = false,
        };
    }
    return .{
        .platform = "darwin",
        .required = true,
        .status = "unknown",
        .accessibility = "unknown",
        .screen_recording = "unknown",
        .screen_recording_capturable = "unknown",
        .can_grant = true,
    };
}

fn readJsonBool(obj: std.json.ObjectMap, key: []const u8) ?bool {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .bool => v.bool,
        .string => |s| blk: {
            const t = std.mem.trim(u8, s, " \t\r\n");
            if (std.ascii.eqlIgnoreCase(t, "true") or std.ascii.eqlIgnoreCase(t, "granted") or std.ascii.eqlIgnoreCase(t, "yes") or std.mem.eql(u8, t, "1")) break :blk true;
            if (std.ascii.eqlIgnoreCase(t, "false") or std.ascii.eqlIgnoreCase(t, "denied") or std.ascii.eqlIgnoreCase(t, "missing") or std.ascii.eqlIgnoreCase(t, "no") or std.mem.eql(u8, t, "0")) break :blk false;
            break :blk null;
        },
        else => null,
    };
}

fn interpretMacPermissions(a: Allocator, raw: []const u8) PermissionState {
    var st = defaultPermissionState();
    const start = std.mem.indexOfScalar(u8, raw, '{') orelse return st;
    const parsed = std.json.parseFromSlice(std.json.Value, a, raw[start..], .{}) catch return st;
    if (parsed.value != .object) return st;
    const obj = parsed.value.object;

    const ax = readJsonBool(obj, "accessibility");
    const sr = readJsonBool(obj, "screen_recording");
    const srcap = readJsonBool(obj, "screen_recording_capturable");

    if (obj.get("source")) |sv| if (sv == .object) {
        if (sv.object.get("attribution")) |av| if (av == .string) {
            st.attribution = a.dupe(u8, std.mem.trim(u8, av.string, " \t\r\n")) catch "";
        };
    };

    if (ax) |v| st.accessibility = if (v) "granted" else "denied";
    if (sr) |v| st.screen_recording = if (v) "granted" else "denied";
    if (srcap) |v| st.screen_recording_capturable = if (v) "granted" else "denied";

    if ((sr orelse false) and (srcap != null and !srcap.?)) {
        st.stale_screen_recording_grant = true;
    }

    const eff_sr = if (srcap) |v| v else (sr orelse false);
    const attr_ok = st.attribution.len == 0 or std.mem.eql(u8, st.attribution, "driver-daemon");
    if ((ax orelse false) and eff_sr and attr_ok) {
        st.status = "granted";
    } else if (ax != null or sr != null or srcap != null) {
        st.status = "missing";
    }

    if (st.stale_screen_recording_grant) {
        st.guidance = "Screen Recording is enabled in System Settings, but capture failed (stale grant). Toggle CuaDriver off and back on, then recheck.";
    } else if (st.status.len > 0 and std.mem.eql(u8, st.status, "missing")) {
        st.guidance = "Grant Accessibility and Screen Recording permissions to CuaDriver in macOS System Settings.";
    }
    return st;
}

fn probeStatusInArena(a: Allocator, override_path: []const u8, env: *const discover.Env, cancel: command_process.Cancel) !DriverStatus {
    if (command_process.canceled(cancel)) return error.Canceled;
    var st = DriverStatus{
        .permission_state = defaultPermissionState(),
    };
    const res = try resolveDriverWithEnvAlloc(a, override_path, env);
    if (res.app_bundle_path) |ab| st.app_bundle_path = ab;
    const bin = res.binary_path orelse return st;
    st.installed = true;
    st.binary_path = bin;

    // 1. Version (`cua-driver --version`, 3s timeout)
    const ver_run = try runShortCmdAlloc(a, &env.map, 3_000, &.{ bin, "--version" }, cancel);
    if (ver_run.ok) {
        st.version = parseDriverVersion(ver_run.out);
    } else if (ver_run.out.len > 0) {
        const parsed_v = parseDriverVersion(ver_run.out);
        if (parsed_v.len > 0 and version.extractSemver(parsed_v).len > 0) {
            st.version = parsed_v;
        } else {
            st.err_msg = try std.fmt.allocPrint(a, "cua-driver --version failed: {s}", .{ver_run.out});
        }
    }

    // 2. Daemon status (`cua-driver status`, 3s timeout)
    const st_run = try runShortCmdAlloc(a, &env.map, 3_000, &.{ bin, "status" }, cancel);
    const ds = parseDaemonStatusText(st_run.out);
    st.daemon_running = ds.running;
    st.daemon_pid = ds.pid;

    // 3. macOS permission probe
    if (is_macos) {
        const perm_run = try runShortCmdAlloc(a, &env.map, 10_000, &.{ bin, "permissions", "status", "--json" }, cancel);
        if (perm_run.out.len > 0 and std.mem.indexOfScalar(u8, perm_run.out, '{') != null) {
            st.permission_state = interpretMacPermissions(a, perm_run.out);
        }
    }
    return st;
}

// ── GitHub Release Update Checker ────────────────────────────────────────────

fn platformReleaseAssetAlloc(a: Allocator, ver: []const u8) ![]u8 {
    return switch (builtin.os.tag) {
        .macos => std.fmt.allocPrint(a, "cua-driver-rs-{s}-darwin-universal.tar.gz", .{ver}),
        .linux => switch (builtin.cpu.arch) {
            .aarch64 => std.fmt.allocPrint(a, "cua-driver-rs-{s}-linux-arm64-binary.tar.gz", .{ver}),
            else => std.fmt.allocPrint(a, "cua-driver-rs-{s}-linux-x86_64-binary.tar.gz", .{ver}),
        },
        .windows => switch (builtin.cpu.arch) {
            .aarch64 => std.fmt.allocPrint(a, "cua-driver-rs-{s}-windows-arm64.zip", .{ver}),
            else => std.fmt.allocPrint(a, "cua-driver-rs-{s}-windows-x86_64.zip", .{ver}),
        },
        else => a.dupe(u8, ""),
    };
}

fn readCachedUpdateInfo(a: Allocator, current_version: []const u8) !struct { info: UpdateInfo, fresh: bool } {
    const io = std.Io.Threaded.global_single_threaded.io();
    const now_ms = std.Io.Clock.awake.now(io).toMilliseconds();
    update_mu.lockUncancelable(io);
    defer update_mu.unlock(io);

    const fresh = update_cache.valid and update_cache.err_msg.len == 0 and (now_ms - update_cache.fetched_ms < update_cache_ttl_ms);
    const latest = try a.dupe(u8, update_cache.latest.slice());
    const asset_name = try a.dupe(u8, update_cache.asset_name.slice());
    const asset_url = try a.dupe(u8, update_cache.asset_url.slice());
    const err_msg = try a.dupe(u8, update_cache.err_msg.slice());
    const avail = err_msg.len == 0 and latest.len > 0 and version.isNewerVersion(current_version, latest);
    return .{
        .info = .{
            .current_version = current_version,
            .latest_version = latest,
            .update_available = avail,
            .asset_name = asset_name,
            .asset_url = asset_url,
            .err_msg = err_msg,
        },
        .fresh = fresh,
    };
}

fn checkUpdateInArena(a: Allocator, current_version: []const u8, force: bool, allow_network: bool, cancel: command_process.Cancel) !UpdateInfo {
    if (command_process.canceled(cancel)) return error.Canceled;
    const cached = try readCachedUpdateInfo(a, current_version);
    if (!force and (cached.fresh or !allow_network)) return cached.info;
    if (!allow_network) return cached.info;

    const io = std.Io.Threaded.global_single_threaded.io();
    const now_ms = std.Io.Clock.awake.now(io).toMilliseconds();

    var info = UpdateInfo{ .current_version = current_version };
    const resp = http.fetch(a, .{
        .method = "GET",
        .url = cua_published_version_url,
        .cancel = cancel,
        .timeout_ms = 10_000,
        .max_body_bytes = 4096,
    }) catch |err| {
        if (err == error.Canceled or command_process.canceled(cancel)) return error.Canceled;
        info.err_msg = try std.fmt.allocPrint(a, "Failed to check latest cua-driver version: {s}", .{@errorName(err)});
        return info;
    };
    if (resp.status < 200 or resp.status >= 300) {
        info.err_msg = try std.fmt.allocPrint(a, "Version check returned HTTP {d}", .{resp.status});
        return info;
    }
    const latest = parseDriverVersion(resp.body);
    if (latest.len == 0) {
        info.err_msg = "Published version file was empty";
        return info;
    }
    info.latest_version = latest;

    const asset_name = try platformReleaseAssetAlloc(a, latest);
    if (asset_name.len > 0) {
        const asset_url = try std.fmt.allocPrint(a, "{s}/cua-driver-rs-v{s}/{s}", .{ cua_release_base_url, latest, asset_name });
        info.asset_name = asset_name;
        info.asset_url = asset_url;
        if (http.fetch(a, .{ .method = "HEAD", .url = asset_url, .timeout_ms = 8_000, .max_body_bytes = 1024, .cancel = cancel })) |hresp| {
            // Only 404/410 indicate the release asset has not been published yet;
            // transient 5xx / 429 / 403 / 405 responses from proxies or CDNs must
            // not hide a legitimately newer published version.
            if (hresp.status == 404 or hresp.status == 410) {
                info.err_msg = try std.fmt.allocPrint(a, "Release asset {s} not yet available (HTTP {d})", .{ asset_name, hresp.status });
            }
        } else |err| {
            if (err == error.Canceled) return err;
        }
    }

    if (command_process.canceled(cancel)) return error.Canceled;
    if (info.err_msg.len == 0) {
        info.update_available = version.isNewerVersion(current_version, latest);
    }

    update_mu.lockUncancelable(io);
    update_cache.latest.set(info.latest_version);
    update_cache.asset_name.set(info.asset_name);
    update_cache.asset_url.set(info.asset_url);
    update_cache.err_msg.set(info.err_msg);
    update_cache.fetched_ms = now_ms;
    update_cache.valid = true;
    update_mu.unlock(io);
    return info;
}

// ── Background Install / Update Job ──────────────────────────────────────────

const WorkerArgs = struct {
    seq: u64,
    target_version: FixedStr,
    driver_path: []u8,

    pub fn log(args: *const WorkerArgs, msg: []const u8) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        install_mu.lockUncancelable(io);
        defer install_mu.unlock(io);
        if (install_state.seq == args.seq) install_state.pushLog(msg);
    }

    pub fn appendStream(args: *const WorkerArgs, stream: usize, bytes: []const u8) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        install_mu.lockUncancelable(io);
        defer install_mu.unlock(io);
        if (install_state.seq == args.seq and !install_state.cancel_requested) install_state.append(stream, bytes);
    }

    // A cancellation either wins before the swap, or the swap and its
    // verification run to completion. Never kill a worker mid-rollback.
    pub fn beginActivation(args: *const WorkerArgs) !void {
        const io = std.Io.Threaded.global_single_threaded.io();
        install_mu.lockUncancelable(io);
        defer install_mu.unlock(io);
        if (install_state.seq != args.seq or install_state.cancel_requested) return error.Canceled;
        install_state.activating = true;
        install_state.flushPending();
        install_state.pushLog("Activating and checking cua-driver...");
    }

    fn flushAndLastDiagnostic(args: *const WorkerArgs, out_buf: *FixedStr) []const u8 {
        const io = std.Io.Threaded.global_single_threaded.io();
        install_mu.lockUncancelable(io);
        defer install_mu.unlock(io);
        if (install_state.seq != args.seq) {
            out_buf.clear();
            return "";
        }
        install_state.flushPending();
        out_buf.set(install_state.lastDiagnosticLine());
        return out_buf.slice();
    }
};

fn isProgressLogLine(line: []const u8) bool {
    const t = std.mem.trim(u8, line, " \t");
    if (t.len == 0) return true;
    if (std.mem.startsWith(u8, t, "% Total") or std.mem.startsWith(u8, t, "Dload")) return true;
    if (t[t.len - 1] == '%') {
        var has_digit = false;
        var only_bar = true;
        for (t[0 .. t.len - 1]) |c| {
            if (std.ascii.isDigit(c)) {
                has_digit = true;
            } else if (c != '.' and c != '#' and c != 'O' and c != '-' and c != '=' and c != '>' and c != ' ') {
                only_bar = false;
                break;
            }
        }
        if (has_digit and only_bar) return true;
    }
    var all_bar = true;
    for (t) |c| {
        if (c != '#' and c != 'O' and c != '-' and c != '=' and c != ' ') {
            all_bar = false;
            break;
        }
    }
    return all_bar;
}

fn isPreambleLogLine(line: []const u8) bool {
    return std.mem.startsWith(u8, line, "Starting cua-driver ") or
        std.mem.eql(u8, line, "Downloading the cua-driver installer...") or
        std.mem.startsWith(u8, line, "Using bash interpreter: ") or
        std.mem.startsWith(u8, line, "Rewrote ");
}

fn looksLikeErrorLogLine(line: []const u8) bool {
    inline for (.{
        "error:",
        "error ",
        "fatal:",
        "failed",
        "no such file",
        "not found",
        "permission denied",
        "cannot ",
        "unable to",
        "curl:",
        "exception",
    }) |kw| {
        if (std.ascii.findIgnoreCase(line, kw) != null) return true;
    }
    return false;
}

fn truncateSnippet(s: []const u8, max_bytes: usize) []const u8 {
    if (s.len <= max_bytes) return s;
    var end = max_bytes;
    while (end > 0 and (s[end] & 0xC0) == 0x80) : (end -= 1) {}
    return std.mem.trimEnd(u8, s[0..end], " \t");
}

fn isPathTokenChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.' or c == '/' or c == '~' or c == '$';
}

fn isShellSafePath(path: []const u8) bool {
    if (path.len == 0) return false;
    for (path) |c| {
        const ok = std.ascii.isAlphanumeric(c) or
            c == '/' or c == '_' or c == '-' or c == '.' or c == '+' or c == '@' or c == ':';
        if (!ok) return false;
    }
    return true;
}

fn hasShebangUnsafeChar(path: []const u8) bool {
    for (path) |c| {
        if (c <= 0x20 or c == 0x7f) return true;
    }
    return false;
}

fn appendShellSingleQuoted(out: *std.ArrayList(u8), a: Allocator, s: []const u8) !void {
    try out.append(a, '\'');
    for (s) |c| {
        if (c == '\'') {
            try out.appendSlice(a, "'\\''");
        } else {
            try out.append(a, c);
        }
    }
    try out.append(a, '\'');
}

fn appendShellDoubleQuotedContent(out: *std.ArrayList(u8), a: Allocator, s: []const u8) !void {
    for (s) |c| {
        if (c == '"' or c == '\\' or c == '$' or c == '`') {
            try out.append(a, '\\');
        }
        try out.append(a, c);
    }
}

pub const RewrittenScript = struct {
    content: []u8,
    rewritten_count: usize,
};

/// Rewrites hardcoded `/bin/bash` invocations (shebang and non-comment command tokens)
/// in an upstream Unix installer script to `bash_path`, so systems without `/bin/bash`
/// (such as NixOS and Guix) execute the installer using the resolved bash interpreter.
pub fn rewriteUnixInstallerScriptAlloc(a: Allocator, script: []const u8, bash_path: []const u8) !RewrittenScript {
    const needle = "/bin/bash";
    if (bash_path.len == 0 or std.mem.eql(u8, bash_path, needle)) {
        return .{ .content = try a.dupe(u8, script), .rewritten_count = 0 };
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.ensureTotalCapacity(a, script.len + 64);

    var rewritten_count: usize = 0;
    var pos: usize = 0;
    var line_idx: usize = 0;
    while (pos < script.len) : (line_idx += 1) {
        const nl_opt = std.mem.indexOfScalarPos(u8, script, pos, '\n');
        const line_end = nl_opt orelse script.len;
        const has_cr = line_end > pos and script[line_end - 1] == '\r';
        const line = script[pos .. line_end - @as(usize, @intFromBool(has_cr))];

        if (line_idx == 0 and std.mem.startsWith(u8, line, "#!")) {
            var j: usize = 2;
            while (j < line.len and (line[j] == ' ' or line[j] == '\t')) : (j += 1) {}
            if (std.mem.startsWith(u8, line[j..], needle)) {
                const after = j + needle.len;
                if (after == line.len or line[after] == ' ' or line[after] == '\t') {
                    try out.appendSlice(a, "#!");
                    if (hasShebangUnsafeChar(bash_path)) {
                        try out.appendSlice(a, "/usr/bin/env bash");
                    } else {
                        try out.appendSlice(a, bash_path);
                    }
                    try out.appendSlice(a, line[after..]);
                    rewritten_count += 1;
                } else {
                    try out.appendSlice(a, line);
                }
            } else {
                try out.appendSlice(a, line);
            }
        } else {
            const trimmed_left = std.mem.trimStart(u8, line, " \t");
            if (trimmed_left.len == 0 or trimmed_left[0] == '#') {
                try out.appendSlice(a, line);
            } else {
                var i: usize = 0;
                var in_single = false;
                var in_double = false;
                var escaped = false;
                while (i < line.len) {
                    const c = line[i];
                    if (in_single) {
                        try out.append(a, c);
                        if (c == '\'') in_single = false;
                        i += 1;
                        continue;
                    }
                    if (escaped) {
                        try out.append(a, c);
                        escaped = false;
                        i += 1;
                        continue;
                    }
                    if (c == '\\') {
                        try out.append(a, c);
                        escaped = true;
                        i += 1;
                        continue;
                    }
                    if (!in_double and c == '\'') {
                        // Rewrite standalone single-quoted `'/bin/bash'` command tokens,
                        // while leaving prose literals like `'see /bin/bash'` untouched.
                        const sq_needle = "'" ++ needle ++ "'";
                        if (std.mem.startsWith(u8, line[i..], sq_needle)) {
                            const left_ok = (i == 0) or !isPathTokenChar(line[i - 1]);
                            const after_sq = i + sq_needle.len;
                            const right_ok = (after_sq == line.len) or !isPathTokenChar(line[after_sq]);
                            if (left_ok and right_ok) {
                                try appendShellSingleQuoted(&out, a, bash_path);
                                rewritten_count += 1;
                                i = after_sq;
                                continue;
                            }
                        }
                        try out.append(a, c);
                        in_single = true;
                        i += 1;
                        continue;
                    }
                    if (c == '"') {
                        try out.append(a, c);
                        in_double = !in_double;
                        i += 1;
                        continue;
                    }
                    if (!in_double and c == '#') {
                        const starts_comment = (i == 0) or switch (line[i - 1]) {
                            ' ', '\t', ';', '|', '&', '(' => true,
                            else => false,
                        };
                        if (starts_comment) {
                            try out.appendSlice(a, line[i..]);
                            break;
                        }
                    }
                    if (std.mem.startsWith(u8, line[i..], needle)) {
                        const left_ok = (i == 0) or !isPathTokenChar(line[i - 1]);
                        const after = i + needle.len;
                        const right_ok = (after == line.len) or !isPathTokenChar(line[after]);
                        if (left_ok and right_ok) {
                            if (in_double) {
                                try appendShellDoubleQuotedContent(&out, a, bash_path);
                            } else if (isShellSafePath(bash_path)) {
                                try out.appendSlice(a, bash_path);
                            } else {
                                try appendShellSingleQuoted(&out, a, bash_path);
                            }
                            rewritten_count += 1;
                            i = after;
                            continue;
                        }
                    }
                    try out.append(a, c);
                    i += 1;
                }
            }
        }

        if (has_cr) try out.append(a, '\r');
        if (nl_opt != null) {
            try out.append(a, '\n');
            pos = line_end + 1;
        } else {
            pos = line_end;
        }
    }

    return .{ .content = try out.toOwnedSlice(a), .rewritten_count = rewritten_count };
}

pub fn buildAugmentedPathAlloc(a: Allocator, dirs: []const []const u8, extra_dir: ?[]const u8) ![]u8 {
    const sep: u8 = if (is_windows) ';' else ':';
    var items: std.ArrayList([]const u8) = .empty;
    defer items.deinit(a);
    for (dirs) |d| {
        if (d.len == 0) continue;
        try items.append(a, d);
    }
    if (extra_dir) |ed| {
        if (ed.len > 0) {
            var exists = false;
            for (items.items) |d| {
                if (std.mem.eql(u8, d, ed)) {
                    exists = true;
                    break;
                }
            }
            if (!exists) try items.append(a, ed);
        }
    }
    return std.mem.join(a, &.{sep}, items.items);
}

fn formatExitTermAlloc(a: Allocator, term: std.process.Child.Term) ![]u8 {
    return switch (term) {
        .exited => |code| std.fmt.allocPrint(a, "status {d}", .{code}),
        .signal => |sig| if (@TypeOf(sig) == void)
            a.dupe(u8, "signal")
        else
            std.fmt.allocPrint(a, "signal {d}", .{@backingInt(sig)}),
        .stopped => |sig| if (@TypeOf(sig) == void)
            a.dupe(u8, "stopped")
        else
            std.fmt.allocPrint(a, "stopped ({d})", .{@backingInt(sig)}),
        .unknown => |raw| std.fmt.allocPrint(a, "code {d}", .{raw}),
    };
}

pub fn formatInstallError(err: anyerror, detail: []const u8) []const u8 {
    if (detail.len > 0 and err != error.Canceled) return detail;
    return switch (err) {
        error.CommandFailed => "Driver installer exited with an error. See the log below.",
        error.Timeout => "Driver installation timed out.",
        error.CustomDriver => "The selected driver is managed outside Kephal. Update it at its original location.",
        error.VersionMismatch => "The driver did not report the requested version.",
        error.VerificationFailed => "The installed driver could not be verified. See the log below.",
        error.DriverNotFound => "Driver installer finished, but cua-driver was not found. See the log below.",
        error.BashNotFound => "Could not find bash in PATH or standard system directories. Install bash or add it to PATH.",
        error.DownloadFailed => "Failed to download the cua-driver installer. See the log below.",
        error.RollbackFailed => "Driver recovery failed. The previous bundle was kept at the path in the log.",
        error.InvalidDriverSignature => "Downloaded driver signature verification failed.",
        error.DriverToolsUnavailable => "Installed driver failed its tool listing check.",
        error.DriverSwapFailed => "Failed to activate the updated driver bundle.",
        error.DriverChangedDuringInstall => "The existing driver changed during installation. Retry the update.",
        error.DriverCheckFailed => "Driver verification check failed. See the log below.",
        error.MissingHome => "HOME environment variable is not set.",
        error.InvalidDriverPath => "The configured driver install path is invalid.",
        else => @errorName(err),
    };
}

fn setDetailAlloc(a: Allocator, detail: *FixedStr, comptime fmt: []const u8, fmt_args: anytype) void {
    const s = std.fmt.allocPrint(a, fmt, fmt_args) catch return;
    detail.set(s);
}

fn logFmt(a: Allocator, args: *const WorkerArgs, comptime fmt: []const u8, fmt_args: anytype) void {
    const s = std.fmt.allocPrint(a, fmt, fmt_args) catch return;
    args.log(s);
}

fn installWorkerMain(args: WorkerArgs) void {
    defer std.heap.page_allocator.free(args.driver_path);
    var detail: FixedStr = .{};
    runInstaller(&args, &detail) catch |err| {
        if (err == error.CommandFailed and detail.len == 0) {
            var diag_buf: FixedStr = .{};
            const diag = args.flushAndLastDiagnostic(&diag_buf);
            if (diag.len > 0) {
                var msg_buf: [512]u8 = undefined;
                const clipped = truncateSnippet(diag, 180);
                const ellipsis = if (clipped.len < diag.len) "..." else "";
                if (std.fmt.bufPrint(&msg_buf, "Driver installer exited with an error: {s}{s}", .{ clipped, ellipsis })) |s| {
                    detail.set(s);
                } else |_| {}
            }
        }
        const msg = formatInstallError(@as(anyerror, err), detail.slice());
        finishInstallJob(args.seq, "failed", msg);
        return;
    };
    invalidateUpdateCache();
    finishInstallJob(args.seq, "succeeded", "");
}

fn runInstaller(args: *const WorkerArgs, detail: *FixedStr) !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = try discover.Env.initProcess(a);
    defer env.deinit();
    const tv = args.target_version.slice();
    if (tv.len != 0) try env.map.put("CUA_DRIVER_RS_VERSION", tv);
    if (is_macos) {
        const mac = @import("mac_install.zig");
        const home = env.get("HOME") orelse return error.MissingHome;
        const dir = env.get("CUA_DRIVER_RS_INSTALL_DIR") orelse env.get("CUA_DRIVER_BIN_DIR") orelse env.get("CUA_DRIVER_RS_BIN_DIR") orelse try std.fs.path.join(a, &.{ home, ".local", "bin" });
        const link = try std.fs.path.join(a, &.{ dir, "cua-driver" });
        const selected = try resolveDriverWithEnvAlloc(a, args.driver_path, &env);
        if (selected.binary_path) |path| {
            if (!try mac.sameDriver(a, path, mac_app_binary_path)) return error.CustomDriver;
        }
        return mac.install(a, &env, args, &install_cancel, mac_app_bundle_path, link);
    }

    try env.map.put("CUA_DRIVER_NO_MODIFY_PATH", "1");
    try env.map.put("CUA_DRIVER_RS_NO_MODIFY_PATH", "1");
    try env.map.put("CUA_DRIVER_NO_CONNECT", "1");
    try env.map.put("CUA_DRIVER_NO_TEST", "1");

    var argv_buf: [10][]const u8 = undefined;
    var argv: []const []const u8 = &.{};
    if (is_windows) {
        const ps =
            "$ErrorActionPreference='Stop';" ++
            "[Console]::OutputEncoding=[System.Text.Encoding]::UTF8;" ++
            "$OutputEncoding=[System.Text.Encoding]::UTF8;" ++
            "function global:Read-Host { param([string]$Prompt) if ($Prompt) { Write-Host $Prompt }; return 'n' };" ++
            "irm " ++ cua_win_install_url ++ " | iex";
        argv_buf[0..9].* = .{ "powershell.exe", "-NoProfile", "-NonInteractive", "-WindowStyle", "Hidden", "-ExecutionPolicy", "Bypass", "-Command", ps };
        argv = argv_buf[0..9];
        args.log("Downloading the cua-driver installer...");
    } else {
        const dirs = try discover.searchDirsAlloc(a, &env);
        const bash_path = try discover.resolveInDirsAlloc(a, "bash", dirs, null) orelse {
            args.log("Error: could not find 'bash' in PATH or standard Unix/Nix directories.");
            if (env.get("PATH")) |cur_path| {
                if (cur_path.len > 0) logFmt(a, args, "Current PATH: {s}", .{cur_path});
            }
            detail.set("Could not find bash in PATH or standard system directories. Install bash or add it to PATH.");
            return error.BashNotFound;
        };
        const merged_path = try buildAugmentedPathAlloc(a, dirs, std.fs.path.dirname(bash_path));
        if (merged_path.len > 0) try env.map.put("PATH", merged_path);

        args.log("Downloading the cua-driver installer...");
        const resp = http.fetch(a, .{
            .method = "GET",
            .url = cua_unix_install_url,
            .timeout_ms = 30_000,
            .max_body_bytes = max_installer_script_bytes + 1,
            .cancel = &install_cancel,
        }) catch |err| {
            if (err == error.Canceled or install_cancel.load(.acquire)) return error.Canceled;
            logFmt(a, args, "Error: failed to download installer script from {s}: {s}", .{ cua_unix_install_url, @errorName(err) });
            setDetailAlloc(a, detail, "Failed to download cua-driver installer: {s}", .{@errorName(err)});
            return error.DownloadFailed;
        };
        defer resp.deinit(a);
        if (resp.status < 200 or resp.status >= 300) {
            logFmt(a, args, "Error: installer script download from {s} returned HTTP {d}.", .{ cua_unix_install_url, resp.status });
            setDetailAlloc(a, detail, "Failed to download cua-driver installer: HTTP {d}", .{resp.status});
            return error.DownloadFailed;
        }
        if (resp.body.len > max_installer_script_bytes) {
            logFmt(a, args, "Error: installer script from {s} exceeded the {d}-byte size limit.", .{ cua_unix_install_url, max_installer_script_bytes });
            detail.set("Failed to download cua-driver installer: installer script exceeded size limit.");
            return error.DownloadFailed;
        }
        if (std.mem.trim(u8, resp.body, " \t\r\n").len == 0) {
            logFmt(a, args, "Error: installer script from {s} was empty.", .{cua_unix_install_url});
            detail.set("Failed to download cua-driver installer: installer script was empty.");
            return error.DownloadFailed;
        }

        const rewritten = try rewriteUnixInstallerScriptAlloc(a, resp.body, bash_path);
        logFmt(a, args, "Using bash interpreter: {s}", .{bash_path});
        if (rewritten.rewritten_count > 0) {
            logFmt(a, args, "Rewrote {d} hardcoded /bin/bash reference(s) in installer script for this system.", .{rewritten.rewritten_count});
        }
        argv_buf[0..4].* = .{ bash_path, "-c", rewritten.content, "cua-driver-install" };
        argv = argv_buf[0..4];
    }

    const proc_res = command_process.run(std.heap.page_allocator, .{
        .argv = argv,
        .environ_map = &env.map,
        .cancel = &install_cancel,
        .timeout_ms = 5 * 60 * 1000,
    }, args) catch |err| {
        if (err == error.Canceled or install_cancel.load(.acquire)) return error.Canceled;
        if (err == error.Timeout) {
            args.log("Error: driver installer timed out after 5 minutes.");
            return error.Timeout;
        }
        logFmt(a, args, "Error: failed to launch installer ({s}): {s}", .{ argv[0], @errorName(err) });
        setDetailAlloc(a, detail, "Failed to launch driver installer ({s}): {s}", .{ argv[0], @errorName(err) });
        return err;
    };
    if (!proc_res.term.eql(.success)) {
        var diag_buf: FixedStr = .{};
        const diag = args.flushAndLastDiagnostic(&diag_buf);
        const term_str = try formatExitTermAlloc(a, proc_res.term);
        logFmt(a, args, "Driver installer exited with {s}.", .{term_str});
        if (diag.len > 0) {
            const clipped = truncateSnippet(diag, 180);
            const ellipsis = if (clipped.len < diag.len) "..." else "";
            setDetailAlloc(a, detail, "Driver installer exited with {s}: {s}{s}", .{ term_str, clipped, ellipsis });
        } else {
            setDetailAlloc(a, detail, "Driver installer exited with {s}. See the log below.", .{term_str});
        }
        return error.CommandFailed;
    }

    try args.beginActivation();
    const selected = try resolveDriverWithEnvAlloc(a, args.driver_path, &env);
    const bin = selected.binary_path orelse {
        const trim_ov = std.mem.trim(u8, args.driver_path, " \t\r\n");
        if (trim_ov.len > 0) {
            logFmt(a, args, "Error: cua-driver binary was not found at configured path '{s}' or standard install directories.", .{trim_ov});
            setDetailAlloc(a, detail, "Driver installer finished, but cua-driver was not found at '{s}' or standard paths.", .{trim_ov});
        } else {
            args.log("Error: cua-driver binary was not found in ~/.local/bin, standard install directories, or PATH after installation.");
            detail.set("Driver installer finished, but cua-driver binary was not found. See the log below.");
        }
        return error.DriverNotFound;
    };
    const result = try runShortCmdAlloc(a, &env.map, 5000, &.{ bin, "--version" }, null);
    if (!result.ok) {
        if (!is_windows and !is_macos and std.mem.eql(u8, result.out, "FileNotFound") and isFileRegular(bin)) {
            logFmt(a, args, "Error: failed to execute '{s} --version' (FileNotFound). On NixOS/non-FHS Linux this usually means the binary's dynamic loader is missing (e.g. enable programs.nix-ld).", .{bin});
            setDetailAlloc(a, detail, "Installed driver could not be executed ({s}: missing dynamic loader; on NixOS enable programs.nix-ld).", .{bin});
        } else {
            const out_desc = if (result.out.len > 0) result.out else "non-zero exit with no output";
            logFmt(a, args, "Error: '{s} --version' failed: {s}", .{ bin, out_desc });
            const clipped = truncateSnippet(out_desc, 160);
            const ellipsis = if (clipped.len < out_desc.len) "..." else "";
            setDetailAlloc(a, detail, "Installed driver failed verification ({s} --version): {s}{s}", .{ bin, clipped, ellipsis });
        }
        return error.VerificationFailed;
    }
    const parsed = version.extractSemver(result.out);
    if (parsed.len == 0) {
        const out_desc = if (result.out.len > 0) result.out else "(empty output)";
        logFmt(a, args, "Error: '{s} --version' did not report a recognizable version: {s}", .{ bin, out_desc });
        const clipped = truncateSnippet(out_desc, 160);
        const ellipsis = if (clipped.len < out_desc.len) "..." else "";
        setDetailAlloc(a, detail, "Installed driver at {s} did not report a valid version: {s}{s}", .{ bin, clipped, ellipsis });
        return error.VersionMismatch;
    }
    if (tv.len > 0 and !std.mem.eql(u8, parsed, tv)) {
        logFmt(a, args, "Error: driver at '{s}' reported version {s}, expected {s}.", .{ bin, parsed, tv });
        setDetailAlloc(a, detail, "Installed driver at {s} reported version {s}, expected {s}.", .{ bin, parsed, tv });
        return error.VersionMismatch;
    }
    logFmt(a, args, "Verified cua-driver {s} at {s}.", .{ parsed, bin });
}

fn finishInstallJob(seq: u64, status: []const u8, err_msg: []const u8) void {
    const io = std.Io.Threaded.global_single_threaded.io();
    var cb_ctx: ?*anyopaque = null;
    var cb_fn: ?NotifyFn = null;
    {
        install_mu.lockUncancelable(io);
        defer install_mu.unlock(io);
        if (install_state.seq != seq) return;
        install_state.flushPending();
        install_state.activating = false;
        if (install_state.cancel_requested) {
            install_state.status.set("cancelled");
            install_state.cancel_requested = false;
            install_state.pushLog("Cancelled by user.");
        } else {
            install_state.status.set(status);
            install_state.err_msg.set(err_msg);
            if (std.mem.eql(u8, status, "succeeded")) {
                install_state.pushLog("cua-driver installation completed.");
            } else if (err_msg.len > 0) {
                const already_last = install_state.log_count > 0 and
                    std.mem.eql(u8, install_state.logs[(install_state.log_start + install_state.log_count - 1) % max_log_lines].slice(), err_msg);
                if (!already_last) install_state.pushLog(err_msg);
            }
        }
        if (notify_fn != null and notify_ctx != null) {
            cb_ctx = notify_ctx;
            cb_fn = notify_fn;
            notify_in_flight += 1;
        }
    }
    if (cb_fn) |f| if (cb_ctx) |ctx| {
        defer {
            install_mu.lockUncancelable(io);
            notify_in_flight -= 1;
            if (notify_in_flight == 0) notify_cv.broadcast(io);
            install_mu.unlock(io);
        }
        f(ctx);
    };
}

/// True while a cua-driver install or update job runs. A restart must wait for it.
pub fn installRunning() bool {
    const io = std.Io.Threaded.global_single_threaded.io();
    install_mu.lockUncancelable(io);
    defer install_mu.unlock(io);
    return std.mem.eql(u8, install_state.statusSlice(), "running");
}

pub fn startInstallOrUpdate(action: []const u8, target_version: []const u8, driver_path: []const u8) !void {
    const io = std.Io.Threaded.global_single_threaded.io();
    const target = std.mem.trimStart(u8, std.mem.trim(u8, target_version, " \t\r\n"), "vV");
    if (target.len > 128 or !std.mem.eql(u8, target, version.extractSemver(target))) return error.InvalidParams;
    var wargs: WorkerArgs = .{ .seq = 0, .target_version = .{}, .driver_path = undefined };
    {
        install_mu.lockUncancelable(io);
        defer install_mu.unlock(io);
        if (std.mem.eql(u8, install_state.statusSlice(), "running")) return;
        wargs.driver_path = try std.heap.page_allocator.dupe(u8, driver_path);
        install_state.seq += 1;
        wargs.seq = install_state.seq;
        const act = if (std.mem.eql(u8, action, "update")) "update" else "install";
        var id_buf: [64]u8 = undefined;
        const id_s = std.fmt.bufPrint(&id_buf, "cua-job-{d}", .{install_state.seq}) catch "cua-job";
        install_state.id.set(id_s);
        install_state.action.set(act);
        install_state.status.set("running");
        install_state.target_version.set(target);
        install_state.err_msg.clear();
        install_state.log_count = 0;
        install_state.log_start = 0;
        install_state.partial = @splat(.{});
        install_state.carriage_return = @splat(false);
        install_state.cancel_requested = false;
        install_state.activating = false;
        install_cancel.store(false, .release);
        var msg_buf: [96]u8 = undefined;
        const msg = std.fmt.bufPrint(&msg_buf, "Starting cua-driver {s}...", .{act}) catch "Starting...";
        install_state.pushLog(msg);
        wargs.target_version = install_state.target_version;
    }

    if (std.Thread.spawn(.{}, installWorkerMain, .{wargs})) |th| {
        th.detach();
    } else |_| {
        std.heap.page_allocator.free(wargs.driver_path);
        finishInstallJob(wargs.seq, "failed", "Failed to spawn installer thread");
    }
}

pub fn cancelInstall() void {
    const io = std.Io.Threaded.global_single_threaded.io();
    install_mu.lockUncancelable(io);
    defer install_mu.unlock(io);
    if (std.mem.eql(u8, install_state.statusSlice(), "running") and !install_state.activating and !install_state.cancel_requested) {
        install_state.cancel_requested = true;
        install_state.flushPending();
        install_state.pushLog("Stopping the installer...");
        install_cancel.store(true, .release);
    }
}

// ── Combined ComputerState JSON Serializer ───────────────────────────────────

fn serializeStateJsonAlloc(
    out_alloc: Allocator,
    cfg: ComputerUseConfig,
    drv: DriverStatus,
    upd: UpdateInfo,
) ![]u8 {
    var rb: shared.json_raw.RawBuilder = .{};
    errdefer rb.deinit(out_alloc);

    var top_f = true;
    try rb.beginObject(out_alloc);

    // config
    try rb.fieldKey(out_alloc, &top_f, "config");
    var cf = true;
    try rb.beginObject(out_alloc);
    try rb.fieldBool(out_alloc, &cf, "enabled", cfg.enabled);
    try rb.fieldString(out_alloc, &cf, "driver_path", cfg.driver_path);
    try rb.fieldBool(out_alloc, &cf, "disable_auto_check", cfg.disable_auto_check);
    try rb.endObject(out_alloc);

    // status
    try rb.fieldKey(out_alloc, &top_f, "status");
    var sf = true;
    try rb.beginObject(out_alloc);
    try rb.fieldBool(out_alloc, &sf, "installed", drv.installed);
    try rb.fieldString(out_alloc, &sf, "binary_path", drv.binary_path);
    if (drv.app_bundle_path.len > 0) try rb.fieldString(out_alloc, &sf, "app_bundle_path", drv.app_bundle_path);
    try rb.fieldString(out_alloc, &sf, "version", drv.version);
    try rb.fieldBool(out_alloc, &sf, "daemon_running", drv.daemon_running);
    try rb.fieldInt(out_alloc, &sf, "daemon_pid", drv.daemon_pid);
    if (drv.err_msg.len > 0) try rb.fieldString(out_alloc, &sf, "error", drv.err_msg);

    try rb.fieldKey(out_alloc, &sf, "permission_state");
    var pf = true;
    try rb.beginObject(out_alloc);
    try rb.fieldString(out_alloc, &pf, "platform", drv.permission_state.platform);
    try rb.fieldBool(out_alloc, &pf, "required", drv.permission_state.required);
    try rb.fieldString(out_alloc, &pf, "status", drv.permission_state.status);
    try rb.fieldString(out_alloc, &pf, "accessibility", drv.permission_state.accessibility);
    try rb.fieldString(out_alloc, &pf, "screen_recording", drv.permission_state.screen_recording);
    try rb.fieldString(out_alloc, &pf, "screen_recording_capturable", drv.permission_state.screen_recording_capturable);
    try rb.fieldBool(out_alloc, &pf, "stale_screen_recording_grant", drv.permission_state.stale_screen_recording_grant);
    if (drv.permission_state.attribution.len > 0) try rb.fieldString(out_alloc, &pf, "attribution", drv.permission_state.attribution);
    try rb.fieldBool(out_alloc, &pf, "can_grant", drv.permission_state.can_grant);
    if (drv.permission_state.guidance.len > 0) try rb.fieldString(out_alloc, &pf, "guidance", drv.permission_state.guidance);
    try rb.endObject(out_alloc);
    try rb.endObject(out_alloc);

    // update
    try rb.fieldKey(out_alloc, &top_f, "update");
    var uf = true;
    try rb.beginObject(out_alloc);
    try rb.fieldString(out_alloc, &uf, "current_version", upd.current_version);
    try rb.fieldString(out_alloc, &uf, "latest_version", upd.latest_version);
    try rb.fieldBool(out_alloc, &uf, "update_available", upd.update_available);
    if (upd.asset_name.len > 0) try rb.fieldString(out_alloc, &uf, "asset_name", upd.asset_name);
    if (upd.asset_url.len > 0) try rb.fieldString(out_alloc, &uf, "asset_url", upd.asset_url);
    if (upd.err_msg.len > 0) try rb.fieldString(out_alloc, &uf, "error", upd.err_msg);
    try rb.endObject(out_alloc);

    try rb.fieldKey(out_alloc, &top_f, "install");
    try appendJobJson(&rb, out_alloc);
    try rb.endObject(out_alloc);
    return rb.buf.toOwnedSlice(out_alloc);
}

pub fn progressJsonAlloc(a: Allocator) ![]u8 {
    var rb: shared.json_raw.RawBuilder = .{};
    errdefer rb.deinit(a);
    var first = true;
    try rb.beginObject(a);
    try rb.fieldKey(a, &first, "install");
    try appendJobJson(&rb, a);
    try rb.endObject(a);
    return rb.buf.toOwnedSlice(a);
}

fn appendJobJson(rb: *shared.json_raw.RawBuilder, out_alloc: Allocator) !void {
    const io = std.Io.Threaded.global_single_threaded.io();
    install_mu.lockUncancelable(io);
    defer install_mu.unlock(io);
    var jf = true;
    try rb.beginObject(out_alloc);
    if (install_state.id.len > 0) try rb.fieldString(out_alloc, &jf, "id", install_state.id.slice());
    if (install_state.action.len > 0) try rb.fieldString(out_alloc, &jf, "action", install_state.action.slice());
    try rb.fieldString(out_alloc, &jf, "status", install_state.statusSlice());
    if (install_state.cancel_requested) try rb.fieldBool(out_alloc, &jf, "cancel_requested", true);
    if (install_state.activating) try rb.fieldBool(out_alloc, &jf, "activating", true);
    if (install_state.target_version.len > 0) try rb.fieldString(out_alloc, &jf, "target_version", install_state.target_version.slice());
    if (install_state.err_msg.len > 0) try rb.fieldString(out_alloc, &jf, "error", install_state.err_msg.slice());
    const pending = @as(usize, @intFromBool(install_state.partial[0].len > 0)) + @intFromBool(install_state.partial[1].len > 0);
    if (install_state.log_count + pending > 0) {
        try rb.fieldKey(out_alloc, &jf, "logs");
        try rb.beginArray(out_alloc);
        var count: usize = 0;
        for (install_state.log_count + pending -| max_log_lines..install_state.log_count) |idx| {
            if (count > 0) try rb.appendByte(out_alloc, ',');
            try rb.appendQuoted(out_alloc, install_state.logs[(install_state.log_start + idx) % max_log_lines].slice());
            count += 1;
        }
        for (&install_state.partial) |*line| {
            if (line.len == 0) continue;
            var safe: FixedStr = .{};
            safe.set(line.slice());
            if (count > 0) try rb.appendByte(out_alloc, ',');
            try rb.appendQuoted(out_alloc, safe.slice());
            count += 1;
        }
        try rb.endArray(out_alloc);
    }
    try rb.endObject(out_alloc);
}

/// Returns full `ComputerState` JSON (probing local driver & daemon + cached update info).
pub fn stateJsonAlloc(out_alloc: Allocator, cfg: ComputerUseConfig) ![]u8 {
    return probeStateJsonAlloc(out_alloc, cfg, null, null);
}

/// A status query (null) never accesses the network. Background and forced
/// update checks share the same shutdown signal with the local driver probes.
pub fn probeStateJsonAlloc(out_alloc: Allocator, cfg: ComputerUseConfig, check_update: ?bool, cancel: command_process.Cancel) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(out_alloc);
    defer arena.deinit();
    const a = arena.allocator();

    var env = try discover.Env.initProcess(a);
    defer env.deinit();

    const drv = try probeStatusInArena(a, cfg.driver_path, &env, cancel);
    const upd = if (check_update) |force|
        try checkUpdateInArena(a, drv.version, force, force or !cfg.disable_auto_check, cancel)
    else
        (try readCachedUpdateInfo(a, drv.version)).info;
    return serializeStateJsonAlloc(out_alloc, cfg, drv, upd);
}

/// Legacy compatibility helper (delegates to live `stateJsonAlloc`).
pub fn statusJsonAlloc(a: Allocator, enabled: bool, override_path: []const u8) ![]u8 {
    return stateJsonAlloc(a, .{ .enabled = enabled, .driver_path = override_path });
}

/// Best-effort open OS privacy settings for granting Accessibility / Screen Recording permissions.
pub fn openPermissionsSettings(a: Allocator, cfg: ComputerUseConfig) void {
    if (!is_macos) return;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();
    var target_url: []const u8 = "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility";
    if (discover.Env.initProcess(aa)) |env_val| {
        var env = env_val;
        defer env.deinit();
        if (probeStatusInArena(aa, cfg.driver_path, &env, null)) |drv| {
            const ax_ok = std.mem.eql(u8, drv.permission_state.accessibility, "granted");
            const sr_state = if (drv.permission_state.screen_recording_capturable.len > 0 and !std.mem.eql(u8, drv.permission_state.screen_recording_capturable, "unknown"))
                drv.permission_state.screen_recording_capturable
            else
                drv.permission_state.screen_recording;
            if (ax_ok and (drv.permission_state.stale_screen_recording_grant or !std.mem.eql(u8, sr_state, "granted"))) {
                target_url = "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture";
            }
        } else |_| {}
    } else |_| {}
    const io = std.Io.Threaded.global_single_threaded.io();
    var child = std.process.spawn(io, .{
        .argv = &.{ "/usr/bin/open", target_url },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .create_no_window = true,
    }) catch return;
    _ = child.wait(io) catch {};
}

// ── Tests ────────────────────────────────────────────────────────────────────

test "CUA @embedFile catalog filtering and ComputerStatusState golden fixture schema" {
    const a = std.testing.allocator;
    const all = try listToolsJsonAlloc(a, &.{});
    defer a.free(all);
    try std.testing.expect(all.len > 10_000);
    try std.testing.expect(try toolReadOnly(a, "agent_display") == null);

    const status = try statusJsonAlloc(a, true, "");
    defer a.free(status);
    const parsed = try shared.protocol.parse(shared.protocol.ComputerStatusState, a, status);
    defer parsed.deinit();
    try std.testing.expect(parsed.value.config.enabled);
    try std.testing.expectEqualStrings("idle", parsed.value.install.status);
}

test "CUA listToolsResponseJsonAlloc returns compact index with workflow and full schemas when filtered" {
    const a = std.testing.allocator;
    const compact = try listToolsResponseJsonAlloc(a, &.{}, false, true);
    defer a.free(compact);
    try std.testing.expect(compact.len < 12_000);
    const cp = try std.json.parseFromSlice(std.json.Value, a, compact, .{});
    defer cp.deinit();
    try std.testing.expect(cp.value.object.get("ok").?.bool);
    try std.testing.expect(cp.value.object.get("enabled").?.bool);
    try std.testing.expect(cp.value.object.get("workflow").?.string.len > 100);
    try std.testing.expect(cp.value.object.get("hint") != null);
    const summary_tools = cp.value.object.get("tools").?.array.items;
    try std.testing.expectEqual(@as(usize, 29), summary_tools.len);
    try std.testing.expect(summary_tools[0].object.get("inputSchema") == null);
    try std.testing.expect(std.mem.indexOf(u8, workflow_guidance, "agent_display") == null);

    const display = try listToolsJsonAlloc(a, &.{"agent_display"});
    defer a.free(display);
    try std.testing.expectEqualStrings("[]", display);

    const filtered = try listToolsResponseJsonAlloc(a, &.{ "list_windows", "get_window_state" }, false, false);
    defer a.free(filtered);
    const fp = try std.json.parseFromSlice(std.json.Value, a, filtered, .{});
    defer fp.deinit();
    try std.testing.expect(!fp.value.object.get("enabled").?.bool);
    try std.testing.expect(fp.value.object.get("hint") == null);
    const ftools = fp.value.object.get("tools").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), ftools.len);
    try std.testing.expect(ftools[0].object.get("inputSchema") != null);
}

test "shutdown cancels read-only driver probes and release checks" {
    const t = std.testing;
    const a = t.allocator;
    var stop = std.atomic.Value(bool).init(true);
    try t.expectError(error.Canceled, probeStateJsonAlloc(a, .{}, null, &stop));
    try t.expectError(error.Canceled, probeStateJsonAlloc(a, .{}, true, &stop));
    try t.expectError(error.Canceled, checkUpdateInArena(a, "1.0.0", false, false, &stop));
    if (is_windows) return;
    var env = discover.Env.initEmpty(a);
    defer env.deinit();
    stop.store(false, .release);
    const cancel = struct {
        fn afterStart(flag: *std.atomic.Value(bool)) void {
            std.Io.Threaded.global_single_threaded.io().sleep(.fromMilliseconds(80), .awake) catch {};
            flag.store(true, .release);
        }
    };
    const thread = try std.Thread.spawn(.{}, cancel.afterStart, .{&stop});
    defer thread.join();
    const start = std.Io.Clock.awake.now(t.io);
    try t.expectError(error.Canceled, runShortCmdAlloc(a, &env.map, 5_000, &.{ "/bin/sh", "-c", "exec /bin/sleep 4" }, &stop));
    try t.expect(start.durationTo(std.Io.Clock.awake.now(t.io)).toMilliseconds() < 2_000);
}

test "CUA version and daemon status parsers handle real cua-driver outputs" {
    try std.testing.expectEqualStrings("0.73.6", parseDriverVersion("cua-driver 0.73.6\n"));
    try std.testing.expectEqualStrings("0.73.7", parseDriverVersion("v0.73.7\r\n"));

    const running = parseDaemonStatusText("status: running\npid: 14820\nsocket: \\\\.\\pipe\\cua\n");
    try std.testing.expect(running.running);
    try std.testing.expectEqual(@as(i64, 14820), running.pid);

    const stopped = parseDaemonStatusText("daemon is not running\n");
    try std.testing.expect(!stopped.running);
    try std.testing.expectEqual(@as(i64, 0), stopped.pid);
}

test "CUA config extraction from settings wrapper JSON preserves fields" {
    const a = std.testing.allocator;
    const raw =
        \\{"settings":{"computer_use":{"enabled":true,"driver_path":"C:\\bin\\cua.exe","disable_auto_check":true}},"data_dir":"/tmp"}
    ;
    const ex = try extractConfigAlloc(a, raw);
    defer ex.deinit(a);
    try std.testing.expect(ex.cfg.enabled);
    try std.testing.expectEqualStrings("C:\\bin\\cua.exe", ex.cfg.driver_path);
    try std.testing.expect(ex.cfg.disable_auto_check);
}

test "CUA install logs sanitize Windows GBK/non-UTF-8 bytes and keep state JSON parseable" {
    const a = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    {
        install_mu.lockUncancelable(io);
        defer install_mu.unlock(io);
        install_state = .{};
        install_state.status.set("failed");
        install_state.err_msg.set("Installer exited with non-zero status");
        // Exact GBK error bytes emitted by localized Windows PowerShell 5.1.
        install_state.pushLog("Read-Host : Windows PowerShell \xb4\xa6\xd3\xda\xb7\xc7\xbd\xbb\xbb\xa5\xc4\xa3\xca\xbd\xa1\xa3");
        // Long multi-byte UTF-8 line exceeding FixedStr's 512-byte cap must truncate on a valid codepoint boundary.
        var long_utf8: [600]u8 = undefined;
        var pos: usize = 0;
        while (pos + 3 <= long_utf8.len) : (pos += 3) {
            @memcpy(long_utf8[pos .. pos + 3], "中");
        }
        install_state.pushLog(long_utf8[0..pos]);
    }
    defer {
        install_mu.lockUncancelable(io);
        install_state = .{};
        install_mu.unlock(io);
    }

    const json = try serializeStateJsonAlloc(a, .{}, .{}, .{});
    defer a.free(json);
    try std.testing.expect(std.unicode.utf8ValidateSlice(json));
    const val = try std.json.parseFromSlice(std.json.Value, a, json, .{});
    defer val.deinit();
    const inst = val.value.object.get("install").?.object;
    try std.testing.expectEqualStrings("failed", inst.get("status").?.string);
    const logs = inst.get("logs").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), logs.len);
    for (logs) |item| {
        try std.testing.expect(std.unicode.utf8ValidateSlice(item.string));
    }
}

test "live driver log coalesces progress, preserves split UTF-8 and bounds pending streams" {
    const t = std.testing;
    install_state = .{};
    defer install_state = .{};
    install_state.status.set("running");
    for (0..max_log_lines) |_| install_state.pushLog("earlier");
    install_state.append(0, "10%\r35%\r");
    install_state.append(0, "70%\r");
    install_state.append(0, "\n\xe4\xb8");
    install_state.append(1, "warning\xff");
    install_state.append(0, "\xad");
    const json = try progressJsonAlloc(t.allocator);
    defer t.allocator.free(json);
    const val = try std.json.parseFromSlice(std.json.Value, t.allocator, json, .{});
    defer val.deinit();
    try t.expectEqual(1, val.value.object.count());
    const logs = val.value.object.get("install").?.object.get("logs").?.array.items;
    try t.expectEqual(max_log_lines, logs.len);
    try t.expectEqualStrings("earlier", logs[logs.len - 4].string);
    try t.expectEqualStrings("70%", logs[logs.len - 3].string);
    try t.expectEqualStrings("中", logs[logs.len - 2].string);
    try t.expectEqualStrings("warning�", logs[logs.len - 1].string);
}

test "driver cancellation holds the job until cleanup and cannot interrupt activation" {
    const t = std.testing;
    defer {
        install_state = .{};
        install_cancel.store(false, .release);
    }
    try t.expectError(error.InvalidParams, startInstallOrUpdate("update", "1.2.3/other", ""));
    install_state = .{ .seq = 42 };
    install_state.status.set("running");
    var args: WorkerArgs = .{ .seq = 42, .target_version = .{}, .driver_path = &.{} };
    args.appendStream(0, "13.0%");
    cancelInstall();
    args.appendStream(0, "14.0%");
    try t.expectEqualStrings("13.0%", install_state.logs[0].slice());
    try t.expectEqualStrings("Stopping the installer...", install_state.logs[1].slice());
    try t.expectEqual(0, install_state.partial[0].len);
    try t.expect(install_cancel.load(.acquire));
    try t.expectError(error.Canceled, args.beginActivation());
    try startInstallOrUpdate("update", "0.73.7", "");
    try t.expectEqual(42, install_state.seq);
    try t.expectEqualStrings("running", install_state.statusSlice());
    finishInstallJob(42, "failed", "cancelled process");
    try t.expectEqualStrings("cancelled", install_state.statusSlice());
    install_state = .{ .seq = 43 };
    install_state.status.set("running");
    install_cancel.store(false, .release);
    args.seq = 43;
    try args.beginActivation();
    cancelInstall();
    finishInstallJob(42, "failed", "stale");
    try t.expect(!install_cancel.load(.acquire) and install_state.activating);
    try t.expectEqualStrings("running", install_state.statusSlice());
}

test "clearNotify waits for in-flight finishInstallJob callback before returning" {
    const io = std.Io.Threaded.global_single_threaded.io();
    const State = struct {
        entered: std.atomic.Value(bool) = .init(false),
        release: std.atomic.Value(bool) = .init(false),
        completed: std.atomic.Value(bool) = .init(false),
        clear_done: std.atomic.Value(bool) = .init(false),
        fn onNotify(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.entered.store(true, .release);
            const t_io = std.Io.Threaded.global_single_threaded.io();
            while (!self.release.load(.acquire)) {
                t_io.sleep(.fromMilliseconds(2), .awake) catch break;
            }
            self.completed.store(true, .release);
        }
        fn workerFinish(seq: u64) void {
            finishInstallJob(seq, "succeeded", "");
        }
        fn workerClear(self: *@This()) void {
            clearNotify(self);
            self.clear_done.store(true, .release);
        }
    };

    var st: State = .{};
    const seq: u64 = blk: {
        install_mu.lockUncancelable(io);
        defer install_mu.unlock(io);
        install_state = .{};
        install_state.seq = 42;
        install_state.status.set("running");
        break :blk install_state.seq;
    };
    defer {
        clearNotify(&st);
        install_mu.lockUncancelable(io);
        install_state = .{};
        install_mu.unlock(io);
    }

    setNotify(&st, State.onNotify);
    const t_finish = try std.Thread.spawn(.{}, State.workerFinish, .{seq});
    while (!st.entered.load(.acquire)) {
        io.sleep(.fromMilliseconds(2), .awake) catch break;
    }

    const t_clear = try std.Thread.spawn(.{}, State.workerClear, .{&st});
    io.sleep(.fromMilliseconds(25), .awake) catch {};
    // clearNotify must remain blocked while onNotify is still executing.
    try std.testing.expect(!st.clear_done.load(.acquire));

    st.release.store(true, .release);
    t_finish.join();
    t_clear.join();
    try std.testing.expect(st.completed.load(.acquire));
    try std.testing.expect(st.clear_done.load(.acquire));
}

test "CUA rewriteUnixInstallerScriptAlloc rewrites hardcoded /bin/bash safely for NixOS" {
    const t = std.testing;
    const a = t.allocator;
    const sample =
        "#!/bin/bash\n" ++
        "# Usage:\n" ++
        "#   /bin/bash -c \"$(curl -fsSL https://cua.ai/driver/install.sh)\"\n" ++
        "set -euo pipefail\n" ++
        "OTHER=/usr/local/bin/bash\n" ++
        "OTHER2=/bin/bash2\n" ++
        "QUOTED=\"/bin/bash\"\n" ++
        "SINGLE='/bin/bash'\n" ++
        "MSG='see /bin/bash in docs'\n" ++
        "echo ok # /bin/bash inline comment\n" ++
        "if [[ -n \"$LOCAL_RUST_INSTALLER\" ]]; then\n" ++
        "    exec /bin/bash \"$LOCAL_RUST_INSTALLER\" \"$@\"\n" ++
        "else\n" ++
        "    exec /bin/bash -c \"$RUST_INSTALLER_SCRIPT\" cua-driver-rs-install \"$@\"\n" ++
        "fi\n";

    const nix_bash = "/nix/store/abc123-bash-5.2p37/bin/bash";
    const rw = try rewriteUnixInstallerScriptAlloc(a, sample, nix_bash);
    defer a.free(rw.content);
    try t.expectEqual(@as(usize, 5), rw.rewritten_count);
    const expected =
        "#!/nix/store/abc123-bash-5.2p37/bin/bash\n" ++
        "# Usage:\n" ++
        "#   /bin/bash -c \"$(curl -fsSL https://cua.ai/driver/install.sh)\"\n" ++
        "set -euo pipefail\n" ++
        "OTHER=/usr/local/bin/bash\n" ++
        "OTHER2=/bin/bash2\n" ++
        "QUOTED=\"/nix/store/abc123-bash-5.2p37/bin/bash\"\n" ++
        "SINGLE='/nix/store/abc123-bash-5.2p37/bin/bash'\n" ++
        "MSG='see /bin/bash in docs'\n" ++
        "echo ok # /bin/bash inline comment\n" ++
        "if [[ -n \"$LOCAL_RUST_INSTALLER\" ]]; then\n" ++
        "    exec /nix/store/abc123-bash-5.2p37/bin/bash \"$LOCAL_RUST_INSTALLER\" \"$@\"\n" ++
        "else\n" ++
        "    exec /nix/store/abc123-bash-5.2p37/bin/bash -c \"$RUST_INSTALLER_SCRIPT\" cua-driver-rs-install \"$@\"\n" ++
        "fi\n";
    try t.expectEqualStrings(expected, rw.content);

    // Paths containing spaces/quotes remain shell-safe and preserve shebang portability.
    const tricky = try rewriteUnixInstallerScriptAlloc(a, "#!/bin/bash\nBASH=\"/bin/bash\"\nexec /bin/bash -c ok\n", "/tmp/my dir/o'bash");
    defer a.free(tricky.content);
    try t.expectEqual(@as(usize, 3), tricky.rewritten_count);
    try t.expectEqualStrings("#!/usr/bin/env bash\nBASH=\"/tmp/my dir/o'bash\"\nexec '/tmp/my dir/o'\\''bash' -c ok\n", tricky.content);

    // Identity replacement is an exact no-op.
    const noop = try rewriteUnixInstallerScriptAlloc(a, sample, "/bin/bash");
    defer a.free(noop.content);
    try t.expectEqual(@as(usize, 0), noop.rewritten_count);
    try t.expectEqualStrings(sample, noop.content);

    // CRLF line endings are preserved.
    const crlf = try rewriteUnixInstallerScriptAlloc(a, "#!/bin/bash\r\nexec /bin/bash -c ok\r\n", "/run/current-system/sw/bin/bash");
    defer a.free(crlf.content);
    try t.expectEqual(@as(usize, 2), crlf.rewritten_count);
    try t.expectEqualStrings("#!/run/current-system/sw/bin/bash\r\nexec /run/current-system/sw/bin/bash -c ok\r\n", crlf.content);

    // On POSIX hosts with bash available, execute a rewritten script end-to-end.
    if (!is_windows) {
        var env = try discover.Env.initProcess(a);
        defer env.deinit();
        const dirs = try discover.searchDirsAlloc(a, &env);
        defer discover.freeDirs(a, dirs);
        if (try discover.resolveInDirsAlloc(a, "bash", dirs, null)) |real_bash| {
            defer a.free(real_bash);
            const exec_rw = try rewriteUnixInstallerScriptAlloc(a, "#!/bin/bash\nexec /bin/bash -c 'printf ok'\n", real_bash);
            defer a.free(exec_rw.content);
            const res = try runShortCmdAlloc(a, &env.map, 5000, &.{ real_bash, "-c", exec_rw.content, "cua-driver-install" }, null);
            defer a.free(res.out);
            try t.expect(res.ok);
            try t.expectEqualStrings("ok", res.out);
        }
    }
}

test "CUA buildAugmentedPathAlloc preserves order and deduplicates extra dir" {
    const t = std.testing;
    const a = t.allocator;
    const sep = if (is_windows) ";" else ":";

    const added = try buildAugmentedPathAlloc(a, &.{ "/run/current-system/sw/bin", "/usr/bin" }, "/nix/store/x/bin");
    defer a.free(added);
    const exp_added = try std.mem.join(a, sep, &.{ "/run/current-system/sw/bin", "/usr/bin", "/nix/store/x/bin" });
    defer a.free(exp_added);
    try t.expectEqualStrings(exp_added, added);

    const dedup = try buildAugmentedPathAlloc(a, &.{ "/run/current-system/sw/bin", "/usr/bin" }, "/run/current-system/sw/bin");
    defer a.free(dedup);
    const exp_dedup = try std.mem.join(a, sep, &.{ "/run/current-system/sw/bin", "/usr/bin" });
    defer a.free(exp_dedup);
    try t.expectEqualStrings(exp_dedup, dedup);
}

test "CUA install diagnostics extract actionable errors and map human-readable messages" {
    const t = std.testing;
    var st: InstallState = .{};
    st.pushLog("Starting cua-driver update...");
    st.pushLog("Downloading the cua-driver installer...");
    st.pushLog("Using bash interpreter: /run/current-system/sw/bin/bash");
    st.pushLog("############ 42.0%");
    st.pushLog("##O#-#");
    st.pushLog("cua-driver-install: line 66: /bin/bash: No such file or directory");
    st.pushLog("Exiting...");
    try t.expectEqualStrings("cua-driver-install: line 66: /bin/bash: No such file or directory", st.lastDiagnosticLine());

    try t.expectEqualStrings("custom diagnostic", formatInstallError(error.CommandFailed, "custom diagnostic"));
    try t.expect(std.mem.indexOf(u8, formatInstallError(error.BashNotFound, ""), "bash") != null);
    try t.expect(std.mem.indexOf(u8, formatInstallError(error.DownloadFailed, ""), "download") != null);
    try t.expect(std.mem.indexOf(u8, formatInstallError(error.DriverNotFound, ""), "cua-driver") != null);
    try t.expect(std.mem.indexOf(u8, formatInstallError(error.VerificationFailed, ""), "verified") != null);

    // finishInstallJob must not duplicate the final log line when already logged.
    const io = std.Io.Threaded.global_single_threaded.io();
    {
        install_mu.lockUncancelable(io);
        defer install_mu.unlock(io);
        install_state = .{ .seq = 99 };
        install_state.status.set("running");
        install_state.pushLog("Failed to download cua-driver installer: HTTP 503");
    }
    defer {
        install_mu.lockUncancelable(io);
        install_state = .{};
        install_mu.unlock(io);
    }
    finishInstallJob(99, "failed", "Failed to download cua-driver installer: HTTP 503");
    try t.expectEqual(@as(usize, 1), install_state.log_count);
    try t.expectEqualStrings("Failed to download cua-driver installer: HTTP 503", install_state.err_msg.slice());
}

test {
    _ = @import("driver_mcp.zig");
    if (is_macos) _ = @import("mac_install.zig");
}
