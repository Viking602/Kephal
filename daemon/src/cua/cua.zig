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
    cancel_requested: bool = false,

    fn statusSlice(self: *const InstallState) []const u8 {
        const s = self.status.slice();
        return if (s.len > 0) s else "idle";
    }

    fn pushLog(self: *InstallState, raw: []const u8) void {
        const line = std.mem.trimEnd(u8, raw, " \t\r\n");
        if (std.mem.trim(u8, line, " \t").len == 0) return;
        if (self.log_count < max_log_lines) {
            self.logs[self.log_count].set(line);
            self.log_count += 1;
        } else {
            for (0..max_log_lines - 1) |i| self.logs[i] = self.logs[i + 1];
            self.logs[max_log_lines - 1].set(line);
        }
    }
};

var update_mu: std.Io.Mutex = .init;
var update_cache: UpdateCache = .{};

var install_mu: std.Io.Mutex = .init;
var install_state: InstallState = .{};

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

// ── Tool Catalog ─────────────────────────────────────────────────────────────

pub fn fullToolCatalogJson() []const u8 {
    return assets.cua_schemas_json;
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

fn runShortCmdAlloc(a: Allocator, env_map: *const std.process.Environ.Map, timeout_ms: i64, argv: []const []const u8) !struct { ok: bool, out: []u8 } {
    const io = @import("../workspace/workspace.zig").sharedProcIo();

    const timeout: std.Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(timeout_ms), .clock = .awake } };
    const run = std.process.run(a, io, .{
        .argv = argv,
        .environ_map = env_map,
        .stdout_limit = .limited(256 << 10),
        .stderr_limit = .limited(256 << 10),
        .timeout = timeout.toDeadline(io),
        .create_no_window = true,
    }) catch |err| {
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

fn probeStatusInArena(a: Allocator, override_path: []const u8, env: *const discover.Env) !DriverStatus {
    var st = DriverStatus{
        .permission_state = defaultPermissionState(),
    };
    const res = try resolveDriverWithEnvAlloc(a, override_path, env);
    if (res.app_bundle_path) |ab| st.app_bundle_path = ab;
    const bin = res.binary_path orelse return st;
    st.installed = true;
    st.binary_path = bin;

    // 1. Version (`cua-driver --version`, 3s timeout)
    const ver_run = try runShortCmdAlloc(a, &env.map, 3_000, &.{ bin, "--version" });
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
    const st_run = try runShortCmdAlloc(a, &env.map, 3_000, &.{ bin, "status" });
    const ds = parseDaemonStatusText(st_run.out);
    st.daemon_running = ds.running;
    st.daemon_pid = ds.pid;

    // 3. macOS permission probe
    if (is_macos) {
        const perm_run = try runShortCmdAlloc(a, &env.map, 10_000, &.{ bin, "permissions", "status", "--json" });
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

fn checkUpdateInArena(a: Allocator, current_version: []const u8, force: bool, allow_network: bool) !UpdateInfo {
    const cached = try readCachedUpdateInfo(a, current_version);
    if (!force and (cached.fresh or !allow_network)) return cached.info;
    if (!allow_network) return cached.info;

    const io = std.Io.Threaded.global_single_threaded.io();
    const now_ms = std.Io.Clock.awake.now(io).toMilliseconds();

    var info = UpdateInfo{ .current_version = current_version };
    const resp = http.fetch(a, .{
        .method = "GET",
        .url = cua_published_version_url,
        .timeout_ms = 10_000,
        .max_body_bytes = 4096,
    }) catch |err| {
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
        if (http.fetch(a, .{ .method = "HEAD", .url = asset_url, .timeout_ms = 8_000, .max_body_bytes = 1024 })) |hresp| {
            // Only 404/410 indicate the release asset has not been published yet;
            // transient 5xx / 429 / 403 / 405 responses from proxies or CDNs must
            // not hide a legitimately newer published version.
            if (hresp.status == 404 or hresp.status == 410) {
                info.err_msg = try std.fmt.allocPrint(a, "Release asset {s} not yet available (HTTP {d})", .{ asset_name, hresp.status });
            }
        } else |_| {}
    }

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
};

fn installWorkerMain(args: WorkerArgs) void {
    const a = std.heap.page_allocator;
    const io = std.Io.Threaded.global_single_threaded.io();

    var env = discover.Env.initProcess(a) catch {
        finishInstallJob(args.seq, "failed", "Failed to initialize process environment");
        return;
    };
    defer env.deinit();
    env.map.put("CUA_DRIVER_NO_MODIFY_PATH", "1") catch {};
    env.map.put("CUA_DRIVER_RS_NO_MODIFY_PATH", "1") catch {};
    env.map.put("CUA_DRIVER_NO_CONNECT", "1") catch {};
    env.map.put("CUA_DRIVER_NO_TEST", "1") catch {};
    const tv = args.target_version.slice();
    if (tv.len > 0) env.map.put("CUA_DRIVER_RS_VERSION", tv) catch {};

    // On Windows, force UTF-8 console output (avoiding GBK/OEM bytes on localized Windows)
    // and stub `Read-Host` to return 'n' so upstream `Repair-CuaDriverStaleDaemon` never
    // crashes with PSInvalidOperationException under `-NonInteractive`.
    const win_ps_cmd =
        "[Console]::OutputEncoding=[System.Text.Encoding]::UTF8;" ++
        "$OutputEncoding=[System.Text.Encoding]::UTF8;" ++
        "function global:Read-Host { param([string]$Prompt) if ($Prompt) { Write-Host $Prompt }; return 'n' };" ++
        "irm " ++ cua_win_install_url ++ " | iex";
    const argv: []const []const u8 = if (is_windows)
        &.{ "powershell.exe", "-NoProfile", "-NonInteractive", "-WindowStyle", "Hidden", "-ExecutionPolicy", "Bypass", "-Command", win_ps_cmd }
    else
        &.{ "bash", "-c", "curl -fsSL " ++ cua_unix_install_url ++ " | bash" };

    const tio = @import("../workspace/workspace.zig").sharedProcIo();
    const timeout: std.Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(5 * 60 * 1000), .clock = .awake } };

    const run = std.process.run(a, tio, .{
        .argv = argv,
        .environ_map = &env.map,
        .stdout_limit = .limited(512 << 10),
        .stderr_limit = .limited(512 << 10),
        .timeout = timeout.toDeadline(tio),
        .create_no_window = true,
    }) catch |err| {
        finishInstallJob(args.seq, "failed", @errorName(err));
        return;
    };
    defer a.free(run.stdout);
    defer a.free(run.stderr);

    {
        install_mu.lockUncancelable(io);
        if (install_state.seq == args.seq) {
            var it1 = std.mem.splitScalar(u8, run.stdout, '\n');
            while (it1.next()) |line| install_state.pushLog(line);
            var it2 = std.mem.splitScalar(u8, run.stderr, '\n');
            while (it2.next()) |line| install_state.pushLog(line);
        }
        install_mu.unlock(io);
    }

    const code: u32 = switch (run.term) {
        .exited => |c| c,
        else => 255,
    };
    if (code == 0) {
        invalidateUpdateCache();
        finishInstallJob(args.seq, "succeeded", "");
    } else {
        finishInstallJob(args.seq, "failed", "Installer exited with non-zero status");
    }
}

fn finishInstallJob(seq: u64, status: []const u8, err_msg: []const u8) void {
    const io = std.Io.Threaded.global_single_threaded.io();
    var cb_ctx: ?*anyopaque = null;
    var cb_fn: ?NotifyFn = null;
    {
        install_mu.lockUncancelable(io);
        defer install_mu.unlock(io);
        if (install_state.seq != seq) return;
        if (install_state.cancel_requested) {
            install_state.status.set("cancelled");
            install_state.err_msg.set("Cancelled by user");
        } else {
            install_state.status.set(status);
            install_state.err_msg.set(err_msg);
            if (std.mem.eql(u8, status, "succeeded")) {
                install_state.pushLog("cua-driver installation completed.");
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

pub fn startInstallOrUpdate(action: []const u8, target_version: []const u8) void {
    const io = std.Io.Threaded.global_single_threaded.io();
    var wargs: WorkerArgs = .{ .seq = 0, .target_version = .{} };
    {
        install_mu.lockUncancelable(io);
        defer install_mu.unlock(io);
        if (std.mem.eql(u8, install_state.statusSlice(), "running")) return;
        install_state.seq += 1;
        wargs.seq = install_state.seq;
        const act = if (std.mem.eql(u8, action, "update")) "update" else "install";
        var id_buf: [64]u8 = undefined;
        const id_s = std.fmt.bufPrint(&id_buf, "cua-job-{d}", .{install_state.seq}) catch "cua-job";
        install_state.id.set(id_s);
        install_state.action.set(act);
        install_state.status.set("running");
        install_state.target_version.set(std.mem.trim(u8, target_version, " \t\r\n"));
        install_state.err_msg.clear();
        install_state.log_count = 0;
        install_state.cancel_requested = false;
        var msg_buf: [96]u8 = undefined;
        const msg = std.fmt.bufPrint(&msg_buf, "Starting cua-driver {s}...", .{act}) catch "Starting...";
        install_state.pushLog(msg);
        wargs.target_version = install_state.target_version;
    }

    if (std.Thread.spawn(.{}, installWorkerMain, .{wargs})) |th| {
        th.detach();
    } else |_| {
        finishInstallJob(wargs.seq, "failed", "Failed to spawn installer thread");
    }
}

pub fn cancelInstall() void {
    const io = std.Io.Threaded.global_single_threaded.io();
    install_mu.lockUncancelable(io);
    defer install_mu.unlock(io);
    if (std.mem.eql(u8, install_state.statusSlice(), "running")) {
        install_state.cancel_requested = true;
        install_state.status.set("cancelled");
        install_state.err_msg.set("Cancelled by user");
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

    // install
    try rb.fieldKey(out_alloc, &top_f, "install");
    const io = std.Io.Threaded.global_single_threaded.io();
    install_mu.lockUncancelable(io);
    defer install_mu.unlock(io);
    var jf = true;
    try rb.beginObject(out_alloc);
    if (install_state.id.len > 0) try rb.fieldString(out_alloc, &jf, "id", install_state.id.slice());
    if (install_state.action.len > 0) try rb.fieldString(out_alloc, &jf, "action", install_state.action.slice());
    try rb.fieldString(out_alloc, &jf, "status", install_state.statusSlice());
    if (install_state.target_version.len > 0) try rb.fieldString(out_alloc, &jf, "target_version", install_state.target_version.slice());
    if (install_state.err_msg.len > 0) try rb.fieldString(out_alloc, &jf, "error", install_state.err_msg.slice());
    if (install_state.log_count > 0) {
        try rb.fieldKey(out_alloc, &jf, "logs");
        try rb.beginArray(out_alloc);
        for (install_state.logs[0..install_state.log_count], 0..) |*ln, idx| {
            if (idx > 0) try rb.appendByte(out_alloc, ',');
            try rb.appendQuoted(out_alloc, ln.slice());
        }
        try rb.endArray(out_alloc);
    }
    try rb.endObject(out_alloc);

    try rb.endObject(out_alloc);
    return rb.buf.toOwnedSlice(out_alloc);
}

/// Returns full `ComputerState` JSON (probing local driver & daemon + cached update info).
pub fn stateJsonAlloc(out_alloc: Allocator, cfg: ComputerUseConfig) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(out_alloc);
    defer arena.deinit();
    const a = arena.allocator();

    var env = try discover.Env.initProcess(a);
    defer env.deinit();

    const drv = try probeStatusInArena(a, cfg.driver_path, &env);
    const upd = (try readCachedUpdateInfo(a, drv.version)).info;
    return serializeStateJsonAlloc(out_alloc, cfg, drv, upd);
}

/// Checks GitHub for latest `cua-driver` release (10-min cache unless `force`), then returns full `ComputerState` JSON.
pub fn checkUpdateStateJsonAlloc(out_alloc: Allocator, cfg: ComputerUseConfig, force: bool) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(out_alloc);
    defer arena.deinit();
    const a = arena.allocator();

    var env = try discover.Env.initProcess(a);
    defer env.deinit();

    const drv = try probeStatusInArena(a, cfg.driver_path, &env);
    const allow_net = force or !cfg.disable_auto_check;
    const upd = try checkUpdateInArena(a, drv.version, force, allow_net);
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
        if (probeStatusInArena(aa, cfg.driver_path, &env)) |drv| {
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
    const all = fullToolCatalogJson();
    try std.testing.expect(all.len > 10_000);

    const status = try statusJsonAlloc(a, true, "");
    defer a.free(status);
    const parsed = try shared.protocol.parse(shared.protocol.ComputerStatusState, a, status);
    defer parsed.deinit();
    try std.testing.expect(parsed.value.config.enabled);
    try std.testing.expectEqualStrings("idle", parsed.value.install.status);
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

test {
    _ = @import("driver_mcp.zig");
}
