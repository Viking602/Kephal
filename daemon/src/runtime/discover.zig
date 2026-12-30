//! Runtime CLI discovery + probing (`probe` RPC), ported from Go
//! `internal/platform.ResolveExecutable` / `FreshPathDirs` and the per-adapter `Probe`.
//!
//! - Reads the process environment as WTF-16 on Windows (case-insensitive keys) instead of
//!   `getenv("HOME")`, which does not exist on Windows.
//! - Searches PATH, the live Windows User/System registry PATH (so freshly installed CLIs are
//!   found without restarting), and well-known agent install folders (npm global shims,
//!   `~/.local/bin`, Codex/Claude/AGY/Pi install dirs, WinGet links, Homebrew ...).
//! - On Windows a native `<name>.exe` always wins over `.cmd`/`.bat` shims; PATHEXT entries
//!   that cannot be spawned directly (`.ps1`, `.js`, `.vbs` ...) are ignored.
//! - Each found CLI is verified with `<cli> --version` (bounded by a timeout) and reported in
//!   the Go `agent.Info` JSON shape the GUI decodes as `RuntimeInfo`.
const std = @import("std");
const builtin = @import("builtin");
const shared = @import("shared");
const version_check = @import("version.zig");
const auth_probe = @import("auth.zig");
const command = @import("command_process.zig");
const build_info = @import("../build_info.zig");
const provider_catalog = @import("../providers/catalog.zig");
const workspace = @import("../workspace/workspace.zig");
const opencode = @import("opencode.zig");
const preview = @import("preview.zig");
const effort_levels = @import("effort.zig");
const processes = @import("thread_lock.zig");
const Allocator = std.mem.Allocator;

const is_windows = builtin.os.tag == .windows;

pub const RuntimeSpec = struct {
    id: []const u8,
    name: []const u8,
    /// Bare executable names tried in order (Go `defaultCandidates`).
    candidates: []const []const u8,
    /// Static capability map (JSON object) mirroring the Go adapters.
    capabilities: []const u8,
    diagnostic: []const u8 = "CLI detected.",
    /// Environment variable that names the executable. It takes effect when
    /// `settings.runtimes.<id>.executable` is empty. Empty means none.
    env_override: []const u8 = "",
    /// Arguments that make the CLI print one model id per line (for example
    /// `opencode models`). Empty means the probe lists no models this way.
    models_argv: []const []const u8 = &.{},
    /// Sets the profile environment (config, data, and cache directories) of a child
    /// process of this runtime. Null means the child keeps the parent environment.
    profile_env: ?*const fn (Allocator, std.Io, []const u8, *std.process.Environ.Map) anyerror!void = null,
};

pub const runtime_specs = [_]RuntimeSpec{
    .{
        .id = "agy",
        .name = "AGY",
        .candidates = &.{"agy"},
        .capabilities = "{\"approval\":{\"State\":\"supported\",\"Reason\":\"\"},\"bypass\":{\"State\":\"supported\",\"Reason\":\"\"},\"interrupt\":{\"State\":\"supported\",\"Reason\":\"Sends ACP session/cancel and waits for the turn to stop.\"},\"queue\":{\"State\":\"host_managed\",\"Reason\":\"\"},\"reasoning\":{\"State\":\"supported\",\"Reason\":\"\"},\"resume\":{\"State\":\"supported\",\"Reason\":\"\"},\"steer\":{\"State\":\"supported\",\"Reason\":\"Injects mid-turn guidance via concurrent ACP session/prompt without cancelling the active turn.\"},\"stream\":{\"State\":\"supported\",\"Reason\":\"\"}}",
        .diagnostic = "CLI detected. Supports supervised, auto-accept edits, auto, and full-access modes.",
    },
    .{
        .id = "claude",
        .name = "Claude Code",
        .candidates = &.{"claude"},
        .capabilities = "{\"approval\":{\"State\":\"unsupported\",\"Reason\":\"Supports supervised plan, auto-accept edits, auto, and full-access modes.\"},\"bypass\":{\"State\":\"supported\",\"Reason\":\"\"},\"interrupt\":{\"State\":\"host_managed\",\"Reason\":\"Stops the managed process and waits for exit.\"},\"queue\":{\"State\":\"host_managed\",\"Reason\":\"\"},\"resume\":{\"State\":\"supported\",\"Reason\":\"\"},\"steer\":{\"State\":\"supported\",\"Reason\":\"Claude Code stream-json interrupt and user message\"},\"stream\":{\"State\":\"supported\",\"Reason\":\"\"}}",
        .diagnostic = "CLI detected. Supports supervised plan, auto-accept edits, auto, and full-access modes.",
    },
    .{
        .id = "codex",
        .name = "Codex",
        .candidates = &.{"codex"},
        .capabilities = "{\"approval\":{\"State\":\"supported\",\"Reason\":\"\"},\"bypass\":{\"State\":\"supported\",\"Reason\":\"\"},\"interrupt\":{\"State\":\"supported\",\"Reason\":\"\"},\"queue\":{\"State\":\"host_managed\",\"Reason\":\"\"},\"resume\":{\"State\":\"supported\",\"Reason\":\"\"},\"steer\":{\"State\":\"supported\",\"Reason\":\"\"},\"stream\":{\"State\":\"supported\",\"Reason\":\"\"}}",
    },
    .{
        .id = "dim",
        .name = "DimAgent",
        .candidates = &.{ "dima", "dimcode", "dim-nightly", "dimn", "dim", "dim-app-server" },
        .capabilities = "{\"approval\":{\"State\":\"supported\",\"Reason\":\"\"},\"bypass\":{\"State\":\"supported\",\"Reason\":\"\"},\"interrupt\":{\"State\":\"supported\",\"Reason\":\"\"},\"queue\":{\"State\":\"host_managed\",\"Reason\":\"\"},\"resume\":{\"State\":\"supported\",\"Reason\":\"\"},\"steer\":{\"State\":\"supported\",\"Reason\":\"\"},\"stream\":{\"State\":\"supported\",\"Reason\":\"\"}}",
    },
    .{
        .id = "pi",
        .name = "Pi",
        .candidates = &.{"pi"},
        .capabilities = "{\"approvals\":{\"State\":\"supported\",\"Reason\":\"Extension UI confirm/select/input dialogs\"},\"multiProvider\":{\"State\":\"supported\",\"Reason\":\"Multi-provider model catalog via pi-ai\"},\"steer\":{\"State\":\"supported\",\"Reason\":\"Native mid-turn steer RPC command\"},\"stream\":{\"State\":\"supported\",\"Reason\":\"Pi headless JSONL RPC streaming\"},\"thinking\":{\"State\":\"supported\",\"Reason\":\"Thinking deltas and set_thinking_level RPC\"}}",
    },
    .{
        .id = "opencode",
        .name = "OpenCode 2",
        .candidates = &.{ "opencode2", "opencode" },
        .env_override = "KEPHAL_OPENCODE",
        .models_argv = &.{ "models", "--standalone" },
        .profile_env = opencode.applyProfileEnv,
        .capabilities = "{\"approval\":{\"State\":\"supported\",\"Reason\":\"permission.asked\"},\"bypass\":{\"State\":\"supported\",\"Reason\":\"full-access answers permission requests automatically\"},\"interrupt\":{\"State\":\"supported\",\"Reason\":\"OpenCode 2 session interrupt\"},\"queue\":{\"State\":\"host_managed\",\"Reason\":\"\"},\"resume\":{\"State\":\"supported\",\"Reason\":\"OpenCode 2 session ID\"},\"steer\":{\"State\":\"supported\",\"Reason\":\"OpenCode 2 session inbox steering before the next model call\"},\"stream\":{\"State\":\"supported\",\"Reason\":\"OpenCode 2 serve SSE\"}}",
    },
};

pub fn findSpec(id: []const u8) ?*const RuntimeSpec {
    for (&runtime_specs) |*s| {
        if (std.mem.eql(u8, s.id, id)) return s;
    }
    return null;
}

// ── Environment ──────────────────────────────────────────────────────────────

/// Snapshot of the process environment. On Windows keys are case-insensitive and values are
/// decoded from the native WTF-16 block (so non-ASCII user profile paths survive).
pub const Env = struct {
    map: std.process.Environ.Map,
    /// Limit discovery to the supplied PATH for isolated fixtures.
    path_only: bool = false,
    /// Also consult the live Windows User/System registry PATH (disabled for hermetic tests).
    use_registry: bool = true,
    /// Also query upstream release endpoints for `LatestVersion` / `UpdateAvailable` (disabled for hermetic tests).
    probe_network: bool = true,
    /// Also invoke per-runtime auth status CLIs during probe (disabled for hermetic tests without real CLIs).
    probe_auth_cli: bool = true,
    cancel: command.Cancel = null,

    pub fn initProcess(a: Allocator) !Env {
        const map = try (std.process.Environ{
            .block = if (is_windows) .global else .{ .slice = std.mem.span(std.c.environ) },
        }).createMap(a);
        return .{ .map = map };
    }

    pub fn initEmpty(a: Allocator) Env {
        return .{
            .map = std.process.Environ.Map.init(a),
            .use_registry = false,
            .probe_network = false,
            .probe_auth_cli = false,
        };
    }

    pub fn deinit(self: *Env) void {
        self.map.deinit();
    }

    pub fn get(self: *const Env, key: []const u8) ?[]const u8 {
        const v = self.map.get(key) orelse return null;
        const t = std.mem.trim(u8, v, " \t\r\n");
        return if (t.len == 0) null else t;
    }
};

const list_sep: u8 = if (is_windows) ';' else ':';

fn eqlPath(x: []const u8, y: []const u8) bool {
    const xt = std.mem.trimEnd(u8, x, "/\\");
    const yt = std.mem.trimEnd(u8, y, "/\\");
    return if (is_windows) std.ascii.eqlIgnoreCase(xt, yt) else std.mem.eql(u8, xt, yt);
}

fn appendDir(a: Allocator, dirs: *std.ArrayList([]u8), raw: []const u8) !void {
    var d = std.mem.trim(u8, raw, " \t\r\n");
    if (d.len >= 2 and d[0] == '"' and d[d.len - 1] == '"') d = d[1 .. d.len - 1];
    if (d.len == 0) return;
    for (dirs.items) |existing| {
        if (eqlPath(existing, d)) return;
    }
    const owned = try a.dupe(u8, d);
    errdefer a.free(owned);
    try dirs.append(a, owned);
}

fn appendPathList(a: Allocator, dirs: *std.ArrayList([]u8), list: []const u8) !void {
    var it = std.mem.splitScalar(u8, list, list_sep);
    while (it.next()) |d| try appendDir(a, dirs, d);
}

fn appendJoined(a: Allocator, dirs: *std.ArrayList([]u8), base: ?[]const u8, parts: []const []const u8) !void {
    const b = base orelse return;
    var buf: std.ArrayList([]const u8) = .empty;
    defer buf.deinit(a);
    try buf.append(a, b);
    try buf.appendSlice(a, parts);
    const joined = try std.fs.path.join(a, buf.items);
    defer a.free(joined);
    try appendDir(a, dirs, joined);
}

pub fn freeDirs(a: Allocator, dirs: [][]u8) void {
    for (dirs) |d| a.free(d);
    a.free(dirs);
}

/// PATH + live registry PATH (Windows) + well-known agent CLI install folders, deduplicated.
pub fn searchDirsAlloc(a: Allocator, env: *const Env) ![][]u8 {
    var dirs: std.ArrayList([]u8) = .empty;
    errdefer {
        for (dirs.items) |d| a.free(d);
        dirs.deinit(a);
    }
    if (env.get("PATH")) |p| try appendPathList(a, &dirs, p);
    if (env.path_only) return dirs.toOwnedSlice(a);

    if (is_windows and env.use_registry) {
        if (registryPathAlloc(a, std.os.windows.HKEY_CURRENT_USER, "Environment")) |v| {
            defer a.free(v);
            try appendPathList(a, &dirs, v);
        }
        if (registryPathAlloc(a, std.os.windows.HKEY_LOCAL_MACHINE, "SYSTEM\\CurrentControlSet\\Control\\Session Manager\\Environment")) |v| {
            defer a.free(v);
            try appendPathList(a, &dirs, v);
        }
    }
    if (is_windows) {
        const home = env.get("USERPROFILE") orelse env.get("HOME");
        const local = env.get("LOCALAPPDATA");
        const roaming = env.get("APPDATA");
        try appendJoined(a, &dirs, roaming, &.{"npm"});
        try appendJoined(a, &dirs, home, &.{ ".local", "bin" });
        try appendJoined(a, &dirs, home, &.{ ".opencode", "bin" });
        try appendJoined(a, &dirs, home, &.{ ".antigravity", "bin" });
        try appendJoined(a, &dirs, home, &.{ ".gemini", "antigravity-cli", "bin" });
        try appendJoined(a, &dirs, home, &.{ ".pi", "agent", "bin" });
        try appendJoined(a, &dirs, home, &.{ ".claude", "local" });
        try appendJoined(a, &dirs, home, &.{ ".bun", "bin" });
        try appendJoined(a, &dirs, home, &.{ ".cargo", "bin" });
        try appendJoined(a, &dirs, home, &.{ "scoop", "shims" });
        try appendJoined(a, &dirs, local, &.{ "Programs", "OpenAI", "Codex", "bin" });
        try appendJoined(a, &dirs, local, &.{ "Programs", "Claude" });
        try appendJoined(a, &dirs, local, &.{ "Programs", "Antigravity", "bin" });
        try appendJoined(a, &dirs, local, &.{ "antigravity", "bin" });
        try appendJoined(a, &dirs, local, &.{ "agy", "bin" });
        try appendJoined(a, &dirs, local, &.{"pnpm"});
        try appendJoined(a, &dirs, local, &.{ "Microsoft", "WinGet", "Links" });
    } else {
        const home = env.get("HOME");
        try appendJoined(a, &dirs, home, &.{ ".local", "bin" });
        try appendJoined(a, &dirs, home, &.{ ".opencode", "bin" });
        try appendJoined(a, &dirs, home, &.{ ".npm-global", "bin" });
        try appendJoined(a, &dirs, home, &.{ ".bun", "bin" });
        try appendJoined(a, &dirs, home, &.{ ".cargo", "bin" });
        try appendJoined(a, &dirs, home, &.{ ".antigravity", "bin" });
        try appendJoined(a, &dirs, home, &.{ ".gemini", "antigravity-cli", "bin" });
        try appendJoined(a, &dirs, home, &.{ ".pi", "agent", "bin" });
        try appendJoined(a, &dirs, home, &.{ ".claude", "local" });
        try appendJoined(a, &dirs, home, &.{"bin"});
        for ([_][]const u8{ "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin" }) |d| try appendDir(a, &dirs, d);
        for ([_][]const u8{ "/run/current-system/sw/bin", "/nix/var/nix/profiles/default/bin" }) |d| try appendDir(a, &dirs, d);
        try appendJoined(a, &dirs, home, &.{ ".nix-profile", "bin" });
        if (env.get("USER") orelse env.get("LOGNAME")) |user| {
            if (user.len > 0 and std.mem.indexOfScalar(u8, user, '/') == null and !std.mem.eql(u8, user, ".") and !std.mem.eql(u8, user, "..")) {
                const per_user = try std.fmt.allocPrint(a, "/etc/profiles/per-user/{s}/bin", .{user});
                defer a.free(per_user);
                try appendDir(a, &dirs, per_user);
            }
        }
        try appendDir(a, &dirs, "/run/current-system/profile/bin");
        try appendJoined(a, &dirs, home, &.{ ".guix-profile", "bin" });
    }
    return dirs.toOwnedSlice(a);
}

extern "advapi32" fn RegGetValueW(
    hkey: std.os.windows.HKEY,
    lpSubKey: ?[*:0]const u16,
    lpValue: ?[*:0]const u16,
    dwFlags: u32,
    pdwType: ?*u32,
    pvData: ?*anyopaque,
    pcbData: ?*u32,
) callconv(.winapi) i32;

/// Reads (and expands) a `Path` REG_SZ / REG_EXPAND_SZ value. Returns null on any failure.
fn registryPathAlloc(a: Allocator, root: std.os.windows.HKEY, comptime sub_key: []const u8) ?[]u8 {
    if (!is_windows) return null;
    const sub_w = std.unicode.utf8ToUtf16LeStringLiteral(sub_key);
    const val_w = std.unicode.utf8ToUtf16LeStringLiteral("Path");
    const flags: u32 = 0x00000002 | 0x00000004; // RRF_RT_REG_SZ | RRF_RT_REG_EXPAND_SZ (auto-expanded)
    var cb: u32 = 0;
    if (RegGetValueW(root, sub_w, val_w, flags, null, null, &cb) != 0 or cb < 2) return null;
    const buf = a.alloc(u16, cb / 2 + 2) catch return null;
    defer a.free(buf);
    var cb2: u32 = @intCast(buf.len * 2);
    if (RegGetValueW(root, sub_w, val_w, flags, null, buf.ptr, &cb2) != 0) return null;
    // For REG_EXPAND_SZ the returned byte count can include unused space
    // after the terminator when the expanded value is shorter than the source.
    const value = std.mem.sliceTo(buf[0..@min(cb2 / 2, buf.len)], 0);
    return std.unicode.wtf16LeToWtf8Alloc(a, value) catch null;
}

// ── Executable resolution ────────────────────────────────────────────────────

fn isRegularFile(path: []const u8) bool {
    const io = std.Io.Threaded.global_single_threaded.io();
    const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    if (st.kind != .file) return false;
    if (!is_windows) {
        std.Io.Dir.cwd().access(io, path, .{ .execute = true }) catch return false;
    }
    return true;
}

/// Extensions that CreateProcess (via Zig's spawn) can launch directly, in PATHEXT order.
/// `.exe` is handled separately (always preferred).
fn spawnableExtsAlloc(a: Allocator, pathext: ?[]const u8) ![][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(a);
    const list = pathext orelse ".COM;.EXE;.BAT;.CMD";
    var it = std.mem.splitScalar(u8, list, ';');
    while (it.next()) |raw| {
        const e = std.mem.trim(u8, raw, " \t");
        inline for (.{ ".com", ".cmd", ".bat" }) |ok| {
            if (std.ascii.eqlIgnoreCase(e, ok)) {
                var dup = false;
                for (out.items) |x| {
                    if (std.mem.eql(u8, x, ok)) dup = true;
                }
                if (!dup) try out.append(a, ok);
            }
        }
    }
    // Always accept npm-style `.cmd` shims even with an unusual PATHEXT.
    for ([_][]const u8{ ".cmd", ".bat" }) |e| {
        var have = false;
        for (out.items) |x| {
            if (std.mem.eql(u8, x, e)) have = true;
        }
        if (!have) try out.append(a, e);
    }
    return out.toOwnedSlice(a);
}

fn hasSpawnableExt(name: []const u8) bool {
    const ext = std.fs.path.extension(name);
    inline for (.{ ".exe", ".com", ".cmd", ".bat" }) |ok| {
        if (std.ascii.eqlIgnoreCase(ext, ok)) return true;
    }
    return false;
}

/// Resolve `name` against explicit search `dirs`. Explicit paths (containing a separator)
/// are checked directly. Returns an owned absolute-or-as-given path, or null.
pub fn resolveInDirsAlloc(a: Allocator, name_in: []const u8, dirs: []const []const u8, pathext: ?[]const u8) !?[]u8 {
    const name = std.mem.trim(u8, name_in, " \t\r\n\"");
    if (name.len == 0) return null;
    const has_sep = std.mem.indexOfAny(u8, name, if (is_windows) "/\\" else "/") != null;

    if (!is_windows) {
        if (has_sep) return if (isRegularFile(name)) try a.dupe(u8, name) else null;
        for (dirs) |d| {
            const cand = try std.fs.path.join(a, &.{ d, name });
            if (isRegularFile(cand)) return cand;
            a.free(cand);
        }
        return null;
    }

    const exts = try spawnableExtsAlloc(a, pathext);
    defer a.free(exts);

    if (has_sep) {
        if (hasSpawnableExt(name)) return if (isRegularFile(name)) try a.dupe(u8, name) else null;
        const exe = try std.fmt.allocPrint(a, "{s}.exe", .{name});
        if (isRegularFile(exe)) return exe;
        a.free(exe);
        for (exts) |e| {
            const cand = try std.fmt.allocPrint(a, "{s}{s}", .{ name, e });
            if (isRegularFile(cand)) return cand;
            a.free(cand);
        }
        return null;
    }

    if (hasSpawnableExt(name)) {
        for (dirs) |d| {
            const cand = try std.fs.path.join(a, &.{ d, name });
            if (isRegularFile(cand)) return cand;
            a.free(cand);
        }
        return null;
    }

    // Pass 1: a native `<name>.exe` anywhere wins over shims earlier in PATH.
    const exe_name = try std.fmt.allocPrint(a, "{s}.exe", .{name});
    defer a.free(exe_name);
    for (dirs) |d| {
        const cand = try std.fs.path.join(a, &.{ d, exe_name });
        if (isRegularFile(cand)) return cand;
        a.free(cand);
    }
    // Pass 2: directly spawnable shims (`.cmd`/`.bat`/`.com`) in PATH order.
    for (dirs) |d| {
        for (exts) |e| {
            const file = try std.fmt.allocPrint(a, "{s}{s}", .{ name, e });
            defer a.free(file);
            const cand = try std.fs.path.join(a, &.{ d, file });
            if (isRegularFile(cand)) return cand;
            a.free(cand);
        }
    }
    return null;
}

pub fn resolveRuntimeAlloc(a: Allocator, data_dir: []const u8, spec: *const RuntimeSpec, configured: []const u8, dirs: []const []const u8, pathext: ?[]const u8) !?[]u8 {
    const cfg = std.mem.trim(u8, configured, " \t\r\n");
    if (cfg.len > 0) return resolveInDirsAlloc(a, cfg, dirs, pathext);
    if (try @import("native_cli.zig").activePathAlloc(a, data_dir, spec.id)) |path| return path;
    for (spec.candidates) |c| {
        if (try resolveInDirsAlloc(a, c, dirs, pathext)) |p| return p;
    }
    return null;
}

pub fn findRuntimeExecutableAlloc(a: Allocator, data_dir: []const u8, spec: *const RuntimeSpec) !?[]u8 {
    var env = try Env.initProcess(a);
    defer env.deinit();
    const dirs = try searchDirsAlloc(a, &env);
    defer freeDirs(a, dirs);
    if (env.get("KEPHAL_TEST_RUNTIME_DIR")) |dir| return resolveRuntimeAlloc(a, "", spec, "", &.{dir}, env.get("PATHEXT"));
    return resolveRuntimeAlloc(a, data_dir, spec, envOverrideExecutable(&env, spec), dirs, env.get("PATHEXT"));
}

fn prepareChildEnv(a: Allocator, map: *std.process.Environ.Map, dirs: []const []const u8) !void {
    const joined = try std.mem.join(a, &.{list_sep}, dirs);
    defer a.free(joined);
    try map.put("PATH", joined);
    // Version checks and title generation also launch CLIs outside the status probe.
    if (is_windows) try map.put("AGY_CLI_DISABLE_AUTO_UPDATE", "true");
    try @import("command_output.zig").prepareEnv(map);
}

/// A wrapper found through npm, Homebrew or the Windows registry can rely on a
/// sibling interpreter. Use the same search path for discovery and execution.
pub fn childEnvAlloc(a: Allocator) !std.process.Environ.Map {
    var env = try Env.initProcess(a);
    errdefer env.deinit();
    const dirs = try searchDirsAlloc(a, &env);
    defer freeDirs(a, dirs);
    try prepareChildEnv(a, &env.map, dirs);
    try @import("../net/proxy.zig").applyCurrentToEnv(&env.map);
    return env.map;
}

// ── Probing ──────────────────────────────────────────────────────────────────

pub const ProbeResult = struct {
    path: []u8 = &.{},
    version: []u8 = &.{},
    latest_version: []u8 = &.{},
    update_available: bool = false,
    account: ?auth_probe.AccountInfo = null,
    quota: ?auth_probe.QuotaInfo = null,
    models_json: []u8 = &.{},
    account_changed: bool = false,
    diagnostic: []u8 = &.{},
    available: bool = false,
    timed_out: bool = false,
    /// Go agent.Info.Launch: the launch preview JSON for the configured runtime.
    launch_json: []u8 = &.{},

    pub fn deinit(self: *ProbeResult, a: Allocator) void {
        if (self.path.len > 0) a.free(self.path);
        if (self.version.len > 0) a.free(self.version);
        if (self.latest_version.len > 0) a.free(self.latest_version);
        if (self.account) |*acc| acc.deinit(a);
        if (self.quota) |*q| q.deinit(a);
        if (self.models_json.len > 0) a.free(self.models_json);
        if (self.diagnostic.len > 0) a.free(self.diagnostic);
        if (self.launch_json.len > 0) a.free(self.launch_json);
        self.* = .{};
    }
};

fn firstLine(s: []const u8) []const u8 {
    var it = std.mem.splitScalar(u8, s, '\n');
    while (it.next()) |line| {
        const t = std.mem.trim(u8, line, " \t\r");
        if (t.len > 0) return t[0..@min(t.len, 160)];
    }
    return "";
}

pub const dupeUtf8Sanitized = @import("command_output.zig").dupeUtf8;

/// Use only fixed, application-owned arguments here. Pass a batch shim path
/// through the environment so cmd never expands metacharacters in the path.
pub fn fixedCliArgv(arena: Allocator, path: []const u8, args: []const []const u8, env: *std.process.Environ.Map) ![]const []const u8 {
    const ext = std.fs.path.extension(path);
    const batch = is_windows and (std.ascii.eqlIgnoreCase(ext, ".cmd") or std.ascii.eqlIgnoreCase(ext, ".bat"));
    const argv = try arena.alloc([]const u8, args.len + @as(usize, if (batch) 5 else 1));
    if (batch) {
        if (std.mem.indexOfAny(u8, path, "\"\r\n") != null) return error.InvalidPath;
        try env.put("KEPHAL_PROBE_CLI", try std.fmt.allocPrint(arena, "\"{s}\"", .{path}));
        const system = try std.unicode.wtf16LeToWtf8Alloc(arena, std.os.windows.getSystemDirectoryWtf16Le());
        argv[0] = try std.fs.path.join(arena, &.{ system, "cmd.exe" });
        @memcpy(argv[1..5], &[_][]const u8{ "/d", "/v:off", "/c", "%KEPHAL_PROBE_CLI%" });
    } else argv[0] = path;
    @memcpy(argv[argv.len - args.len ..], args);
    return argv;
}

/// Run `<path> --version` (bounded) and classify availability.
pub fn verifyExecutableAlloc(a: Allocator, path: []const u8, timeout_ms: i64, environ_map: *const std.process.Environ.Map) !ProbeResult {
    return verifyExecutable(a, path, timeout_ms, environ_map, null, null);
}

fn verifyExecutable(a: Allocator, path: []const u8, timeout_ms: i64, environ_map: *const std.process.Environ.Map, cwd: ?[]const u8, cancel: command.Cancel) !ProbeResult {
    var res: ProbeResult = .{ .path = try a.dupe(u8, path) };
    errdefer res.deinit(a);

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var env = try environ_map.clone(arena.allocator());
    const argv = try fixedCliArgv(arena.allocator(), path, &.{"--version"}, &env);
    var run: std.process.RunResult = undefined;
    var attempt: u8 = 0;
    while (true) : (attempt += 1) {
        run = command.run(a, .{
            .argv = argv,
            .cwd = if (cwd) |dir| .{ .path = dir } else .inherit,
            .environ_map = &env,
            .timeout_ms = timeout_ms,
            .cancel = cancel,
        }, null) catch |err| {
            if (err == error.Canceled) return err;
            // Retry once on a transient timeout (e.g. cold AV scan or brief I/O stall).
            if (err == error.Timeout and attempt == 0) continue;
            res.timed_out = (err == error.Timeout);
            res.diagnostic = try std.fmt.allocPrint(a, "CLI found at {s} but `--version` failed: {s}", .{ path, @errorName(err) });
            return res;
        };
        break;
    }
    defer a.free(run.stdout);
    defer a.free(run.stderr);
    const code: u32 = switch (run.term) {
        .exited => |c| c,
        else => 255,
    };
    const line = firstLine(run.stdout);
    const ver_raw = if (line.len > 0) line else firstLine(run.stderr);
    const ver = try dupeUtf8Sanitized(a, ver_raw);
    defer a.free(ver);
    if (code == 0) {
        res.available = true;
        if (ver.len > 0) res.version = try a.dupe(u8, ver);
    } else {
        res.diagnostic = try std.fmt.allocPrint(a, "CLI found at {s} but `--version` exited with code {d}: {s}", .{ path, code, ver });
    }
    return res;
}

const jsonStrField = @import("shared").fields.trimmedString;

fn jsonIntField(obj: std.json.ObjectMap, key: []const u8) i64 {
    const v = obj.get(key) orelse return 0;
    return switch (v) {
        .integer => |n| n,
        .float => |n| @intFromFloat(n),
        else => 0,
    };
}

fn normalizeEffortToken(raw: []const u8) []const u8 {
    const t = std.mem.trim(u8, raw, " \t\r\n");
    if (std.ascii.eqlIgnoreCase(t, "med")) return "medium";
    if (std.ascii.eqlIgnoreCase(t, "extra_high") or std.ascii.eqlIgnoreCase(t, "extra-high")) return "xhigh";
    if (effort_levels.isPersistent(t)) return "";
    return effort_levels.normalize(t) orelse "";
}

fn normalizeServiceTierToken(raw: []const u8) []const u8 {
    const t = std.mem.trim(u8, raw, " \t\r\n");
    if (std.ascii.eqlIgnoreCase(t, "standard") or std.ascii.eqlIgnoreCase(t, "default") or std.ascii.eqlIgnoreCase(t, "normal")) return "standard";
    if (std.ascii.eqlIgnoreCase(t, "fast") or std.ascii.eqlIgnoreCase(t, "priority")) return "fast";
    if (std.ascii.eqlIgnoreCase(t, "ultrafast") or std.ascii.eqlIgnoreCase(t, "ultra_fast") or std.ascii.eqlIgnoreCase(t, "ultra-fast")) return "ultrafast";
    return "";
}

fn serviceTierDisplayName(tier: []const u8) []const u8 {
    if (std.mem.eql(u8, tier, "fast")) return "Fast";
    if (std.mem.eql(u8, tier, "ultrafast")) return "Ultrafast";
    return "Standard";
}

test "timed-out probe signals its child without closing the reader or reaping twice" {
    if (is_windows) return error.SkipZigTest;
    const io = std.testing.io;
    var child = try std.process.spawn(io, .{
        .argv = &.{ "/bin/sh", "-c", "sleep 4 & wait" },
        .pgid = processes.child_pgid,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    var watch: command.Watch = undefined;
    try watch.start(&child, io, 50, null);
    defer watch.finish(&child);
    var buf: [16]u8 = undefined;
    const start = std.Io.Clock.awake.now(io).toMilliseconds();
    const n = child.stdout.?.readStreaming(io, &.{&buf}) catch |err| switch (err) {
        error.EndOfStream => 0,
        else => return err,
    };
    try std.testing.expectEqual(0, n);
    try std.testing.expect(child.id != null and child.stdout != null and child.stdin != null);
    try std.testing.expect(std.Io.Clock.awake.now(io).toMilliseconds() - start < 2500);
}

fn buildBatchOrDirectArgvAlloc(
    temp: Allocator,
    env: *std.process.Environ.Map,
    path: []const u8,
    extra_args: []const []const u8,
) ![]const []const u8 {
    const ext = std.fs.path.extension(path);
    var list: std.ArrayList([]const u8) = .empty;
    if (is_windows and (std.ascii.eqlIgnoreCase(ext, ".cmd") or std.ascii.eqlIgnoreCase(ext, ".bat"))) {
        try env.put("KEPHAL_PROBE_CLI", try std.fmt.allocPrint(temp, "\"{s}\"", .{path}));
        const system = try std.unicode.wtf16LeToWtf8Alloc(temp, std.os.windows.getSystemDirectoryWtf16Le());
        const cmd = try std.fs.path.join(temp, &.{ system, "cmd.exe" });
        try list.appendSlice(temp, &.{ cmd, "/d", "/v:off", "/c", "%KEPHAL_PROBE_CLI%" });
    } else {
        try list.append(temp, path);
    }
    try list.appendSlice(temp, extra_args);
    return list.toOwnedSlice(temp);
}

// ── AGY live model discovery (`agy acp` + `agy models` fallback) ─────────────

const AgyEffortSuffix = struct {
    id_suffix: []const u8,
    name_suffix: []const u8,
    effort: []const u8,
};

const agy_effort_suffixes = [_]AgyEffortSuffix{
    .{ .id_suffix = "-xhigh", .name_suffix = " (XHigh)", .effort = "xhigh" },
    .{ .id_suffix = "-medium", .name_suffix = " (Medium)", .effort = "medium" },
    .{ .id_suffix = "-high", .name_suffix = " (High)", .effort = "high" },
    .{ .id_suffix = "-low", .name_suffix = " (Low)", .effort = "low" },
    .{ .id_suffix = "-max", .name_suffix = " (Max)", .effort = "max" },
};

const agy_effort_order = [_][]const u8{ "low", "medium", "high", "xhigh", "max" };
const agy_default_planners = [_][]const u8{ "gemini-4-neon", "gemini-4-carbon", "gemini-4-argon", "claude-opus-5-5" };
const agy_default_executors = [_][]const u8{ "gemini-4-hydrogen", "claude-sonnet-5-5" };

fn isAgyOrchestratorId(id: []const u8) bool {
    return std.ascii.findIgnoreCase(id, "orchestrator") != null;
}

fn inferAgyContextWindow(id: []const u8) i64 {
    if (std.ascii.findIgnoreCase(id, "gemini") != null or std.ascii.findIgnoreCase(id, "orchestrator") != null or std.ascii.findIgnoreCase(id, "1m") != null) {
        return 1_048_576;
    }
    if (std.ascii.findIgnoreCase(id, "claude") != null) return 200_000;
    return 1_048_576;
}

const AgyRawEntry = struct {
    id: []const u8,
    name: []const u8,
};

fn matchAgyEffortVariant(id: []const u8, name: []const u8) ?struct { base_id: []const u8, base_name: []const u8, effort: []const u8 } {
    for (agy_effort_suffixes) |sfx| {
        if (std.ascii.endsWithIgnoreCase(id, sfx.id_suffix)) {
            const b_id = std.mem.trim(u8, id[0 .. id.len - sfx.id_suffix.len], " \t\r\n");
            if (b_id.len == 0) continue;
            const b_name = if (std.ascii.endsWithIgnoreCase(name, sfx.name_suffix))
                std.mem.trim(u8, name[0 .. name.len - sfx.name_suffix.len], " \t\r\n")
            else
                std.mem.trim(u8, name, " \t\r\n");
            return .{
                .base_id = b_id,
                .base_name = if (b_name.len > 0) b_name else b_id,
                .effort = sfx.effort,
            };
        }
    }
    return null;
}

fn serializeAgyEntriesJsonAlloc(
    a: Allocator,
    entries: []const AgyRawEntry,
    default_model_hint: []const u8,
    default_effort_hint: []const u8,
) ![]u8 {
    if (entries.len == 0) return error.NoModelsListed;

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const t = arena.allocator();

    const Row = struct {
        id: []const u8,
        name: []const u8,
        base_id: []const u8 = "",
        base_name: []const u8 = "",
        effort: []const u8 = "",
        has_effort: bool = false,
    };
    var rows: std.ArrayList(Row) = .empty;
    var base_counts: std.StringHashMapUnmanaged(usize) = .empty;

    for (entries) |e| {
        const id = std.mem.trim(u8, e.id, " \t\r\n");
        if (id.len == 0) continue;
        const name = std.mem.trim(u8, e.name, " \t\r\n");
        if (matchAgyEffortVariant(id, if (name.len > 0) name else id)) |v| {
            const lk = try std.ascii.allocLowerString(t, v.base_id);
            const gop = try base_counts.getOrPut(t, lk);
            if (!gop.found_existing) gop.value_ptr.* = 0;
            gop.value_ptr.* += 1;
            try rows.append(t, .{
                .id = id,
                .name = if (name.len > 0) name else id,
                .base_id = v.base_id,
                .base_name = v.base_name,
                .effort = v.effort,
                .has_effort = true,
            });
        } else {
            try rows.append(t, .{
                .id = id,
                .name = if (name.len > 0) name else id,
            });
        }
    }

    const ModelItem = struct {
        id: []const u8,
        name: []const u8,
        efforts: std.ArrayList([]const u8) = .empty,
        default_effort: []const u8 = "",
        aliases: std.ArrayList([]const u8) = .empty,
        is_default: bool = false,
        is_orch: bool = false,
    };

    var collapsed: std.ArrayList(ModelItem) = .empty;
    var idx_by_id: std.StringHashMapUnmanaged(usize) = .empty;

    for (rows.items) |row| {
        if (row.has_effort) {
            const lk = try std.ascii.allocLowerString(t, row.base_id);
            if ((base_counts.get(lk) orelse 0) >= 2) {
                if (idx_by_id.get(lk)) |idx| {
                    const has = for (collapsed.items[idx].efforts.items) |ef| {
                        if (std.mem.eql(u8, ef, row.effort)) break true;
                    } else false;
                    if (!has) try collapsed.items[idx].efforts.append(t, row.effort);
                    continue;
                }
                const idx = collapsed.items.len;
                try idx_by_id.put(t, lk, idx);
                var item = ModelItem{
                    .id = row.base_id,
                    .name = row.base_name,
                    .default_effort = row.effort,
                    .is_orch = isAgyOrchestratorId(row.base_id),
                };
                try item.efforts.append(t, row.effort);
                try collapsed.append(t, item);
                continue;
            }
        }
        const lk = try std.ascii.allocLowerString(t, row.id);
        if (idx_by_id.contains(lk)) continue;
        try idx_by_id.put(t, lk, collapsed.items.len);
        try collapsed.append(t, .{
            .id = row.id,
            .name = row.name,
            .is_orch = isAgyOrchestratorId(row.id),
        });
    }
    if (collapsed.items.len == 0) return error.NoModelsListed;

    // Order efforts canonically (low -> medium -> high -> xhigh -> max) and apply default effort hint.
    const hint_eff = normalizeEffortToken(default_effort_hint);
    for (collapsed.items) |*item| {
        if (item.efforts.items.len > 1) {
            var ordered: std.ArrayList([]const u8) = .empty;
            for (agy_effort_order) |lvl| {
                for (item.efforts.items) |ef| {
                    if (std.mem.eql(u8, ef, lvl)) {
                        try ordered.append(t, lvl);
                        break;
                    }
                }
            }
            item.efforts = ordered;
        }
        if (hint_eff.len > 0) {
            for (item.efforts.items) |ef| {
                if (std.mem.eql(u8, ef, hint_eff)) {
                    item.default_effort = hint_eff;
                    break;
                }
            }
        }
    }

    // Consolidate orchestrator variants into one entry with `aliases` and `orchestrator` planner/executor lists.
    var orch_indices: std.ArrayList(usize) = .empty;
    var non_orch_ids: std.ArrayList([]const u8) = .empty;
    var live_by_lower: std.StringHashMapUnmanaged([]const u8) = .empty;
    for (collapsed.items, 0..) |item, i| {
        if (item.is_orch) {
            try orch_indices.append(t, i);
        } else {
            try non_orch_ids.append(t, item.id);
            try live_by_lower.put(t, try std.ascii.allocLowerString(t, item.id), item.id);
        }
    }

    var final_models: std.ArrayList(ModelItem) = .empty;
    var orch_planners: std.ArrayList([]const u8) = .empty;
    var orch_executors: std.ArrayList([]const u8) = .empty;

    if (orch_indices.items.len > 0) {
        for (agy_default_planners) |want| {
            if (live_by_lower.get(want)) |actual| try orch_planners.append(t, actual);
        }
        if (orch_planners.items.len == 0) try orch_planners.appendSlice(t, non_orch_ids.items);
        for (agy_default_executors) |want| {
            if (live_by_lower.get(want)) |actual| try orch_executors.append(t, actual);
        }
        if (orch_executors.items.len == 0) try orch_executors.appendSlice(t, non_orch_ids.items);

        const first_idx = orch_indices.items[0];
        for (collapsed.items, 0..) |item, i| {
            if (i == first_idx) {
                var primary = item;
                if (orch_indices.items.len >= 2) {
                    primary.name = "Orchestrator";
                    for (orch_indices.items[1..]) |oidx| {
                        try primary.aliases.append(t, collapsed.items[oidx].id);
                    }
                }
                try final_models.append(t, primary);
            } else if (!item.is_orch) {
                try final_models.append(t, item);
            }
        }
    } else {
        try final_models.appendSlice(t, collapsed.items);
    }

    // Determine default model.
    var matched_default = false;
    const norm_hint = std.mem.trim(u8, default_model_hint, " \t\r\n");
    if (norm_hint.len > 0) {
        const hint_base = if (matchAgyEffortVariant(norm_hint, norm_hint)) |v| v.base_id else norm_hint;
        for (final_models.items) |*m| {
            if (std.ascii.eqlIgnoreCase(m.id, norm_hint) or std.ascii.eqlIgnoreCase(m.id, hint_base)) {
                m.is_default = true;
                matched_default = true;
                break;
            }
            for (m.aliases.items) |al| {
                if (std.ascii.eqlIgnoreCase(al, norm_hint)) {
                    m.is_default = true;
                    matched_default = true;
                    break;
                }
            }
            if (matched_default) break;
        }
    }
    if (!matched_default and final_models.items.len > 0) final_models.items[0].is_default = true;

    var rb: shared.json_raw.RawBuilder = .{};
    errdefer rb.deinit(a);
    try rb.beginArray(a);
    var first = true;
    for (final_models.items) |m| {
        if (!first) try rb.appendByte(a, ',') else first = false;
        var mf = true;
        try rb.beginObject(a);
        try rb.fieldString(a, &mf, "id", m.id);
        try rb.fieldString(a, &mf, "name", m.name);
        if (m.is_default) try rb.fieldBool(a, &mf, "is_default", true);
        if (m.aliases.items.len > 0) {
            try rb.fieldKey(a, &mf, "aliases");
            try rb.beginArray(a);
            var af = true;
            for (m.aliases.items) |al| {
                if (!af) try rb.appendByte(a, ',') else af = false;
                try rb.appendQuoted(a, al);
            }
            try rb.endArray(a);
        }
        if (m.efforts.items.len > 0) {
            try rb.fieldKey(a, &mf, "efforts");
            try rb.beginArray(a);
            var ef = true;
            for (m.efforts.items) |ef_s| {
                if (!ef) try rb.appendByte(a, ',') else ef = false;
                try rb.appendQuoted(a, ef_s);
            }
            try rb.endArray(a);
            if (m.default_effort.len > 0) try rb.fieldString(a, &mf, "default_effort", m.default_effort);
        }
        const cw = inferAgyContextWindow(m.id);
        try rb.fieldKey(a, &mf, "context_window");
        var cf = true;
        try rb.beginObject(a);
        try rb.fieldInt(a, &cf, "default", cw);
        try rb.fieldInt(a, &cf, "max", cw);
        try rb.endObject(a);
        try rb.fieldBool(a, &mf, "reasoning", true);
        try rb.fieldBool(a, &mf, "input_images", true);
        try rb.fieldBool(a, &mf, "tool_calling", true);
        if (m.is_orch and (orch_planners.items.len > 0 or orch_executors.items.len > 0)) {
            try rb.fieldKey(a, &mf, "orchestrator");
            var of = true;
            try rb.beginObject(a);
            if (orch_planners.items.len > 0) {
                try rb.fieldKey(a, &of, "planners");
                try rb.beginArray(a);
                var pf = true;
                for (orch_planners.items) |pl| {
                    if (!pf) try rb.appendByte(a, ',') else pf = false;
                    try rb.appendQuoted(a, pl);
                }
                try rb.endArray(a);
                try rb.fieldString(a, &of, "default_planner", orch_planners.items[0]);
            }
            if (orch_executors.items.len > 0) {
                try rb.fieldKey(a, &of, "executors");
                try rb.beginArray(a);
                var xf = true;
                for (orch_executors.items) |ex| {
                    if (!xf) try rb.appendByte(a, ',') else xf = false;
                    try rb.appendQuoted(a, ex);
                }
                try rb.endArray(a);
                try rb.fieldString(a, &of, "default_executor", orch_executors.items[0]);
            }
            try rb.endObject(a);
        }
        try rb.endObject(a);
    }
    try rb.endArray(a);
    return rb.buf.toOwnedSlice(a);
}

/// Parse stdout from `agy models` (TSV or aligned-space columns) into Kephal `[]ModelInfo` JSON.
pub fn parseAgyModelsOutputAlloc(a: Allocator, raw: []const u8) ![]u8 {
    var entries: std.ArrayList(AgyRawEntry) = .empty;
    defer entries.deinit(a);
    var it = std.mem.splitScalar(u8, raw, '\n');
    while (it.next()) |line_raw| {
        const line = std.mem.trim(u8, line_raw, " \t\r");
        if (line.len == 0 or line[0] == '[' or line[0] == '{') continue;
        // Skip glog lines like `I1211 ...]` or headers/prompts.
        if (line.len > 12 and (line[0] == 'I' or line[0] == 'W' or line[0] == 'E' or line[0] == 'F') and std.ascii.isDigit(line[1]) and std.mem.indexOfScalar(u8, line, ']') != null) continue;
        var id: []const u8 = "";
        var name: []const u8 = "";
        if (std.mem.indexOfScalar(u8, line, '\t')) |tab| {
            id = std.mem.trim(u8, line[0..tab], " \t");
            name = std.mem.trim(u8, line[tab + 1 ..], " \t");
        } else if (std.mem.indexOf(u8, line, "  ")) |sp| {
            id = std.mem.trim(u8, line[0..sp], " \t");
            name = std.mem.trim(u8, line[sp + 2 ..], " \t");
        } else continue;
        if (id.len == 0 or name.len == 0) continue;
        if (std.mem.indexOfAny(u8, id, " \t") != null) continue;
        if (std.ascii.eqlIgnoreCase(id, "id") or std.ascii.eqlIgnoreCase(id, "model")) continue;
        try entries.append(a, .{ .id = id, .name = name });
    }
    return serializeAgyEntriesJsonAlloc(a, entries.items, "", "");
}

/// Parse AGY ACP `session/new` JSON-RPC response (`result.models.availableModels` + `result.configOptions`).
pub fn parseAgyAcpSessionModelsAlloc(a: Allocator, result_obj: std.json.ObjectMap) ![]u8 {
    var entries: std.ArrayList(AgyRawEntry) = .empty;
    defer entries.deinit(a);

    var default_model: []const u8 = "";
    var default_effort: []const u8 = "";

    // 1. Prefer `models.availableModels` because it contains every per-model effort variant.
    if (result_obj.get("models")) |mv| if (mv == .object) {
        const cur = jsonStrField(mv.object, "currentModelId");
        if (cur.len > 0) default_model = cur;
        if (mv.object.get("availableModels")) |av| if (av == .array) {
            for (av.array.items) |it| {
                if (it != .object) continue;
                const mid = jsonStrField(it.object, "modelId");
                const name = jsonStrField(it.object, "name");
                if (mid.len > 0) try entries.append(a, .{ .id = mid, .name = if (name.len > 0) name else mid });
            }
        };
    };

    // 2. Inspect `configOptions` for canonical default model / thought_level and fallback options.
    if (result_obj.get("configOptions")) |cv| if (cv == .array) {
        for (cv.array.items) |opt_v| {
            if (opt_v != .object) continue;
            const cid = jsonStrField(opt_v.object, "id");
            const cur = jsonStrField(opt_v.object, "currentValue");
            if (std.mem.eql(u8, cid, "model")) {
                if (cur.len > 0) default_model = cur;
                if (entries.items.len == 0) {
                    if (opt_v.object.get("options")) |opts| if (opts == .array) {
                        for (opts.array.items) |o| {
                            if (o != .object) continue;
                            const val = jsonStrField(o.object, "value");
                            const name = jsonStrField(o.object, "name");
                            if (val.len > 0) try entries.append(a, .{ .id = val, .name = if (name.len > 0) name else val });
                        }
                    };
                }
            } else if (std.mem.eql(u8, cid, "thought_level")) {
                if (cur.len > 0) default_effort = cur;
            }
        }
    };

    return serializeAgyEntriesJsonAlloc(a, entries.items, default_model, default_effort);
}

fn probeAgyModelsJsonAlloc(
    a: Allocator,
    path: []const u8,
    base_env: *const std.process.Environ.Map,
    settings: ?std.json.Value,
    data_dir: []const u8,
    timeout_ms: i64,
    cancel: command.Cancel,
) ![]u8 {
    const io = workspace.sharedProcIo();

    var env = try auth_probe.buildRuntimeEnvAlloc(a, base_env, settings, "agy", &.{"CLOUD_CODE_URL"});
    defer env.deinit();
    try env.put("AGY_CLI_DISABLE_AUTO_UPDATE", "true");
    try env.put("DISABLE_AUTOUPDATER", "1");
    try env.put("BROWSER", "false");

    const real_home = auth_probe.homeDirFromEnv(&env);
    const probe_home = try auth_probe.prepareAgyProbeHomeAlloc(a, data_dir, real_home);
    defer if (probe_home) |ph| {
        if (ph.is_temp) std.Io.Dir.cwd().deleteTree(io, ph.dir) catch {};
        a.free(ph.dir);
    };
    if (probe_home) |ph| {
        try env.put("HOME", ph.dir);
        if (is_windows) try env.put("USERPROFILE", ph.dir);
    }
    const cwd_path: ?[]const u8 = if (probe_home) |ph| ph.dir else real_home;

    // 1. Primary: `agy acp` `initialize` + `session/new` (fast, zero LLM tokens, gives canonical defaults + efforts).
    {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const argv = try buildBatchOrDirectArgvAlloc(arena.allocator(), &env, path, &.{"acp"});
        if (std.process.spawn(io, .{
            .argv = argv,
            .cwd = if (cwd_path) |c| .{ .path = c } else .inherit,
            .environ_map = &env,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .ignore,
            .pgid = processes.child_pgid,
            .create_no_window = true,
        })) |child_val| {
            var child = child_val;
            var wd: command.Watch = undefined;
            try wd.start(&child, io, @min(@max(timeout_ms, 3000), 25_000), cancel);
            defer wd.finish(&child);

            if (child.stdin) |*in_f| {
                const init_req = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":1,\"clientCapabilities\":{\"fs\":{\"readTextFile\":false,\"writeTextFile\":false},\"terminal\":false},\"clientInfo\":{\"name\":\"kephal\",\"title\":\"Kephal\"}}}\n";
                var rb: shared.json_raw.RawBuilder = .{};
                defer rb.deinit(a);
                var f = true;
                try rb.beginObject(a);
                try rb.fieldString(a, &f, "jsonrpc", "2.0");
                try rb.fieldInt(a, &f, "id", 2);
                try rb.fieldString(a, &f, "method", "session/new");
                try rb.fieldKey(a, &f, "params");
                var pf = true;
                try rb.beginObject(a);
                try rb.fieldString(a, &pf, "cwd", cwd_path orelse "/tmp");
                try rb.fieldRaw(a, &pf, "mcpServers", "[]");
                try rb.endObject(a);
                try rb.endObject(a);
                try rb.appendByte(a, '\n');

                in_f.writeStreamingAll(io, init_req) catch {};
                in_f.writeStreamingAll(io, rb.bytes()) catch {};
            }

            if (child.stdout) |*out_f| {
                var line_buf: std.ArrayList(u8) = .empty;
                defer line_buf.deinit(a);
                var chunk: [4096]u8 = undefined;
                while (line_buf.items.len < (2 << 20)) {
                    const n = out_f.readStreaming(io, &.{&chunk}) catch break;
                    if (n == 0) break;
                    line_buf.appendSlice(a, chunk[0..n]) catch break;
                    while (std.mem.indexOfScalar(u8, line_buf.items, '\n')) |nl| {
                        const line = std.mem.trim(u8, line_buf.items[0..nl], " \t\r");
                        if (line.len > 0 and line[0] == '{') {
                            if (std.json.parseFromSlice(std.json.Value, a, line, .{})) |parsed| {
                                defer parsed.deinit();
                                if (parsed.value == .object) {
                                    const id_num = jsonIntField(parsed.value.object, "id");
                                    if (id_num == 2) {
                                        if (parsed.value.object.get("error")) |ev| {
                                            const err_raw = std.json.Stringify.valueAlloc(a, ev, .{}) catch "";
                                            defer if (err_raw.len > 0) a.free(err_raw);
                                            if (auth_probe.looksLikeVerificationRequired(err_raw)) return error.VerificationRequired;
                                            if (auth_probe.looksLikeAuthFailure(err_raw)) return error.AuthFailed;
                                        }
                                        if (parsed.value.object.get("result")) |rv| if (rv == .object) {
                                            if (parseAgyAcpSessionModelsAlloc(a, rv.object)) |json| return json else |_| {}
                                        };
                                        break;
                                    }
                                }
                            } else |_| {}
                        }
                        const rest = line_buf.items.len - (nl + 1);
                        if (rest > 0) std.mem.copyForwards(u8, line_buf.items[0..rest], line_buf.items[nl + 1 ..]);
                        line_buf.items.len = rest;
                    }
                }
            }
        } else |_| {}
    }

    // 2. Fallback: `agy models` TSV output.
    if (auth_probe.runCliAlloc(a, path, &.{"models"}, @min(@max(timeout_ms, 3000), 25_000), &env, cwd_path, cancel)) |run_val| {
        var run = run_val;
        defer run.deinit(a);
        if (auth_probe.looksLikeVerificationRequired(run.stdout) or auth_probe.looksLikeVerificationRequired(run.stderr)) {
            return error.VerificationRequired;
        }
        if (run.stdout.len > 0) {
            if (parseAgyModelsOutputAlloc(a, run.stdout)) |json| return json else |_| {}
        }
        if (auth_probe.looksLikeAuthFailure(run.stdout) or auth_probe.looksLikeAuthFailure(run.stderr)) {
            return error.AuthFailed;
        }
    } else |_| {}
    return error.NoModelsListed;
}

// ── Codex live model discovery (`codex app-server` + `codex debug models`) ───

pub const CodexContextWindow = struct {
    default: i64 = 0,
    max: i64 = 0,
    effective_percent: i64 = 0,
};

pub fn parseCodexDebugContextWindowsAlloc(a: Allocator, raw: []const u8) !std.StringHashMapUnmanaged(CodexContextWindow) {
    var out: std.StringHashMapUnmanaged(CodexContextWindow) = .empty;
    errdefer {
        var it = out.keyIterator();
        while (it.next()) |k| a.free(k.*);
        out.deinit(a);
    }
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0 or trimmed[0] != '{') return out;
    const parsed = std.json.parseFromSlice(std.json.Value, a, trimmed, .{}) catch return out;
    defer parsed.deinit();
    if (parsed.value != .object) return out;
    const models_v = parsed.value.object.get("models") orelse return out;
    if (models_v != .array) return out;
    for (models_v.array.items) |item| {
        if (item != .object) continue;
        const slug = jsonStrField(item.object, "slug");
        if (slug.len == 0) continue;
        const cw = jsonIntField(item.object, "context_window");
        const max_cw = jsonIntField(item.object, "max_context_window");
        const eff_pct = jsonIntField(item.object, "effective_context_window_percent");
        var nominal = if (cw > 0) cw else max_cw;
        if (nominal <= 0) continue;
        if (max_cw > 0) nominal = @min(nominal, max_cw);
        const key = try std.ascii.allocLowerString(a, slug);
        if (out.contains(key)) {
            a.free(key);
            continue;
        }
        try out.put(a, key, .{
            .default = nominal,
            .max = if (max_cw > 0) max_cw else nominal,
            .effective_percent = eff_pct,
        });
    }
    return out;
}

pub fn parseCodexModelListResultAlloc(
    a: Allocator,
    result_objs: []const std.json.ObjectMap,
    windows: *const std.StringHashMapUnmanaged(CodexContextWindow),
) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const t = arena.allocator();

    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var rb: shared.json_raw.RawBuilder = .{};
    errdefer rb.deinit(a);
    try rb.beginArray(a);
    var arr_first = true;
    var count: usize = 0;

    for (result_objs) |res_obj| {
        const data_v = res_obj.get("data") orelse continue;
        if (data_v != .array) continue;
        for (data_v.array.items) |item_v| {
            if (item_v != .object) continue;
            const item = item_v.object;
            if (item.get("hidden")) |hv| if (hv == .bool and hv.bool) continue;
            const id_raw = jsonStrField(item, "model");
            const id = if (id_raw.len > 0) id_raw else jsonStrField(item, "id");
            if (id.len == 0) continue;
            const lk = try std.ascii.allocLowerString(t, id);
            if (seen.contains(lk)) continue;
            try seen.put(t, lk, {});

            const disp = jsonStrField(item, "displayName");
            const name = if (disp.len > 0) disp else id;
            const desc = jsonStrField(item, "description");
            const is_def = if (item.get("isDefault")) |dv| (dv == .bool and dv.bool) else false;
            const def_eff = normalizeEffortToken(jsonStrField(item, "defaultReasoningEffort"));

            var efforts: std.ArrayList([]const u8) = .empty;
            var persistent = false;
            if (item.get("supportedReasoningEfforts")) |ev| if (ev == .array) {
                for (ev.array.items) |ef_v| {
                    const raw_ef = if (ef_v == .object) jsonStrField(ef_v.object, "reasoningEffort") else if (ef_v == .string) ef_v.string else "";
                    if (effort_levels.isPersistent(raw_ef)) {
                        persistent = true;
                        continue;
                    }
                    const norm = normalizeEffortToken(raw_ef);
                    if (norm.len == 0) continue;
                    const dup = for (efforts.items) |ex| {
                        if (std.mem.eql(u8, ex, norm)) break true;
                    } else false;
                    if (!dup) try efforts.append(t, norm);
                }
            };

            // Separate opt-in mode, after all ordinary reasoning levels.
            if (persistent) try efforts.append(t, "persistent");
            const TierEntry = struct { tier: []const u8, name: []const u8, desc: []const u8 = "" };
            var tiers: std.ArrayList(TierEntry) = .empty;
            var has_extra_tier = false;
            if (item.get("serviceTiers")) |stv| if (stv == .array) {
                for (stv.array.items) |tv| {
                    if (tv != .object) continue;
                    const norm = normalizeServiceTierToken(jsonStrField(tv.object, "id"));
                    if (norm.len == 0 or std.mem.eql(u8, norm, "standard")) continue;
                    const dup = for (tiers.items) |ex| {
                        if (std.mem.eql(u8, ex.tier, norm)) break true;
                    } else false;
                    if (!dup) {
                        const tn = jsonStrField(tv.object, "name");
                        try tiers.append(t, .{
                            .tier = norm,
                            .name = if (tn.len > 0) tn else serviceTierDisplayName(norm),
                            .desc = jsonStrField(tv.object, "description"),
                        });
                        has_extra_tier = true;
                    }
                }
            };
            if (!has_extra_tier) {
                if (item.get("additionalSpeedTiers")) |ast| if (ast == .array) {
                    for (ast.array.items) |tv| {
                        if (tv != .string) continue;
                        const norm = normalizeServiceTierToken(tv.string);
                        if (norm.len == 0 or std.mem.eql(u8, norm, "standard")) continue;
                        const dup = for (tiers.items) |ex| {
                            if (std.mem.eql(u8, ex.tier, norm)) break true;
                        } else false;
                        if (!dup) {
                            try tiers.append(t, .{ .tier = norm, .name = serviceTierDisplayName(norm) });
                            has_extra_tier = true;
                        }
                    }
                };
            }
            const def_tier = normalizeServiceTierToken(jsonStrField(item, "defaultServiceTier"));

            var input_images = false;
            if (item.get("inputModalities")) |imv| if (imv == .array) {
                for (imv.array.items) |m| {
                    if (m == .string and std.ascii.eqlIgnoreCase(m.string, "image")) {
                        input_images = true;
                        break;
                    }
                }
            };

            if (!arr_first) try rb.appendByte(a, ',') else arr_first = false;
            var mf = true;
            try rb.beginObject(a);
            try rb.fieldString(a, &mf, "id", id);
            try rb.fieldString(a, &mf, "name", name);
            if (desc.len > 0) try rb.fieldString(a, &mf, "description", desc);
            if (is_def) try rb.fieldBool(a, &mf, "is_default", true);
            if (efforts.items.len > 0) {
                try rb.fieldKey(a, &mf, "efforts");
                try rb.beginArray(a);
                var ef = true;
                for (efforts.items) |e_tok| {
                    if (!ef) try rb.appendByte(a, ',') else ef = false;
                    try rb.appendQuoted(a, e_tok);
                }
                try rb.endArray(a);
                if (def_eff.len > 0) try rb.fieldString(a, &mf, "default_effort", def_eff);
            }
            if (has_extra_tier) {
                try rb.fieldKey(a, &mf, "service_tiers");
                try rb.beginArray(a);
                var tf = true;
                // Always include Standard first, then Fast/Ultrafast.
                try rb.appendArrayRawItem(a, &tf, "{\"tier\":\"standard\",\"name\":\"Standard\"}");
                for (tiers.items) |tr| {
                    try rb.appendByte(a, ',');
                    var obj_f = true;
                    try rb.beginObject(a);
                    try rb.fieldString(a, &obj_f, "tier", tr.tier);
                    try rb.fieldString(a, &obj_f, "name", tr.name);
                    if (tr.desc.len > 0) try rb.fieldString(a, &obj_f, "description", tr.desc);
                    try rb.endObject(a);
                }
                try rb.endArray(a);
                try rb.fieldString(a, &mf, "default_service_tier", if (def_tier.len > 0) def_tier else "standard");
            }
            if (windows.get(lk)) |cw| {
                try rb.fieldKey(a, &mf, "context_window");
                var cf = true;
                try rb.beginObject(a);
                try rb.fieldInt(a, &cf, "default", cw.default);
                try rb.fieldInt(a, &cf, "max", cw.max);
                if (cw.effective_percent > 0) try rb.fieldInt(a, &cf, "effective_percent", cw.effective_percent);
                try rb.endObject(a);
            }
            try rb.fieldBool(a, &mf, "reasoning", efforts.items.len > 0);
            try rb.fieldBool(a, &mf, "input_images", input_images);
            try rb.fieldBool(a, &mf, "tool_calling", true);
            try rb.endObject(a);
            count += 1;
        }
    }
    try rb.endArray(a);
    if (count == 0) return error.NoModelsListed;
    return rb.buf.toOwnedSlice(a);
}

fn probeCodexModelsJsonAlloc(
    a: Allocator,
    path: []const u8,
    base_env: *const std.process.Environ.Map,
    settings: ?std.json.Value,
    data_dir: []const u8,
    timeout_ms: i64,
    cancel: command.Cancel,
) ![]u8 {
    const io = workspace.sharedProcIo();

    var host_env = try auth_probe.buildRuntimeEnvAlloc(a, base_env, settings, "codex", &.{});
    defer host_env.deinit();
    var env = try host_env.clone(a);
    defer env.deinit();
    const sqlite_home = try @import("codex_profile.zig").configureServer(a, io, data_dir, .probe, &env);
    defer a.free(sqlite_home);
    // Registered before child/dbg_th defers so LIFO order joins both child
    // processes first and then promotes any refreshed OAuth token back to host.
    defer @import("codex_profile.zig").syncBack(a, io, data_dir, .probe, &host_env);

    // Run `codex debug models` concurrently to retrieve exact context window limits per slug.
    const DebugJob = struct {
        cancel: command.Cancel,
        a: Allocator,
        path: []const u8,
        env: *const std.process.Environ.Map,
        timeout_ms: i64,
        windows: std.StringHashMapUnmanaged(CodexContextWindow) = .empty,

        fn run(self: *@This()) void {
            const dio = workspace.sharedProcIo();
            var d_arena = std.heap.ArenaAllocator.init(self.a);
            defer d_arena.deinit();
            var env_copy = self.env.clone(self.a) catch return;
            defer env_copy.deinit();
            const d_argv = buildBatchOrDirectArgvAlloc(d_arena.allocator(), &env_copy, self.path, &.{ "debug", "models" }) catch return;
            var d_child = std.process.spawn(dio, .{
                .argv = d_argv,
                .environ_map = &env_copy,
                .stdin = .ignore,
                .stdout = .pipe,
                .stderr = .ignore,
                .pgid = processes.child_pgid,
                .create_no_window = true,
            }) catch return;
            var d_wd: command.Watch = undefined;
            d_wd.start(&d_child, dio, self.timeout_ms, self.cancel) catch return;
            defer d_wd.finish(&d_child);
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(self.a);
            if (d_child.stdout) |*out_f| {
                var rbuf: [16384]u8 = undefined;
                while (out.items.len < (4 << 20)) {
                    const n = out_f.readStreaming(dio, &.{&rbuf}) catch break;
                    if (n == 0) break;
                    out.appendSlice(self.a, rbuf[0..n]) catch break;
                }
            }
            if (out.items.len > 0) {
                self.windows = parseCodexDebugContextWindowsAlloc(self.a, out.items) catch .empty;
            }
        }
    };
    var dbg_job: DebugJob = .{
        .cancel = cancel,
        .a = a,
        .path = path,
        .env = &env,
        .timeout_ms = @min(@max(timeout_ms, 2500), 12_000),
    };
    var dbg_th = std.Thread.spawn(shared.worker_thread, DebugJob.run, .{&dbg_job}) catch null;
    defer {
        if (dbg_th) |th| th.join();
        var kit = dbg_job.windows.keyIterator();
        while (kit.next()) |k| a.free(k.*);
        dbg_job.windows.deinit(a);
    }

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const argv = try buildBatchOrDirectArgvAlloc(arena.allocator(), &env, path, &.{ "app-server", "--listen", "stdio://", "-c", sqlite_home });

    var child = try std.process.spawn(io, .{
        .argv = argv,
        .environ_map = &env,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
        .pgid = processes.child_pgid,
        .create_no_window = true,
    });
    var wd: command.Watch = undefined;
    try wd.start(&child, io, @min(@max(timeout_ms, 3000), 25_000), cancel);
    defer wd.finish(&child);

    const req1 = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"clientInfo\":{\"name\":\"kephal\",\"title\":\"kephal\",\"version\":\"" ++ build_info.version ++ "\"},\"capabilities\":{\"experimentalApi\":true}}}\n";
    var stdin_file = child.stdin orelse return error.MissingStdin;
    var stdout_file = child.stdout orelse return error.MissingStdout;
    try stdin_file.writeStreamingAll(io, req1);

    var parsed_pages: std.ArrayList(std.json.Parsed(std.json.Value)) = .empty;
    defer {
        for (parsed_pages.items) |*p| p.deinit();
        parsed_pages.deinit(a);
    }
    var page_objs: std.ArrayList(std.json.ObjectMap) = .empty;
    defer page_objs.deinit(a);

    var line_buf: std.ArrayList(u8) = .empty;
    defer line_buf.deinit(a);
    var chunk: [4096]u8 = undefined;
    var next_rpc_id: i64 = 2;
    var pages_fetched: usize = 0;
    var sent_first = false;
    var done = false;

    while (!done and line_buf.items.len < (2 << 20)) {
        const n = stdout_file.readStreaming(io, &.{&chunk}) catch break;
        if (n == 0) break;
        try line_buf.appendSlice(a, chunk[0..n]);

        while (std.mem.indexOfScalar(u8, line_buf.items, '\n')) |nl| {
            const line = std.mem.trim(u8, line_buf.items[0..nl], " \t\r");
            if (line.len > 0 and line[0] == '{') {
                if (std.json.parseFromSlice(std.json.Value, a, line, .{})) |parsed| {
                    var keep = false;
                    defer if (!keep) parsed.deinit();
                    if (parsed.value == .object) {
                        const id_num = jsonIntField(parsed.value.object, "id");
                        if (id_num == 1 and !sent_first) {
                            sent_first = true;
                            stdin_file.writeStreamingAll(io, "{\"jsonrpc\":\"2.0\",\"method\":\"initialized\"}\n{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"model/list\",\"params\":{}}\n") catch {
                                done = true;
                            };
                        } else if (id_num == next_rpc_id) {
                            if (parsed.value.object.get("error")) |ev| {
                                const err_raw = std.json.Stringify.valueAlloc(a, ev, .{}) catch "";
                                defer if (err_raw.len > 0) a.free(err_raw);
                                if (auth_probe.looksLikeAuthFailure(err_raw)) return error.AuthFailed;
                            }
                            pages_fetched += 1;
                            var next_cursor: []const u8 = "";
                            if (parsed.value.object.get("result")) |rv| if (rv == .object) {
                                next_cursor = jsonStrField(rv.object, "nextCursor");
                                try page_objs.append(a, rv.object);
                                try parsed_pages.append(a, parsed);
                                keep = true;
                            };
                            if (next_cursor.len > 0 and pages_fetched < 5) {
                                next_rpc_id += 1;
                                var rb: shared.json_raw.RawBuilder = .{};
                                defer rb.deinit(a);
                                var rf = true;
                                try rb.beginObject(a);
                                try rb.fieldString(a, &rf, "jsonrpc", "2.0");
                                try rb.fieldInt(a, &rf, "id", next_rpc_id);
                                try rb.fieldString(a, &rf, "method", "model/list");
                                try rb.fieldKey(a, &rf, "params");
                                var pf = true;
                                try rb.beginObject(a);
                                try rb.fieldString(a, &pf, "cursor", next_cursor);
                                try rb.endObject(a);
                                try rb.endObject(a);
                                try rb.appendByte(a, '\n');
                                stdin_file.writeStreamingAll(io, rb.bytes()) catch {
                                    done = true;
                                };
                            } else {
                                done = true;
                            }
                        }
                    }
                } else |_| {}
            }
            const rest = line_buf.items.len - (nl + 1);
            if (rest > 0) std.mem.copyForwards(u8, line_buf.items[0..rest], line_buf.items[nl + 1 ..]);
            line_buf.items.len = rest;
            if (done) break;
        }
    }

    if (dbg_th) |th| {
        th.join();
        dbg_th = null;
    } else {
        dbg_job.run();
    }
    return parseCodexModelListResultAlloc(a, page_objs.items, &dbg_job.windows);
}

// ── Claude Code live model discovery (`claude -p stream-json` initialize) ────

fn formatClaudeModelNameAlloc(a: Allocator, value: []const u8, display_name: []const u8, description: []const u8) ![]u8 {
    const desc = std.mem.trim(u8, description, " \t\r\n");
    if (desc.len > 0) {
        if (std.mem.indexOf(u8, desc, " \xc2\xb7 ")) |sep| {
            const lead = std.mem.trim(u8, desc[0..sep], " \t\r\n");
            if (lead.len > 0 and lead.len <= 32 and !std.ascii.startsWithIgnoreCase(lead, "use the default")) {
                if (std.ascii.startsWithIgnoreCase(lead, "claude ")) return a.dupe(u8, lead);
                return std.fmt.allocPrint(a, "Claude {s}", .{lead});
            }
        }
    }
    const dn = std.mem.trim(u8, display_name, " \t\r\n");
    if (dn.len > 0) {
        if (std.ascii.eqlIgnoreCase(dn, "opus") or std.ascii.eqlIgnoreCase(dn, "sonnet") or std.ascii.eqlIgnoreCase(dn, "haiku") or std.ascii.eqlIgnoreCase(dn, "fable")) {
            return std.fmt.allocPrint(a, "Claude {s}", .{dn});
        }
        return a.dupe(u8, dn);
    }
    return a.dupe(u8, value);
}

fn inferClaudeContextWindow(value: []const u8, resolved: []const u8, desc: []const u8) i64 {
    if (std.ascii.findIgnoreCase(value, "[1m]") != null or std.ascii.findIgnoreCase(value, "1m") != null or
        std.ascii.findIgnoreCase(resolved, "[1m]") != null or std.ascii.findIgnoreCase(resolved, "1m") != null or
        std.ascii.findIgnoreCase(desc, "1m context") != null)
    {
        return 1_000_000;
    }
    return 200_000;
}

/// Parse Claude Code stream-json `control_response` NDJSON output into Kephal `[]ModelInfo` JSON.
pub fn parseClaudeInitModelsAlloc(a: Allocator, stdout: []const u8) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const t = arena.allocator();

    var it = std.mem.splitScalar(u8, stdout, '\n');
    while (it.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0 or line[0] != '{') continue;
        const parsed = std.json.parseFromSlice(std.json.Value, t, line, .{}) catch continue;
        if (parsed.value != .object) continue;
        const root = parsed.value.object;
        if (!std.mem.eql(u8, jsonStrField(root, "type"), "control_response")) continue;
        const r1 = root.get("response") orelse continue;
        if (r1 != .object) continue;
        const r2 = r1.object.get("response") orelse continue;
        if (r2 != .object) continue;
        const models_v = r2.object.get("models") orelse continue;
        if (models_v != .array or models_v.array.items.len == 0) continue;

        var default_resolved: []const u8 = "";
        var has_concrete = false;
        for (models_v.array.items) |mv| {
            if (mv != .object) continue;
            const val = jsonStrField(mv.object, "value");
            if (std.ascii.eqlIgnoreCase(val, "default")) {
                default_resolved = jsonStrField(mv.object, "resolvedModel");
            } else if (val.len > 0) {
                has_concrete = true;
            }
        }

        const Entry = struct {
            id: []const u8,
            name: []const u8,
            resolved: []const u8,
            desc: []const u8,
            is_default: bool,
            efforts: []const []const u8,
            cw: i64,
        };
        var out_list: std.ArrayList(Entry) = .empty;
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        var has_default = false;

        for (models_v.array.items) |mv| {
            if (mv != .object) continue;
            const val = jsonStrField(mv.object, "value");
            if (val.len == 0) continue;
            if (has_concrete and std.ascii.eqlIgnoreCase(val, "default")) continue;
            const lk = try std.ascii.allocLowerString(t, val);
            if (seen.contains(lk)) continue;
            try seen.put(t, lk, {});

            const resolved = jsonStrField(mv.object, "resolvedModel");
            const desc = jsonStrField(mv.object, "description");
            const name = try formatClaudeModelNameAlloc(t, val, jsonStrField(mv.object, "displayName"), desc);

            var effs: std.ArrayList([]const u8) = .empty;
            if (mv.object.get("supportedEffortLevels")) |ev| if (ev == .array) {
                for (ev.array.items) |item| {
                    if (item != .string) continue;
                    const norm = normalizeEffortToken(item.string);
                    if (norm.len == 0) continue;
                    const dup = for (effs.items) |ex| {
                        if (std.mem.eql(u8, ex, norm)) break true;
                    } else false;
                    if (!dup) try effs.append(t, norm);
                }
            };
            const is_def = default_resolved.len > 0 and resolved.len > 0 and std.ascii.eqlIgnoreCase(resolved, default_resolved);
            if (is_def) has_default = true;

            try out_list.append(t, .{
                .id = val,
                .name = name,
                .resolved = resolved,
                .desc = desc,
                .is_default = is_def,
                .efforts = effs.items,
                .cw = inferClaudeContextWindow(val, resolved, desc),
            });
        }
        if (out_list.items.len == 0) return error.NoModelsListed;
        if (!has_default) out_list.items[0].is_default = true;

        var rb: shared.json_raw.RawBuilder = .{};
        errdefer rb.deinit(a);
        try rb.beginArray(a);
        var arr_first = true;
        for (out_list.items) |m| {
            if (!arr_first) try rb.appendByte(a, ',') else arr_first = false;
            var mf = true;
            try rb.beginObject(a);
            try rb.fieldString(a, &mf, "id", m.id);
            try rb.fieldString(a, &mf, "name", m.name);
            if (m.resolved.len > 0) try rb.fieldString(a, &mf, "resolved_id", m.resolved);
            if (m.desc.len > 0) try rb.fieldString(a, &mf, "description", m.desc);
            if (m.is_default) try rb.fieldBool(a, &mf, "is_default", true);
            if (m.efforts.len > 0) {
                try rb.fieldKey(a, &mf, "efforts");
                try rb.beginArray(a);
                var ef = true;
                for (m.efforts) |e_tok| {
                    if (!ef) try rb.appendByte(a, ',') else ef = false;
                    try rb.appendQuoted(a, e_tok);
                }
                try rb.endArray(a);
            }
            try rb.fieldKey(a, &mf, "context_window");
            var cf = true;
            try rb.beginObject(a);
            try rb.fieldInt(a, &cf, "default", m.cw);
            try rb.fieldInt(a, &cf, "max", m.cw);
            try rb.endObject(a);
            try rb.fieldBool(a, &mf, "reasoning", m.efforts.len > 0);
            try rb.fieldBool(a, &mf, "input_images", true);
            try rb.fieldBool(a, &mf, "tool_calling", true);
            try rb.endObject(a);
        }
        try rb.endArray(a);
        return rb.buf.toOwnedSlice(a);
    }
    return error.NoModelsListed;
}

fn probeClaudeModelsJsonAlloc(
    a: Allocator,
    path: []const u8,
    base_env: *const std.process.Environ.Map,
    settings: ?std.json.Value,
    timeout_ms: i64,
    cancel: command.Cancel,
) ![]u8 {
    const io = workspace.sharedProcIo();

    var env = try auth_probe.buildRuntimeEnvAlloc(a, base_env, settings, "claude", &.{ "CLAUDECODE", "CODEX_THREAD_ID" });
    defer env.deinit();
    if (env.get("DISABLE_AUTOUPDATER") == null) try env.put("DISABLE_AUTOUPDATER", "1");

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const argv = try buildBatchOrDirectArgvAlloc(arena.allocator(), &env, path, &.{
        "-p",
        "--input-format",
        "stream-json",
        "--output-format",
        "stream-json",
        "--verbose",
        "--no-session-persistence",
        "--setting-sources",
        "user",
        "--strict-mcp-config",
        "--mcp-config",
        "{\"mcpServers\":{}}",
        "--settings",
        "{\"disableAllHooks\":true}",
    });

    var child = try std.process.spawn(io, .{
        .argv = argv,
        .environ_map = &env,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
        .pgid = processes.child_pgid,
        .create_no_window = true,
    });
    var wd: command.Watch = undefined;
    try wd.start(&child, io, @min(@max(timeout_ms, 3000), 25_000), cancel);
    defer wd.finish(&child);

    if (child.stdin) |*in_f| {
        in_f.writeStreamingAll(io, "{\"type\":\"control_request\",\"request_id\":\"init_1\",\"request\":{\"subtype\":\"initialize\"}}\n") catch {};
    }

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    if (child.stdout) |*out_f| {
        var buf: [8192]u8 = undefined;
        while (out.items.len < (2 << 20)) {
            const n = out_f.readStreaming(io, &.{&buf}) catch break;
            if (n == 0) break;
            try out.appendSlice(a, buf[0..n]);
            if (std.mem.indexOf(u8, out.items, "\"control_response\"") != null and
                std.mem.indexOfScalarPos(u8, out.items, std.mem.indexOf(u8, out.items, "\"control_response\"").?, '\n') != null)
            {
                break;
            }
        }
    }
    if (parseClaudeInitModelsAlloc(a, out.items)) |json| {
        return json;
    } else |err| {
        if (auth_probe.looksLikeAuthFailure(out.items)) return error.AuthFailed;
        return err;
    }
}

// ── DimAgent live model discovery (JSON-RPC `provider.models.query`) ─────────

/// Parse Dim daemon `provider.models.query` JSON-RPC result into Kephal `[]ModelInfo` JSON.
pub fn parseDimModelsQueryAlloc(a: Allocator, line: []const u8) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const t = arena.allocator();

    const parsed = try std.json.parseFromSlice(std.json.Value, t, std.mem.trim(u8, line, " \t\r\n"), .{});
    if (parsed.value != .object) return error.NoModelsListed;
    const res_v = parsed.value.object.get("result") orelse return error.NoModelsListed;
    if (res_v != .object) return error.NoModelsListed;
    const models_v = res_v.object.get("models") orelse return error.NoModelsListed;
    if (models_v != .array or models_v.array.items.len == 0) return error.NoModelsListed;

    var rb: shared.json_raw.RawBuilder = .{};
    errdefer rb.deinit(a);
    try rb.beginArray(a);
    var arr_first = true;
    var count: usize = 0;

    for (models_v.array.items) |row_v| {
        if (row_v != .object) continue;
        const row = row_v.object;
        if (row.get("disabled")) |dv| if (dv == .bool and dv.bool) continue;
        const m_v = row.get("model") orelse continue;
        if (m_v != .object) continue;
        const mobj = m_v.object;
        if (jsonStrField(mobj, "unavailableReason").len > 0) continue;
        const mid = jsonStrField(mobj, "id");
        if (mid.len == 0) continue;
        const prov_id = jsonStrField(row, "providerId");
        const prov_name = jsonStrField(row, "providerName");
        const full_id = if (prov_id.len > 0 and std.mem.indexOfScalar(u8, mid, '/') == null)
            try std.fmt.allocPrint(t, "{s}/{s}", .{ prov_id, mid })
        else
            mid;
        const raw_name = jsonStrField(mobj, "name");
        const base_name = if (raw_name.len > 0) raw_name else mid;
        const disp_name = if (prov_name.len > 0 and std.ascii.findIgnoreCase(base_name, prov_name) == null)
            try std.fmt.allocPrint(t, "{s} \xc2\xb7 {s}", .{ prov_name, base_name })
        else
            base_name;

        var cw: i64 = 0;
        var reasoning = false;
        if (mobj.get("capabilities")) |cv| if (cv == .object) {
            cw = jsonIntField(cv.object, "contextWindow");
            if (cv.object.get("reasoning")) |rv| if (rv == .bool) {
                reasoning = rv.bool;
            };
        };
        var desc: []const u8 = "";
        var efforts: std.ArrayList([]const u8) = .empty;
        if (mobj.get("metadata")) |mdv| if (mdv == .object) {
            desc = jsonStrField(mdv.object, "description");
            if (mdv.object.get("reasoning")) |rv| if (rv == .object) {
                if (rv.object.get("effortOptions")) |eov| if (eov == .array) {
                    for (eov.array.items) |eo| {
                        if (eo != .string) continue;
                        const norm = normalizeEffortToken(eo.string);
                        if (norm.len > 0) try efforts.append(t, norm);
                    }
                };
            };
        };

        if (!arr_first) try rb.appendByte(a, ',') else arr_first = false;
        var mf = true;
        try rb.beginObject(a);
        try rb.fieldString(a, &mf, "id", full_id);
        try rb.fieldString(a, &mf, "name", disp_name);
        if (desc.len > 0) try rb.fieldString(a, &mf, "description", desc);
        if (cw > 0) {
            try rb.fieldKey(a, &mf, "context_window");
            var cf = true;
            try rb.beginObject(a);
            try rb.fieldInt(a, &cf, "default", cw);
            try rb.fieldInt(a, &cf, "max", cw);
            try rb.endObject(a);
        }
        if (efforts.items.len > 0) {
            try rb.fieldKey(a, &mf, "efforts");
            try rb.beginArray(a);
            var ef = true;
            for (efforts.items) |e_tok| {
                if (!ef) try rb.appendByte(a, ',') else ef = false;
                try rb.appendQuoted(a, e_tok);
            }
            try rb.endArray(a);
        }
        try rb.fieldBool(a, &mf, "reasoning", reasoning or efforts.items.len > 0);
        try rb.fieldBool(a, &mf, "tool_calling", true);
        try rb.endObject(a);
        count += 1;
    }
    try rb.endArray(a);
    if (count == 0) return error.NoModelsListed;
    return rb.buf.toOwnedSlice(a);
}

/// Parse Pi headless RPC `get_available_models` NDJSON stdout into a Kephal `[]ModelInfo` JSON array.
pub fn parsePiRpcModelsJsonAlloc(a: Allocator, stdout: []const u8) ![]u8 {
    var it = std.mem.splitScalar(u8, stdout, '\n');
    while (it.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0 or line[0] != '{') continue;
        var parsed = std.json.parseFromSlice(std.json.Value, a, line, .{}) catch continue;
        defer parsed.deinit();
        if (parsed.value != .object) continue;
        const root = parsed.value.object;
        const cmd = jsonStrField(root, "command");
        const typ = jsonStrField(root, "type");
        if (!std.mem.eql(u8, cmd, "get_available_models") and !std.mem.eql(u8, typ, "response")) continue;
        if (root.get("success")) |sv| {
            if (sv == .bool and !sv.bool) return error.PiRpcModelsFailed;
        }
        const data_v = root.get("data") orelse continue;
        if (data_v != .object) continue;
        const models_v = data_v.object.get("models") orelse continue;
        if (models_v != .array) continue;

        var rb: shared.json_raw.RawBuilder = .{};
        errdefer rb.deinit(a);
        try rb.beginArray(a);
        var arr_first = true;
        for (models_v.array.items) |item| {
            if (item != .object) continue;
            const mobj = item.object;
            const raw_id = jsonStrField(mobj, "id");
            if (raw_id.len == 0) continue;
            const provider = jsonStrField(mobj, "provider");
            const raw_name = jsonStrField(mobj, "name");

            const full_id = if (provider.len > 0 and std.mem.indexOfScalar(u8, raw_id, '/') == null)
                try std.fmt.allocPrint(a, "{s}/{s}", .{ provider, raw_id })
            else
                try a.dupe(u8, raw_id);
            defer a.free(full_id);

            const resolved_base = try shared.model_name.resolveDisplayNameAlloc(a, raw_name, full_id);
            defer a.free(resolved_base);
            const display_name = if (provider.len > 0 and std.ascii.findIgnoreCase(resolved_base, provider) == null)
                try std.fmt.allocPrint(a, "{s} ({s})", .{ resolved_base, provider })
            else
                try a.dupe(u8, resolved_base);
            defer a.free(display_name);

            const reasoning = if (mobj.get("reasoning")) |rv| (rv == .bool and rv.bool) else false;
            var input_images = false;
            if (mobj.get("input")) |iv| if (iv == .array) {
                for (iv.array.items) |in_t| {
                    if (in_t == .string and std.ascii.eqlIgnoreCase(in_t.string, "image")) {
                        input_images = true;
                        break;
                    }
                }
            };
            const max_tokens = jsonIntField(mobj, "maxTokens");
            const ctx_window = jsonIntField(mobj, "contextWindow");

            var efforts: [6][]const u8 = undefined;
            var effort_n: usize = 0;
            if (reasoning) {
                const tlm: ?std.json.ObjectMap = if (mobj.get("thinkingLevelMap")) |tv| (if (tv == .object) tv.object else null) else null;
                if (tlm) |map| {
                    const canonical = [_]struct { key: []const u8, default_on: bool }{
                        .{ .key = "minimal", .default_on = false },
                        .{ .key = "low", .default_on = true },
                        .{ .key = "medium", .default_on = true },
                        .{ .key = "high", .default_on = true },
                        .{ .key = "xhigh", .default_on = false },
                        .{ .key = "max", .default_on = false },
                    };
                    for (canonical) |c| {
                        const enabled = if (map.get(c.key)) |ev| switch (ev) {
                            .string => |s| s.len > 0,
                            .null => false,
                            else => c.default_on,
                        } else c.default_on;
                        if (enabled) {
                            efforts[effort_n] = c.key;
                            effort_n += 1;
                        }
                    }
                } else {
                    efforts[0] = "low";
                    efforts[1] = "medium";
                    efforts[2] = "high";
                    effort_n = 3;
                }
            }
            var default_effort: []const u8 = "";
            if (effort_n > 0) {
                for (efforts[0..effort_n]) |e| {
                    if (std.mem.eql(u8, e, "high")) {
                        default_effort = e;
                        break;
                    }
                }
                if (default_effort.len == 0) {
                    for (efforts[0..effort_n]) |e| {
                        if (std.mem.eql(u8, e, "medium")) {
                            default_effort = e;
                            break;
                        }
                    }
                }
                if (default_effort.len == 0) default_effort = efforts[0];
            }

            if (!arr_first) try rb.appendByte(a, ',') else arr_first = false;
            var mf = true;
            try rb.beginObject(a);
            try rb.fieldString(a, &mf, "id", full_id);
            try rb.fieldString(a, &mf, "name", display_name);
            try rb.fieldBool(a, &mf, "reasoning", reasoning);
            try rb.fieldBool(a, &mf, "input_images", input_images);
            try rb.fieldBool(a, &mf, "tool_calling", true);
            if (max_tokens > 0) try rb.fieldInt(a, &mf, "max_tokens", max_tokens);
            if (ctx_window > 0) {
                try rb.fieldKey(a, &mf, "context_window");
                var cf = true;
                try rb.beginObject(a);
                try rb.fieldInt(a, &cf, "default", ctx_window);
                try rb.fieldInt(a, &cf, "max", ctx_window);
                try rb.endObject(a);
            }
            if (effort_n > 0) {
                try rb.fieldKey(a, &mf, "efforts");
                try rb.beginArray(a);
                var ef = true;
                for (efforts[0..effort_n]) |e| {
                    if (!ef) try rb.appendByte(a, ',') else ef = false;
                    try rb.appendQuoted(a, e);
                }
                try rb.endArray(a);
                if (default_effort.len > 0) try rb.fieldString(a, &mf, "default_effort", default_effort);
            }
            try rb.endObject(a);
        }
        try rb.endArray(a);
        return rb.buf.toOwnedSlice(a);
    }
    return error.PiRpcModelsNotFound;
}

/// Query Pi's live available model catalog via `pi --no-extensions --mode rpc`.
fn probePiModelsJsonAlloc(
    a: Allocator,
    path: []const u8,
    base_env: *const std.process.Environ.Map,
    settings: ?std.json.Value,
    timeout_ms: i64,
    cancel: command.Cancel,
) ![]u8 {
    const io = workspace.sharedProcIo();

    var env = try auth_probe.buildRuntimeEnvAlloc(a, base_env, settings, "pi", &.{});
    defer env.deinit();

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const temp = arena.allocator();
    const ext = std.fs.path.extension(path);
    const argv: []const []const u8 = if (is_windows and (std.ascii.eqlIgnoreCase(ext, ".cmd") or std.ascii.eqlIgnoreCase(ext, ".bat"))) blk: {
        try env.put("KEPHAL_PROBE_CLI", try std.fmt.allocPrint(temp, "\"{s}\"", .{path}));
        const system = try std.unicode.wtf16LeToWtf8Alloc(temp, std.os.windows.getSystemDirectoryWtf16Le());
        const cmd = try std.fs.path.join(temp, &.{ system, "cmd.exe" });
        break :blk &.{ cmd, "/d", "/v:off", "/c", "%KEPHAL_PROBE_CLI%", "--no-extensions", "--mode", "rpc" };
    } else &.{ path, "--no-extensions", "--mode", "rpc" };

    var child = try std.process.spawn(io, .{
        .argv = argv,
        .environ_map = &env,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
        .pgid = processes.child_pgid,
        .create_no_window = true,
    });
    const budget_ms: i64 = @max(timeout_ms, 2500);
    var wd: command.Watch = undefined;
    try wd.start(&child, io, budget_ms, cancel);
    defer wd.finish(&child);

    if (child.stdin) |*in_f| {
        var w = in_f.writerStreaming(io, &.{});
        try w.interface.writeAll("{\"id\":\"m1\",\"type\":\"get_available_models\"}\n");
        in_f.close(io);
        child.stdin = null;
    }

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    const limit: usize = 2 << 20;
    const deadline_ms: i64 = std.Io.Clock.awake.now(io).toMilliseconds() + budget_ms;

    if (child.stdout) |*out_f| {
        var buf: [8192]u8 = undefined;
        while (out.items.len < limit) {
            if (!is_windows) {
                const rem = deadline_ms - std.Io.Clock.awake.now(io).toMilliseconds();
                if (rem <= 0) break;
                var fds = [_]std.posix.pollfd{.{
                    .fd = out_f.handle,
                    .events = std.posix.POLL.IN,
                    .revents = 0,
                }};
                const ready = std.posix.poll(&fds, @intCast(@min(rem, 5000))) catch break;
                if (ready == 0) break;
            }
            const n = out_f.readStreaming(io, &.{&buf}) catch break;
            if (n == 0) break;
            try out.appendSlice(a, buf[0..n]);
            if (std.mem.indexOf(u8, out.items, "\"get_available_models\"") != null and
                std.mem.indexOfScalar(u8, out.items, '\n') != null)
            {
                break;
            }
        }
    }
    return parsePiRpcModelsJsonAlloc(a, out.items);
}

/// Run `<cli> <spec.models_argv...>` in the runtime profile environment and turn its
/// stdout (one `provider/model` id per line) into the `Models` JSON array.
pub fn isOpenCode2(version: []const u8) bool {
    return version_check.majorVersion(version) >= 2;
}

pub fn requireOpenCode2(a: Allocator, path: []const u8, env: *const std.process.Environ.Map) !void {
    var result = try verifyExecutableAlloc(a, path, 5000, env);
    defer result.deinit(a);
    if (!result.available or !isOpenCode2(result.version)) return error.OpenCode2Required;
}

fn probeListModelsJsonAlloc(
    a: Allocator,
    spec: *const RuntimeSpec,
    path: []const u8,
    base_env: *const std.process.Environ.Map,
    data_dir: []const u8,
    timeout_ms: i64,
    cancel: command.Cancel,
) ![]u8 {
    const io = workspace.sharedProcIo();

    var env = try base_env.clone(a);
    defer env.deinit();
    const is_oc = std.mem.eql(u8, spec.id, opencode.runtime_id);
    const cwd = if (is_oc) try opencode.applyProbeEnv(a, io, data_dir, &env) else blk: {
        if (spec.profile_env) |apply| try apply(a, io, data_dir, &env);
        break :blk null;
    };

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const argv = try fixedCliArgv(arena.allocator(), path, spec.models_argv, &env);

    var child = try std.process.spawn(io, .{
        .argv = argv,
        .cwd = if (cwd) |dir| .{ .path = dir } else .inherit,
        .environ_map = &env,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
        .pgid = processes.child_pgid,
        .create_no_window = true,
    });
    const budget_ms: i64 = @min(@max(timeout_ms, 2500), 25_000);
    var wd: command.Watch = undefined;
    try wd.start(&child, io, budget_ms, cancel);
    defer wd.finish(&child);
    if (child.stdin) |*in_f| {
        in_f.close(io);
        child.stdin = null;
    }

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    const limit: usize = 2 << 20;
    const deadline_ms: i64 = std.Io.Clock.awake.now(io).toMilliseconds() + budget_ms;
    if (child.stdout) |out_f| {
        var buf: [8192]u8 = undefined;
        while (out.items.len < limit) {
            if (!is_windows) {
                const rem = deadline_ms - std.Io.Clock.awake.now(io).toMilliseconds();
                if (rem <= 0) break;
                var fds = [_]std.posix.pollfd{.{ .fd = out_f.handle, .events = std.posix.POLL.IN, .revents = 0 }};
                const ready = std.posix.poll(&fds, @intCast(@min(rem, 5000))) catch break;
                if (ready == 0) break;
            }
            const n = out_f.readStreaming(io, &.{&buf}) catch break;
            if (n == 0) break;
            try out.appendSlice(a, buf[0..n]);
        }
    }
    const catalog_bytes: ?[]u8 = if (is_oc)
        readOpenCodeModelsCatalogAlloc(a, io, &env, base_env)
    else
        null;
    defer if (catalog_bytes) |buf| a.free(buf);
    return parseModelListWithCatalogJsonAlloc(a, out.items, catalog_bytes);
}

fn readOpenCodeModelsCatalogAlloc(
    a: Allocator,
    io: std.Io,
    profile_env: *const std.process.Environ.Map,
    base_env: *const std.process.Environ.Map,
) ?[]u8 {
    const max_bytes: usize = 24 << 20;
    if (profile_env.get("XDG_CACHE_HOME")) |cache_root| {
        const trimmed = std.mem.trim(u8, cache_root, " \t\r\n");
        if (trimmed.len > 0) {
            if (std.fs.path.join(a, &.{ trimmed, "opencode", "models.json" })) |p| {
                defer a.free(p);
                if (std.Io.Dir.cwd().readFileAlloc(io, p, a, .limited(max_bytes)) catch null) |buf| return buf;
            } else |_| {}
        }
    }
    if (base_env.get("XDG_CACHE_HOME")) |cache_root| {
        const trimmed = std.mem.trim(u8, cache_root, " \t\r\n");
        if (trimmed.len > 0) {
            if (std.fs.path.join(a, &.{ trimmed, "opencode", "models.json" })) |p| {
                defer a.free(p);
                if (std.Io.Dir.cwd().readFileAlloc(io, p, a, .limited(max_bytes)) catch null) |buf| return buf;
            } else |_| {}
        }
    }
    const home = base_env.get("HOME") orelse base_env.get("USERPROFILE") orelse return null;
    const trimmed_home = std.mem.trim(u8, home, " \t\r\n");
    if (trimmed_home.len == 0) return null;
    const p = std.fs.path.join(a, &.{ trimmed_home, ".cache", "opencode", "models.json" }) catch return null;
    defer a.free(p);
    return std.Io.Dir.cwd().readFileAlloc(io, p, a, .limited(max_bytes)) catch null;
}

const CatalogModelMeta = struct {
    name: []const u8 = "",
    reasoning: ?bool = null,
    input_images: ?bool = null,
    tool_calling: ?bool = null,
    context_window: i64 = 0,
    max_tokens: i64 = 0,
};

fn skipJsonWhitespace(s: []const u8, start: usize) usize {
    var i = start;
    while (i < s.len and (s[i] == ' ' or s[i] == '\t' or s[i] == '\r' or s[i] == '\n')) : (i += 1) {}
    return i;
}

fn skipJsonString(s: []const u8, start: usize) ?usize {
    if (start >= s.len or s[start] != '"') return null;
    var i = start + 1;
    while (i < s.len) : (i += 1) {
        if (s[i] == '\\') {
            i += 1;
            if (i >= s.len) return null;
            continue;
        }
        if (s[i] == '"') return i + 1;
    }
    return null;
}

fn skipJsonValue(s: []const u8, start: usize) ?usize {
    const pos = skipJsonWhitespace(s, start);
    if (pos >= s.len) return null;
    switch (s[pos]) {
        '"' => return skipJsonString(s, pos),
        '{', '[' => {
            var depth: usize = 0;
            var i = pos;
            while (i < s.len) {
                switch (s[i]) {
                    '"' => i = skipJsonString(s, i) orelse return null,
                    '{', '[' => {
                        depth += 1;
                        i += 1;
                    },
                    '}', ']' => {
                        if (depth == 0) return null;
                        depth -= 1;
                        i += 1;
                        if (depth == 0) return i;
                    },
                    else => i += 1,
                }
            }
            return null;
        },
        else => {
            var i = pos;
            while (i < s.len) : (i += 1) {
                switch (s[i]) {
                    ' ', '\t', '\r', '\n', ',', '}', ']' => break,
                    else => {},
                }
            }
            return if (i > pos) i else null;
        },
    }
}

fn findTopLevelJsonObjectValue(json: []const u8, target_key: []const u8) ?[]const u8 {
    var i = skipJsonWhitespace(json, 0);
    if (i >= json.len or json[i] != '{') return null;
    i += 1;
    while (i < json.len) {
        i = skipJsonWhitespace(json, i);
        if (i >= json.len or json[i] == '}') return null;
        if (json[i] == ',') {
            i += 1;
            continue;
        }
        const key_end = skipJsonString(json, i) orelse return null;
        const key_slice = json[i + 1 .. key_end - 1];
        i = skipJsonWhitespace(json, key_end);
        if (i >= json.len or json[i] != ':') return null;
        i = skipJsonWhitespace(json, i + 1);
        const val_start = i;
        const val_end = skipJsonValue(json, val_start) orelse return null;
        if (std.mem.eql(u8, key_slice, target_key)) {
            return json[val_start..val_end];
        }
        i = val_end;
    }
    return null;
}

const jsonBoolFieldOpt = @import("shared").fields.optionalBool;

const jsonStringField = @import("shared").fields.trimmedString;

fn loadProviderCatalogMeta(
    ar: Allocator,
    catalog_json: []const u8,
    provider_id: []const u8,
    out_map: *std.StringHashMapUnmanaged(CatalogModelMeta),
) void {
    const prov_slice = findTopLevelJsonObjectValue(catalog_json, provider_id) orelse return;
    const prov_val = std.json.parseFromSliceLeaky(std.json.Value, ar, prov_slice, .{}) catch return;
    if (prov_val != .object) return;
    const models_val = prov_val.object.get("models") orelse return;
    if (models_val != .object) return;

    var it = models_val.object.iterator();
    while (it.next()) |kv| {
        if (kv.value_ptr.* != .object) continue;
        const mobj = kv.value_ptr.object;
        var name = jsonStringField(mobj, "name");
        if (name.len == 0) name = jsonStringField(mobj, "display_name");
        if (name.len == 0) name = jsonStringField(mobj, "displayName");

        var input_images: ?bool = null;
        if (mobj.get("modalities")) |mod_v| if (mod_v == .object) {
            if (mod_v.object.get("input")) |in_v| if (in_v == .array) {
                var has_img = false;
                for (in_v.array.items) |elem| {
                    if (elem == .string and (std.ascii.eqlIgnoreCase(elem.string, "image") or std.ascii.startsWithIgnoreCase(elem.string, "image/"))) {
                        has_img = true;
                        break;
                    }
                }
                input_images = has_img;
            };
        };

        var ctx_window: i64 = 0;
        var max_tokens: i64 = 0;
        if (mobj.get("limit")) |lim_v| if (lim_v == .object) {
            ctx_window = jsonIntField(lim_v.object, "context");
            max_tokens = jsonIntField(lim_v.object, "output");
        };

        const full_key = std.fmt.allocPrint(ar, "{s}/{s}", .{ provider_id, kv.key_ptr.* }) catch continue;
        out_map.put(ar, full_key, .{
            .name = name,
            .reasoning = jsonBoolFieldOpt(mobj, "reasoning"),
            .input_images = input_images,
            .tool_calling = jsonBoolFieldOpt(mobj, "tool_call"),
            .context_window = ctx_window,
            .max_tokens = max_tokens,
        }) catch {};
    }
}

/// Lines of the form `provider/model` become rich model JSON entries with resolved
/// display names and capabilities. Other lines (banners, warnings, empty lines) are skipped.
pub fn parseModelListJsonAlloc(a: Allocator, stdout: []const u8) ![]u8 {
    return parseModelListWithCatalogJsonAlloc(a, stdout, null);
}

pub fn parseModelListWithCatalogJsonAlloc(a: Allocator, stdout: []const u8, catalog_json: ?[]const u8) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();

    var lines: std.ArrayList([]const u8) = .empty;
    var providers: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, stdout, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        const slash = std.mem.indexOfScalar(u8, line, '/') orelse continue;
        if (slash == 0 or slash + 1 == line.len) continue;
        if (std.mem.indexOfAny(u8, line, " \t\"") != null) continue;
        try lines.append(ar, line);
        const prov = line[0..slash];
        const seen = for (providers.items) |p| {
            if (std.mem.eql(u8, p, prov)) break true;
        } else false;
        if (!seen) try providers.append(ar, prov);
    }
    if (lines.items.len == 0) return error.NoModelsListed;

    var meta_map: std.StringHashMapUnmanaged(CatalogModelMeta) = .empty;
    if (catalog_json) |cat_raw| {
        for (providers.items) |prov| {
            loadProviderCatalogMeta(ar, cat_raw, prov, &meta_map);
        }
    }

    var rb: shared.json_raw.RawBuilder = .{};
    errdefer rb.deinit(a);
    try rb.beginArray(a);
    for (lines.items, 0..) |line, idx| {
        if (idx > 0) try rb.appendByte(a, ',');
        const slash = std.mem.indexOfScalar(u8, line, '/').?;
        const bare = line[slash + 1 ..];
        const low_bare = try std.ascii.allocLowerString(ar, bare);
        const meta = meta_map.get(line) orelse CatalogModelMeta{};

        const display_name = try shared.model_name.resolveDisplayName(ar, meta.name, line);
        const reasoning = meta.reasoning orelse provider_catalog.inferReasoning(low_bare);
        const input_images = meta.input_images orelse provider_catalog.inferVision(low_bare);
        const tool_calling = meta.tool_calling orelse true;
        const ctx_window = if (meta.context_window > 0) meta.context_window else provider_catalog.inferContextWindow(low_bare);
        const max_tokens = if (meta.max_tokens > 0) meta.max_tokens else provider_catalog.inferMaxOutput(low_bare);

        var mf = true;
        try rb.beginObject(a);
        try rb.fieldString(a, &mf, "id", line);
        try rb.fieldString(a, &mf, "name", display_name);
        try rb.fieldBool(a, &mf, "reasoning", reasoning);
        try rb.fieldBool(a, &mf, "input_images", input_images);
        try rb.fieldBool(a, &mf, "tool_calling", tool_calling);
        if (max_tokens > 0) try rb.fieldInt(a, &mf, "max_tokens", max_tokens);
        if (ctx_window > 0) {
            try rb.fieldKey(a, &mf, "context_window");
            var cf = true;
            try rb.beginObject(a);
            try rb.fieldInt(a, &cf, "default", ctx_window);
            try rb.fieldInt(a, &cf, "max", ctx_window);
            try rb.endObject(a);
        }
        try rb.endObject(a);
    }
    try rb.endArray(a);
    return try rb.buf.toOwnedSlice(a);
}

fn probeRuntimeAlloc(
    a: Allocator,
    spec: *const RuntimeSpec,
    configured: []const u8,
    dirs: []const []const u8,
    child_env: *const std.process.Environ.Map,
    settings: ?std.json.Value,
    data_dir: []const u8,
    timeout_ms: i64,
    probe_network: bool,
    probe_auth_cli: bool,
    cancel: command.Cancel,
) !ProbeResult {
    if (command.canceled(cancel)) return error.Canceled;
    const lookup_dir = if (child_env.get("KEPHAL_TEST_RUNTIME_DIR") != null) "" else data_dir;
    var path = (try resolveRuntimeAlloc(a, lookup_dir, spec, configured, dirs, child_env.get("PATHEXT"))) orelse {
        const cfg = std.mem.trim(u8, configured, " \t\r\n");
        return .{
            .launch_json = launchPreviewAlloc(a, spec, settings, ""),
            .diagnostic = if (cfg.len > 0)
                try std.fmt.allocPrint(a, "{s} CLI executable was not found: {s}", .{ spec.name, cfg })
            else
                try std.fmt.allocPrint(a, "{s} CLI executable was not found in PATH (tried: {s}).", .{ spec.name, spec.candidates[0] }),
        };
    };
    defer a.free(path);

    // Do not send v2 commands to a legacy executable sharing the opencode name.
    const is_oc = std.mem.eql(u8, spec.id, "opencode");
    var verified: ?ProbeResult = null;
    if (is_oc) {
        const io = workspace.sharedProcIo();
        var env = try child_env.clone(a);
        defer env.deinit();
        const cwd = try opencode.applyProbeEnv(a, io, data_dir, &env);
        if (cwd != null and !std.fs.path.isAbsolute(path)) {
            const parent = try std.process.currentPathAlloc(io, a);
            defer a.free(parent);
            const absolute = try std.fs.path.join(a, &.{ parent, path });
            a.free(path);
            path = absolute;
        }
        var check = try verifyExecutable(a, path, timeout_ms, &env, cwd, cancel);
        if (!check.available) return check;
        if (!isOpenCode2(check.version)) {
            errdefer check.deinit(a);
            check.available = false;
            check.diagnostic = try a.dupe(u8, "OpenCode 2 required. Install the native CLI or select the opencode2 executable.");
            return check;
        }
        verified = check;
    }

    // Keep network checks and independent runtimes concurrent. AGY's CLI probes
    // share a writable home. OpenCode's two standalone servers can race each
    // other bootstrapping or migrating the same profile database.
    const LatestJob = struct {
        cancel: command.Cancel,
        a: Allocator,
        id: []const u8,
        home: ?[]const u8,
        codex_home: ?[]const u8,
        timeout_ms: u32,
        out: version_check.VersionCheckResult = .{},

        fn run(self: *@This()) void {
            self.out = version_check.checkLatestVersionAlloc(self.a, self.id, "", self.home, self.codex_home, self.timeout_ms, self.cancel) catch .{};
        }
    };
    const AuthJob = struct {
        cancel: command.Cancel,
        a: Allocator,
        id: []const u8,
        path: []const u8,
        env: *const std.process.Environ.Map,
        settings: ?std.json.Value,
        data_dir: []const u8,
        timeout_ms: i64,
        allow_cli: bool,
        out: auth_probe.StatusProbeResult = .{},

        fn run(self: *@This()) void {
            self.out = auth_probe.probeRuntimeStatusAlloc(self.a, self.id, self.path, self.env, self.settings, self.data_dir, self.timeout_ms, self.allow_cli, self.cancel) catch .{};
        }
    };

    const ModelsJob = struct {
        cancel: command.Cancel,
        a: Allocator,
        spec: *const RuntimeSpec,
        path: []const u8,
        env: *const std.process.Environ.Map,
        settings: ?std.json.Value,
        data_dir: []const u8,
        timeout_ms: i64,
        out: []u8 = &.{},
        auth_error: enum { none, expired, verification_required } = .none,

        fn run(self: *@This()) void {
            if (std.mem.eql(u8, self.spec.id, "agy")) {
                self.out = probeAgyModelsJsonAlloc(self.a, self.path, self.env, self.settings, self.data_dir, self.timeout_ms, self.cancel) catch |err| blk: {
                    if (err == error.VerificationRequired) self.auth_error = .verification_required else if (err == error.AuthFailed) self.auth_error = .expired;
                    break :blk &.{};
                };
            } else if (std.mem.eql(u8, self.spec.id, "codex")) {
                self.out = probeCodexModelsJsonAlloc(self.a, self.path, self.env, self.settings, self.data_dir, self.timeout_ms, self.cancel) catch |err| blk: {
                    if (err == error.AuthFailed) self.auth_error = .expired;
                    break :blk &.{};
                };
            } else if (std.mem.eql(u8, self.spec.id, "claude")) {
                self.out = probeClaudeModelsJsonAlloc(self.a, self.path, self.env, self.settings, self.timeout_ms, self.cancel) catch |err| blk: {
                    if (err == error.AuthFailed) self.auth_error = .expired;
                    break :blk &.{};
                };
            } else if (std.mem.eql(u8, self.spec.id, "pi")) {
                self.out = probePiModelsJsonAlloc(self.a, self.path, self.env, self.settings, self.timeout_ms, self.cancel) catch &.{};
            } else if (self.spec.models_argv.len > 0) {
                self.out = probeListModelsJsonAlloc(self.a, self.spec, self.path, self.env, self.data_dir, self.timeout_ms, self.cancel) catch &.{};
            }
        }
    };

    var latest_job: LatestJob = .{
        .cancel = cancel,
        .a = a,
        .id = spec.id,
        .home = auth_probe.homeDirFromEnv(child_env),
        .codex_home = child_env.get("CODEX_HOME"),
        .timeout_ms = @intCast(@min(@max(timeout_ms, 1000), 3500)),
    };
    var auth_job: AuthJob = .{
        .cancel = cancel,
        .a = a,
        .id = spec.id,
        .path = path,
        .env = child_env,
        .settings = settings,
        .data_dir = data_dir,
        .timeout_ms = timeout_ms,
        .allow_cli = probe_auth_cli,
    };
    var models_job: ModelsJob = .{
        .cancel = cancel,
        .a = a,
        .spec = spec,
        .path = path,
        .env = child_env,
        .settings = settings,
        .data_dir = data_dir,
        .timeout_ms = @min(@max(timeout_ms, 3000), 25_000),
    };

    const is_agy = std.mem.eql(u8, spec.id, "agy");
    const serial_profile = is_agy or is_oc;
    const want_models = probe_auth_cli and (is_agy or
        std.mem.eql(u8, spec.id, "codex") or
        std.mem.eql(u8, spec.id, "claude") or
        std.mem.eql(u8, spec.id, "pi") or
        spec.models_argv.len > 0);
    defer latest_job.out.deinit(a);
    defer auth_job.out.deinit(a);
    defer if (models_job.out.len > 0) a.free(models_job.out);

    const latest_th = if (probe_network) std.Thread.spawn(shared.worker_thread, LatestJob.run, .{&latest_job}) catch null else null;
    var res = checks: {
        defer if (latest_th) |th| th.join();
        // Dim reads one local file. Its path depends on the verified CLI channel.
        const is_dim = std.mem.eql(u8, spec.id, "dim");
        const auth_th = if (is_dim or serial_profile) null else std.Thread.spawn(shared.worker_thread, AuthJob.run, .{&auth_job}) catch null;
        const models_th = if (want_models and !serial_profile) std.Thread.spawn(shared.worker_thread, ModelsJob.run, .{&models_job}) catch null else null;
        // Join before propagating errors since jobs borrow this stack and environment.
        const verification = if (verified) |check| check else verifyExecutable(a, path, timeout_ms, child_env, null, cancel);
        if (auth_th) |th| th.join();
        if (models_th) |th| th.join();
        const check = try verification;
        if (check.available and !command.canceled(cancel)) {
            if (is_dim) {
                auth_job.out = auth_probe.probeDimStatusAlloc(a, path, child_env, settings, data_dir, check.version) catch .{};
            } else if (auth_th == null) auth_job.run();
            if (models_th == null and want_models and !command.canceled(cancel)) models_job.run();
        }
        break :checks check;
    };
    errdefer res.deinit(a);
    if (command.canceled(cancel)) return error.Canceled;
    // A CLI that is slow to print its version still runs (a wrapper such as
    // ccp starts a proxy first): the status probe keeps it available with an
    // unknown version. Install checks (verifyExecutableAlloc) need a version.
    if (res.timed_out) res.available = true;
    res.launch_json = launchPreviewAlloc(a, spec, settings, path);
    if (res.available) {
        if (latest_th == null and probe_network) latest_job.run();
        if (latest_job.out.latest.len > 0) {
            res.latest_version = latest_job.out.latest;
            latest_job.out.latest = &.{};
            res.update_available = version_check.isNewerVersion(res.version, res.latest_version);
        }
        if (auth_job.out.account != null) {
            res.account = auth_job.out.account;
            auth_job.out.account = null;
        }
        // The model worker was launched alongside the old account probe.
        // Its response (including a 401) cannot be used for the new login.
        if (auth_job.out.account_changed) {
            res.account_changed = true;
            return res;
        }
        if (auth_job.out.quota != null) {
            res.quota = auth_job.out.quota;
            auth_job.out.quota = null;
        }
        if (models_job.out.len > 0) {
            res.models_json = models_job.out;
            models_job.out = &.{};
        }
        // Cross-validate live model probe auth errors against account status for single-account runtimes.
        // If `auth_job` already proved live upstream auth (e.g. fetched fresh quota after a transparent
        // token refresh), do not let an earlier racing model-list 401 mark the account expired.
        if (models_job.auth_error != .none and !std.mem.eql(u8, spec.id, "pi") and !std.mem.eql(u8, spec.id, "opencode")) {
            const auth_proved_live = res.quota != null and if (res.account) |acc| acc.isUsable() else false;
            if (auth_proved_live) {
                if (std.mem.eql(u8, spec.id, "codex") and res.models_json.len == 0) {
                    if (probeCodexModelsJsonAlloc(a, path, child_env, settings, data_dir, @min(@max(timeout_ms, 3000), 12_000), cancel)) |retried| {
                        res.models_json = retried;
                    } else |err| {
                        // A second explicit rejection invalidates stale cached
                        // models even though the quota request succeeded.
                        if (err == error.AuthFailed) res.models_json = try a.dupe(u8, "[]");
                    }
                }
            } else {
                if (res.account == null) res.account = .{};
                const acc = &res.account.?;
                if (!acc.isExpired()) {
                    const code = if (models_job.auth_error == .verification_required) "verification_required" else "expired";
                    const msg = if (models_job.auth_error == .verification_required)
                        "Account requires verification. Sign in again to restore access."
                    else
                        "Account session expired or unauthorized. Sign in again.";
                    acc.markExpired(a, code, msg) catch {};
                }
                if (res.quota) |*q| {
                    q.deinit(a);
                    res.quota = null;
                }
                if (res.models_json.len > 0) {
                    a.free(res.models_json);
                    res.models_json = &.{};
                }
            }
        }
    }
    return res;
}

fn jsonAccountIsExpired(acc_obj: std.json.ObjectMap) bool {
    if (acc_obj.get("needs_relogin")) |v| if (v == .bool and v.bool) return true;
    const st = jsonStrField(acc_obj, "status");
    return std.ascii.eqlIgnoreCase(st, "expired") or
        std.ascii.eqlIgnoreCase(st, "verification_required") or
        std.ascii.eqlIgnoreCase(st, "needs_auth") or
        std.ascii.eqlIgnoreCase(st, "invalid");
}

fn jsonAccountIsUsable(acc_obj: std.json.ObjectMap) bool {
    const logged = if (acc_obj.get("logged_in")) |v| (v == .bool and v.bool) else false;
    return logged and !jsonAccountIsExpired(acc_obj);
}

fn jsonOAuthProviderIsExpired(op_obj: std.json.ObjectMap) bool {
    if (op_obj.get("needs_relogin")) |v| if (v == .bool and v.bool) return true;
    const auth_t = jsonStrField(op_obj, "auth_type");
    if (std.ascii.eqlIgnoreCase(auth_t, "needs_auth")) return true;
    const st = jsonStrField(op_obj, "status");
    return std.ascii.eqlIgnoreCase(st, "expired") or
        std.ascii.eqlIgnoreCase(st, "needs_auth") or
        std.ascii.eqlIgnoreCase(st, "verification_required") or
        std.ascii.eqlIgnoreCase(st, "invalid");
}

fn modelBelongsToExpiredOAuth(
    runtime_id: []const u8,
    model_id: []const u8,
    live_acc: ?*const auth_probe.AccountInfo,
    cached_acc: ?std.json.ObjectMap,
) bool {
    const slash = std.mem.indexOfScalar(u8, model_id, '/') orelse return false;
    if (slash == 0 or slash + 1 >= model_id.len) return false;
    const raw_prefix = model_id[0..slash];
    // OpenCode's built-in `opencode/*` free models never depend on OAuth credentials.
    if (std.ascii.eqlIgnoreCase(runtime_id, "opencode") and std.ascii.eqlIgnoreCase(raw_prefix, "opencode")) {
        return false;
    }
    const target = auth_probe.canonicalOAuthProviderId(runtime_id, raw_prefix);
    var saw_expired = false;
    var saw_usable = false;
    if (live_acc) |acc| {
        for (acc.oauth_providers) |*op| {
            const op_canon = auth_probe.canonicalOAuthProviderId(runtime_id, op.id);
            if (!std.ascii.eqlIgnoreCase(op_canon, target)) continue;
            if (op.isUsable()) {
                saw_usable = true;
            } else if (op.isExpired()) {
                saw_expired = true;
            }
        }
        return saw_expired and !saw_usable;
    }
    if (cached_acc) |ao| {
        const list_v = ao.get("oauth_providers") orelse return false;
        if (list_v != .array) return false;
        for (list_v.array.items) |item| {
            if (item != .object) continue;
            const op_id = jsonStrField(item.object, "id");
            const op_canon = auth_probe.canonicalOAuthProviderId(runtime_id, op_id);
            if (!std.ascii.eqlIgnoreCase(op_canon, target)) continue;
            const expired = jsonOAuthProviderIsExpired(item.object);
            const conn = if (item.object.get("connected")) |v| (v == .bool and v.bool) else false;
            if (conn and !expired) {
                saw_usable = true;
            } else if (expired) {
                saw_expired = true;
            }
        }
    }
    return saw_expired and !saw_usable;
}

/// Filter a `[]ModelInfo` JSON value/slice according to the runtime's account status:
/// - Single-account runtimes (`codex`, `claude`, `agy`, `dim`): when account is known and
///   expired/unusable, strip non-custom official models so expired logins never expose models.
/// - Multi-OAuth runtimes (`pi`, `opencode`): strip models whose OAuth provider expired (while
///   preserving valid providers, custom providers, and OpenCode's built-in `opencode/*` free models).
fn filterModelsValueForAccountAlloc(
    a: Allocator,
    runtime_id: []const u8,
    models_val: std.json.Value,
    has_account: bool,
    account_usable: bool,
    live_acc: ?*const auth_probe.AccountInfo,
    cached_acc: ?std.json.ObjectMap,
) !?[]u8 {
    if (models_val != .array) return null;
    const is_opencode = std.mem.eql(u8, runtime_id, "opencode");
    const is_pi = std.mem.eql(u8, runtime_id, "pi");
    const strip_official = has_account and !account_usable and !is_opencode;

    var rb: shared.json_raw.RawBuilder = .{};
    errdefer rb.deinit(a);
    try rb.beginArray(a);
    var first = true;
    var kept: usize = 0;
    for (models_val.array.items) |item| {
        if (item != .object) continue;
        const custom_id = jsonStrField(item.object, "custom_provider_id");
        const mid = jsonStrField(item.object, "id");
        if (custom_id.len == 0) {
            if (strip_official) continue;
            if ((is_pi or is_opencode) and modelBelongsToExpiredOAuth(runtime_id, mid, live_acc, cached_acc)) continue;
        }
        const raw_item = try std.json.Stringify.valueAlloc(a, item, .{});
        defer a.free(raw_item);
        if (!first) try rb.appendByte(a, ',') else first = false;
        try rb.appendRaw(a, raw_item);
        kept += 1;
    }
    try rb.endArray(a);
    if (kept == 0) {
        rb.deinit(a);
        return null;
    }
    return try rb.buf.toOwnedSlice(a);
}

/// Serialize one runtime entry in the Go `agent.Info` / GUI `RuntimeInfo` shape.
/// `extra` (optional) is a previously cached Info object whose rich catalog fields
/// (Models, Commands, Launch, and fallback Account/Quota/LatestVersion when live checks fail)
/// are preserved when the runtime is still available.
pub fn infoJsonAlloc(a: Allocator, spec: *const RuntimeSpec, r: *const ProbeResult, extra: ?std.json.Value) ![]u8 {
    var rb: shared.json_raw.RawBuilder = .{};
    errdefer rb.deinit(a);
    var f = true;
    try rb.beginObject(a);
    try rb.fieldString(a, &f, "ID", spec.id);
    try rb.fieldString(a, &f, "Name", spec.name);
    try rb.fieldString(a, &f, "Path", r.path);
    try rb.fieldString(a, &f, "Version", r.version);
    try rb.fieldString(a, &f, "Diagnostic", if (r.available) spec.diagnostic else r.diagnostic);
    try rb.fieldBool(a, &f, "Available", r.available);
    try rb.fieldRaw(a, &f, "Capabilities", spec.capabilities);
    // Go ProbeWith sets Launch for every runtime, also when the CLI is missing.
    if (r.launch_json.len > 0) try rb.fieldRaw(a, &f, "Launch", r.launch_json);
    if (r.available) {
        const extra_obj: ?std.json.ObjectMap = if (extra) |ev| (if (ev == .object) ev.object else null) else null;

        // LatestVersion + UpdateAvailable: prefer live result; if offline, recompute UpdateAvailable
        // against cached LatestVersion rather than trusting a stale boolean.
        const latest_ver: []const u8 = if (r.latest_version.len > 0)
            r.latest_version
        else if (extra_obj) |eo| blk: {
            if (eo.get("LatestVersion")) |lv| if (lv == .string) break :blk std.mem.trim(u8, lv.string, " \t\r\n");
            break :blk "";
        } else "";
        if (latest_ver.len > 0) {
            const upd = if (r.latest_version.len > 0) r.update_available else version_check.isNewerVersion(r.version, latest_ver);
            try rb.fieldString(a, &f, "LatestVersion", latest_ver);
            try rb.fieldBool(a, &f, "UpdateAvailable", upd);
        }

        // Account: prefer fresh probe; fall back to cached entry only when live status was inconclusive.
        var has_account = false;
        var account_usable = false;
        var live_acc_ptr: ?*const auth_probe.AccountInfo = null;
        var cached_acc_obj: ?std.json.ObjectMap = null;
        if (r.account) |*acc| {
            has_account = true;
            account_usable = acc.isUsable();
            live_acc_ptr = acc;
            const acc_raw = try acc.toJsonAlloc(a);
            defer a.free(acc_raw);
            try rb.fieldRaw(a, &f, "Account", acc_raw);
        } else if (extra_obj) |eo| {
            if (eo.get("Account")) |v| if (v != .null) {
                has_account = true;
                if (v == .object) {
                    cached_acc_obj = v.object;
                    account_usable = jsonAccountIsUsable(v.object);
                }
                const raw = try std.json.Stringify.valueAlloc(a, v, .{});
                defer a.free(raw);
                try rb.fieldRaw(a, &f, "Account", raw);
            };
        }

        // A cached quota may only follow the same account and workspace.
        if (r.quota) |*q| {
            if (account_usable or !has_account) {
                const q_raw = try q.toJsonAlloc(a);
                defer a.free(q_raw);
                try rb.fieldRaw(a, &f, "Quota", q_raw);
            }
        } else if (account_usable and !r.account_changed) {
            if (extra_obj) |eo| {
                const same_login = if (live_acc_ptr) |acc| acc.canReuseQuota(eo.get("Account")) else true;
                if (eo.get("Quota")) |v| if (same_login and v != .null) {
                    const raw = try std.json.Stringify.valueAlloc(a, v, .{});
                    defer a.free(raw);
                    try rb.fieldRaw(a, &f, "Quota", raw);
                };
            }
        }

        // Models: filter out models belonging to expired/unusable accounts or expired OAuth providers.
        if (r.models_json.len > 0) {
            if (std.json.parseFromSlice(std.json.Value, a, r.models_json, .{})) |parsed_m| {
                defer parsed_m.deinit();
                if (try filterModelsValueForAccountAlloc(a, spec.id, parsed_m.value, has_account, account_usable, live_acc_ptr, cached_acc_obj)) |filtered| {
                    defer a.free(filtered);
                    try rb.fieldRaw(a, &f, "Models", filtered);
                }
            } else |_| {
                if (!has_account or account_usable or std.mem.eql(u8, spec.id, "opencode")) {
                    try rb.fieldRaw(a, &f, "Models", r.models_json);
                }
            }
        } else if (extra_obj) |eo| {
            if (eo.get("Models")) |v| if (!r.account_changed and v != .null) {
                if (try filterModelsValueForAccountAlloc(a, spec.id, v, has_account, account_usable, live_acc_ptr, cached_acc_obj)) |filtered| {
                    defer a.free(filtered);
                    try rb.fieldRaw(a, &f, "Models", filtered);
                }
            };
        }

        if (extra_obj) |eo| {
            inline for (.{ "Commands", "Launch" }) |k| {
                const fresh = std.mem.eql(u8, k, "Launch") and r.launch_json.len > 0;
                if (!fresh) {
                    if (eo.get(k)) |v| if (v != .null) {
                        const raw = try std.json.Stringify.valueAlloc(a, v, .{});
                        defer a.free(raw);
                        try rb.fieldRaw(a, &f, k, raw);
                    };
                }
            }
        }
    }
    try rb.endObject(a);
    return rb.buf.toOwnedSlice(a);
}

/// Builds the Launch preview for a probe result. A failure gives an empty
/// slice, so the probe still reports the runtime.
fn launchPreviewAlloc(a: Allocator, spec: *const RuntimeSpec, settings: ?std.json.Value, path: []const u8) []u8 {
    const cfg = preview.configFromSettings(settings, spec.id);
    return preview.previewJsonAlloc(a, spec.id, .{}, cfg, path) catch &.{};
}

const ProbeJob = struct {
    a: Allocator,
    spec: *const RuntimeSpec,
    configured: []const u8,
    dirs: []const []const u8,
    child_env: *const std.process.Environ.Map,
    settings: ?std.json.Value,
    data_dir: []const u8,
    timeout_ms: i64,
    probe_network: bool,
    probe_auth_cli: bool,
    cancel: command.Cancel,
    result: ProbeResult = .{},
    failure: ?anyerror = null,

    fn run(job: *ProbeJob) void {
        job.result = probeRuntimeAlloc(
            job.a,
            job.spec,
            job.configured,
            job.dirs,
            job.child_env,
            job.settings,
            job.data_dir,
            job.timeout_ms,
            job.probe_network,
            job.probe_auth_cli,
            job.cancel,
        ) catch |err| {
            job.failure = err;
            return;
        };
    }
};

/// `spec.env_override` value, or "" when the spec has none or it is unset.
fn envOverrideExecutable(env: *const Env, spec: *const RuntimeSpec) []const u8 {
    if (spec.env_override.len == 0) return "";
    return env.get(spec.env_override) orelse "";
}

/// Settings executable first, then the spec's environment override.
pub fn configuredOrEnvExecutable(env: *const Env, settings: ?std.json.Value, spec: *const RuntimeSpec) []const u8 {
    const cfg = configuredExecutable(settings, spec.id);
    if (cfg.len > 0) return cfg;
    return envOverrideExecutable(env, spec);
}

fn configuredExecutable(settings: ?std.json.Value, id: []const u8) []const u8 {
    const root = settings orelse return "";
    if (root != .object) return "";
    const s = root.object.get("settings") orelse root;
    if (s != .object) return "";
    const rts = s.object.get("runtimes") orelse return "";
    if (rts != .object) return "";
    const rt = rts.object.get(id) orelse return "";
    if (rt != .object) return "";
    const exe = rt.object.get("executable") orelse return "";
    return if (exe == .string) exe.string else "";
}

/// Probe every runtime (concurrently) and return the `probe` RPC map
/// `{ "<id>": RuntimeInfo, ... }`. `only` restricts re-probing to one runtime (others are
/// copied from `previous_json`). `settings_json` supplies per-runtime `executable` overrides.
pub fn probeAllJsonAlloc(a: Allocator, data_dir: []const u8, previous_json: []const u8, settings_json: []const u8, only: []const u8, timeout_ms: i64) ![]u8 {
    return probeAllCancelable(a, data_dir, previous_json, settings_json, only, timeout_ms, null);
}

pub fn probeAllCancelable(a: Allocator, data_dir: []const u8, previous_json: []const u8, settings_json: []const u8, only: []const u8, timeout_ms: i64, cancel: command.Cancel) ![]u8 {
    var env = try Env.initProcess(a);
    env.cancel = cancel;
    defer env.deinit();
    // Restrict GUI integration tests to fixture executables even on hosts with a registry PATH.
    if (env.get("KEPHAL_TEST_RUNTIME_DIR")) |dir| {
        var fixture = Env.initEmpty(a);
        defer fixture.deinit();
        fixture.path_only = true;
        fixture.cancel = cancel;
        try fixture.map.put("PATH", dir);
        try fixture.map.put("KEPHAL_TEST_RUNTIME_DIR", dir);
        return probeAllWithEnvJsonAlloc(a, &fixture, data_dir, previous_json, settings_json, only, timeout_ms);
    }
    return probeAllWithEnvJsonAlloc(a, &env, data_dir, previous_json, settings_json, only, timeout_ms);
}

pub fn probeAllWithEnvJsonAlloc(a: Allocator, env: *const Env, data_dir: []const u8, previous_json: []const u8, settings_json: []const u8, only: []const u8, timeout_ms: i64) ![]u8 {
    var prev = std.json.parseFromSlice(std.json.Value, a, if (previous_json.len > 0) previous_json else "{}", .{}) catch null;
    defer if (prev) |*p| p.deinit();
    var settings = std.json.parseFromSlice(std.json.Value, a, if (settings_json.len > 0) settings_json else "{}", .{}) catch null;
    defer if (settings) |*s| s.deinit();
    const settings_v: ?std.json.Value = if (settings) |s| s.value else null;

    const dirs = try searchDirsAlloc(a, env);
    defer freeDirs(a, dirs);
    var child_env = try env.map.clone(a);
    defer child_env.deinit();
    try prepareChildEnv(a, &child_env, dirs);

    var jobs: [runtime_specs.len]ProbeJob = undefined;
    var threads: [runtime_specs.len]?std.Thread = @splat(null);
    var cached: [runtime_specs.len]?std.json.Value = @splat(null);
    for (&runtime_specs, 0..) |*spec, i| {
        jobs[i] = .{
            .a = a,
            .spec = spec,
            .configured = configuredOrEnvExecutable(env, settings_v, spec),
            .dirs = dirs,
            .child_env = &child_env,
            .settings = settings_v,
            .data_dir = data_dir,
            .timeout_ms = timeout_ms,
            .probe_network = env.probe_network,
            .probe_auth_cli = env.probe_auth_cli,
            .cancel = env.cancel,
        };
        if (prev) |p| {
            if (p.value == .object) cached[i] = p.value.object.get(spec.id);
        }
        if (only.len > 0 and !std.mem.eql(u8, only, spec.id) and cached[i] != null) continue;
        threads[i] = std.Thread.spawn(shared.worker_thread, ProbeJob.run, .{&jobs[i]}) catch blk: {
            jobs[i].run();
            break :blk null;
        };
    }
    for (threads) |t| if (t) |th| th.join();
    defer for (&jobs) |*j| j.result.deinit(a);
    if (command.canceled(env.cancel)) return error.Canceled;

    var rb: shared.json_raw.RawBuilder = .{};
    errdefer rb.deinit(a);
    var f = true;
    try rb.beginObject(a);
    for (&runtime_specs, 0..) |*spec, i| {
        if (jobs[i].failure) |err| return err;
        const prev_entry = cached[i];
        if (only.len > 0 and !std.mem.eql(u8, only, spec.id)) {
            if (prev_entry) |entry| {
                const raw = try std.json.Stringify.valueAlloc(a, entry, .{});
                defer a.free(raw);
                try rb.fieldRaw(a, &f, spec.id, raw);
                continue;
            }
        }
        const result = &jobs[i].result;
        if (try reuseTimedOutVersion(a, result, prev_entry)) |cached_entry| {
            const raw = try std.json.Stringify.valueAlloc(a, cached_entry, .{});
            defer a.free(raw);
            try rb.fieldRaw(a, &f, spec.id, raw);
            continue;
        }
        const info = try infoJsonAlloc(a, spec, result, prev_entry);
        defer a.free(info);
        try rb.fieldRaw(a, &f, spec.id, info);
    }
    try rb.endObject(a);
    return rb.buf.toOwnedSlice(a);
}

/// OpenCode requires a verified version before running any other probes.
/// Other runtimes can have fresh account, quota and model data even when
/// the version check timed out. Only reuse the version in that case.
fn reuseTimedOutVersion(a: Allocator, result: *ProbeResult, previous: ?std.json.Value) !?std.json.Value {
    if (!result.timed_out or result.path.len == 0) return null;
    const entry = previous orelse return null;
    if (entry != .object) return null;
    const available = entry.object.get("Available") orelse return null;
    if (available != .bool or !available.bool or !eqlPath(jsonStrField(entry.object, "Path"), result.path)) return null;
    if (!result.available) return entry;
    const version = jsonStrField(entry.object, "Version");
    if (version.len > 0 and result.version.len == 0) {
        result.version = try a.dupe(u8, version);
        result.update_available = version_check.isNewerVersion(version, result.latest_version);
    }
    return null;
}

/// Fast in-memory catalog update once an install or upgrade has already
/// verified `path` and `ver`. Preserves all other runtimes and any existing
/// cached fields for `runtime_id`, immediately marking it `Available = true`
/// with fresh `Path`, `Version`, `Launch`, and recomputed `UpdateAvailable`.
pub fn mergeVerifiedRuntimeJsonAlloc(
    a: Allocator,
    previous_json: []const u8,
    settings_json: []const u8,
    runtime_id: []const u8,
    path: []const u8,
    ver: []const u8,
) ![]u8 {
    const target_spec = findSpec(runtime_id) orelse return error.InvalidParams;
    var prev = std.json.parseFromSlice(std.json.Value, a, if (previous_json.len > 0) previous_json else "{}", .{}) catch null;
    defer if (prev) |*p| p.deinit();
    var settings = std.json.parseFromSlice(std.json.Value, a, if (settings_json.len > 0) settings_json else "{}", .{}) catch null;
    defer if (settings) |*s| s.deinit();
    const settings_v: ?std.json.Value = if (settings) |s| s.value else null;

    var res: ProbeResult = .{
        .path = try a.dupe(u8, path),
        .version = try a.dupe(u8, ver),
        .available = true,
        .launch_json = launchPreviewAlloc(a, target_spec, settings_v, path),
    };
    defer res.deinit(a);

    var rb: shared.json_raw.RawBuilder = .{};
    errdefer rb.deinit(a);
    var f = true;
    try rb.beginObject(a);
    for (&runtime_specs) |*spec| {
        const prev_entry: ?std.json.Value = if (prev) |p|
            (if (p.value == .object) p.value.object.get(spec.id) else null)
        else
            null;
        if (std.mem.eql(u8, spec.id, runtime_id)) {
            const info = try infoJsonAlloc(a, spec, &res, prev_entry);
            defer a.free(info);
            try rb.fieldRaw(a, &f, spec.id, info);
        } else if (prev_entry) |entry| {
            const raw = try std.json.Stringify.valueAlloc(a, entry, .{});
            defer a.free(raw);
            try rb.fieldRaw(a, &f, spec.id, raw);
        }
    }
    try rb.endObject(a);
    return rb.buf.toOwnedSlice(a);
}

/// Keep the list_agents wire format while exposing only verified installations.
pub fn availableAgentsJsonAlloc(a: Allocator, catalog: []const u8) ![]u8 {
    const parsed = try shared.protocol.parse(std.json.ArrayHashMap(struct { Available: bool = false }), a, catalog);
    defer parsed.deinit();
    var ids: std.ArrayList([]const u8) = .empty;
    defer ids.deinit(a);
    for ([_][]const u8{ "codex", "claude", "pi", "dim", "agy", "opencode" }) |id| {
        if (parsed.value.map.get(id)) |info| {
            if (info.Available) try ids.append(a, id);
        }
    }
    return std.json.Stringify.valueAlloc(a, .{ .agents = ids.items }, .{});
}

// ── Tests ────────────────────────────────────────────────────────────────────

const testing = std.testing;

test "Env reads process environment with case-insensitive keys on Windows" {
    var env = try Env.initProcess(testing.allocator);
    defer env.deinit();
    try testing.expect(env.get("PATH") != null);
    if (is_windows) {
        try testing.expect(env.get("path") != null);
        try testing.expect(env.get("USERPROFILE") != null);
    }
}

test "resolveInDirs prefers native .exe over earlier .cmd shim and skips .ps1" {
    if (!is_windows) return error.SkipZigTest;
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.createDir(io, "one", .default_dir);
    try tmp.dir.createDir(io, "two", .default_dir);
    const d1 = try tmp.dir.realPathFileAlloc(io, "one", a);
    defer a.free(d1);
    const d2 = try tmp.dir.realPathFileAlloc(io, "two", a);
    defer a.free(d2);
    try tmp.dir.writeFile(io, .{ .sub_path = "one/fakeagent.ps1", .data = "Write-Output hi" });
    try tmp.dir.writeFile(io, .{ .sub_path = "one/fakeagent.cmd", .data = "@echo off\r\necho 9.9.9\r\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "two/fakeagent.exe", .data = "MZ" });
    const dirs = [_][]const u8{ d1, d2 };
    const got = (try resolveInDirsAlloc(a, "fakeagent", &dirs, ".COM;.EXE;.BAT;.CMD;.VBS;.JS;.PS1")).?;
    defer a.free(got);
    try testing.expect(std.mem.endsWith(u8, got, "fakeagent.exe"));
    try testing.expect(std.mem.startsWith(u8, got, d2));

    // Only a .ps1 => not spawnable => not found; with a .cmd shim => found.
    try tmp.dir.writeFile(io, .{ .sub_path = "one/onlyps.ps1", .data = "x" });
    try testing.expect((try resolveInDirsAlloc(a, "onlyps", &dirs, ".COM;.EXE;.PS1")) == null);
    const shim = (try resolveInDirsAlloc(a, "fakeagent", &[_][]const u8{d1}, ".COM;.EXE;.BAT;.CMD")).?;
    defer a.free(shim);
    try testing.expect(std.ascii.endsWithIgnoreCase(shim, "fakeagent.cmd"));
    // Missing entirely.
    try testing.expect((try resolveInDirsAlloc(a, "definitely-not-a-cli-xyz", &dirs, null)) == null);
}

test "searchDirs includes PATH entries and npm global shim folder" {
    const a = testing.allocator;
    var env = Env.initEmpty(a);
    defer env.deinit();
    if (is_windows) {
        try env.map.put("Path", "C:\\one;\"C:\\two\";;C:\\ONE\\");
        try env.map.put("APPDATA", "C:\\Users\\u\\AppData\\Roaming");
        try env.map.put("USERPROFILE", "C:\\Users\\u");
    } else {
        try env.map.put("PATH", "/one:/two::/one/");
        try env.map.put("HOME", "/home/u");
    }
    const dirs = try searchDirsAlloc(a, &env);
    defer freeDirs(a, dirs);
    try testing.expect(dirs.len >= 3);
    try testing.expectEqualStrings(if (is_windows) "C:\\one" else "/one", dirs[0]);
    try testing.expectEqualStrings(if (is_windows) "C:\\two" else "/two", dirs[1]);
    var saw_npm = false;
    var saw_local = false;
    for (dirs) |d| {
        if (is_windows and std.mem.eql(u8, d, "C:\\Users\\u\\AppData\\Roaming\\npm")) saw_npm = true;
        if (std.mem.endsWith(u8, d, if (is_windows) "\\.local\\bin" else "/.local/bin")) saw_local = true;
    }
    if (is_windows) try testing.expect(saw_npm);
    try testing.expect(saw_local);
    // ";C:\ONE\" deduplicated against "C:\one" (case-insensitive on Windows).
    var ones: usize = 0;
    for (dirs) |d| {
        if (eqlPath(d, if (is_windows) "C:\\one" else "/one")) ones += 1;
    }
    try testing.expectEqual(@as(usize, 1), ones);
}

test "probe reports available runtime with path+version and unavailable runtime with diagnostic" {
    const a = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "agent tools & %TEMP%", .default_dir);
    const d = try tmp.dir.realPathFileAlloc(io, "agent tools & %TEMP%", a);
    defer a.free(d);
    const name = if (is_windows) "codex.cmd" else "codex";
    const path = try std.fs.path.join(a, &.{ d, name });
    defer a.free(path);
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = path,
        .data = if (is_windows) "@echo off\r\necho codex-cli 9.8.7\r\n" else "#!/bin/sh\necho codex-cli 9.8.7\n",
        .flags = .{ .permissions = .executable_file },
    });
    var env = Env.initEmpty(a);
    defer env.deinit();
    try env.map.put("PATH", d);
    try env.map.put("PATHEXT", ".COM;.EXE;.BAT;.CMD");
    var penv = try Env.initProcess(a);
    defer penv.deinit();
    if (penv.get("SystemRoot")) |sr| try env.map.put("SystemRoot", sr);
    if (penv.get("ComSpec")) |cs| try env.map.put("ComSpec", cs);

    const spec = findSpec("codex").?;
    var r = try probeRuntimeAlloc(a, spec, "", &.{d}, &env.map, null, "", 5000, false, false, null);
    defer r.deinit(a);
    try testing.expect(r.available);
    try testing.expectEqualStrings(path, r.path);
    try testing.expectEqualStrings("codex-cli 9.8.7", r.version);

    const info = try infoJsonAlloc(a, spec, &r, null);
    defer a.free(info);
    const P = struct { ID: []const u8 = "", Name: []const u8 = "", Path: []const u8 = "", Version: []const u8 = "", Available: bool = false };
    const parsed = try std.json.parseFromSlice(P, a, info, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try testing.expect(parsed.value.Available);
    try testing.expectEqualStrings("Codex", parsed.value.Name);
    try testing.expectEqualStrings("codex-cli 9.8.7", parsed.value.Version);

    var missing = try probeRuntimeAlloc(a, findSpec("claude").?, "", &.{d}, &env.map, null, "", 5000, false, false, null);
    defer missing.deinit(a);
    try testing.expect(!missing.available);
    try testing.expect(missing.diagnostic.len > 0);
}

test "macOS OpenCode discovery stays inside a dedicated home and reuses profile data across restarts" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    defer a.free(root);
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "opencode",
        .flags = .{ .permissions = .executable_file },
        .data =
        \\#!/bin/sh
        \\set -eu
        \\profile="$TEST_ROOT/runtime-profiles/opencode"
        \\test "$HOME" = "$profile/probe"
        \\test "$PWD" = "$HOME"
        \\test "$(pwd -P)" = "$HOME"
        \\test -z "${OLDPWD:-}"
        \\test "$XDG_CONFIG_HOME" = "$profile/config"
        \\test "$XDG_CACHE_HOME" = "$profile/cache"
        \\test "$XDG_DATA_HOME" = "$profile/data"
        \\test "$XDG_STATE_HOME" = "$profile/state"
        \\case "$1" in
        \\  --version) echo '2.6.3' ;;
        \\  auth)
        \\    test -f "$XDG_DATA_HOME/fixture"
        \\    : > "$XDG_DATA_HOME/initialized"
        \\    echo '[{"id":"openai","connections":[{"type":"credential","id":"cred_test","method":"oauth"}]}]' ;;
        \\  models)
        \\    test -f "$XDG_DATA_HOME/initialized"
        \\    echo 'openai/test-model' ;;
        \\  *) exit 1 ;;
        \\esac
        ,
    });
    var env = Env.initEmpty(a);
    defer env.deinit();
    try env.map.put("PATH", root);
    try env.map.put("TEST_ROOT", root);
    try env.map.put("HOME", root);
    try env.map.put("PWD", root);
    try env.map.put("OLDPWD", root);
    try tmp.dir.createDirPath(testing.io, "runtime-profiles/opencode/data");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "runtime-profiles/opencode/data/fixture", .data = "" });
    for (0..2) |_| {
        var result = try probeRuntimeAlloc(a, findSpec("opencode").?, "", &.{root}, &env.map, null, root, 5000, false, true, null);
        defer result.deinit(a);
        try testing.expect(result.available);
        try testing.expect(result.account != null and result.account.?.logged_in);
        try testing.expect(std.mem.indexOf(u8, result.models_json, "openai/test-model") != null);
        try testing.expectEqualStrings(root, env.map.get("HOME").?);
        try testing.expectEqualStrings(root, env.map.get("PWD").?);
        try testing.expectEqualStrings(root, env.map.get("OLDPWD").?);
    }
}

test "AGY discovery verifies the CLI and finishes usage before starting ACP" {
    if (is_windows) return error.SkipZigTest;
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    defer a.free(root);
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "agy",
        .flags = .{ .permissions = .executable_file },
        .data =
        \\#!/bin/sh
        \\case "$1" in
        \\  --version) echo 'agy 1.2.3'; : > "$0.verified" ;;
        \\  usage)
        \\    test -f "$0.verified" || exit 1
        \\    echo '{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"Gemini","buckets":[{"id":"weekly","remaining_fraction":0.5}]}]}}}'
        \\    : > "$0.used" ;;
        \\  acp)
        \\    read -r init && read -r session || exit 1
        \\    test -f "$0.used" || exit 1
        \\    echo '{"id":2,"result":{"models":{"availableModels":[{"modelId":"gemini-4-neon"}]}}}' ;;
        \\  *) exit 1 ;;
        \\esac
        ,
    });
    var env = Env.initEmpty(a);
    defer env.deinit();
    try env.map.put("PATH", root);
    try env.map.put("HOME", root);
    var result = try probeRuntimeAlloc(a, findSpec("agy").?, "", &.{root}, &env.map, null, root, 3000, false, true, null);
    defer result.deinit(a);
    try testing.expect(result.available);
    try testing.expect(result.quota != null);
    try testing.expect(std.mem.indexOf(u8, result.models_json, "gemini-4-neon") != null);
}

test "probe keeps a runtime available when --version is slower than the timeout" {
    // A wrapper script (for example ccp) starts a proxy before the CLI
    // prints its version. The CLI runs, so the status probe keeps it
    // available with an unknown version. An install check still needs a
    // version, so verifyExecutableAlloc alone stays unavailable.
    if (is_windows) return error.SkipZigTest;
    const a = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const d = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(d);
    const path = try std.fs.path.join(a, &.{ d, "claude" });
    defer a.free(path);
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = path,
        .data = "#!/bin/sh\nsleep 3\necho '2.1.337 (Claude Code)'\n",
        .flags = .{ .permissions = .executable_file },
    });
    // The script needs `sleep` from the host PATH (NixOS has no /bin/sleep).
    var penv = try Env.initProcess(a);
    defer penv.deinit();
    const search = try std.fmt.allocPrint(a, "{s}:{s}", .{ d, penv.get("PATH") orelse "" });
    defer a.free(search);
    var env = Env.initEmpty(a);
    defer env.deinit();
    try env.map.put("PATH", search);

    var verify = try verifyExecutableAlloc(a, path, 300, &env.map);
    defer verify.deinit(a);
    try testing.expect(!verify.available);
    try testing.expectEqualStrings("", verify.version);

    var r = try probeRuntimeAlloc(a, findSpec("claude").?, path, &.{d}, &env.map, null, "", 300, false, false, null);
    defer r.deinit(a);
    try testing.expect(r.available);
    try testing.expectEqualStrings(path, r.path);
    try testing.expectEqualStrings("", r.version);
    try testing.expect(r.timed_out);
}

test "probe keeps a runtime's verified version without replaying stale models" {
    const a = testing.allocator;
    // A logged-out account would hide these models for either value of
    // account_changed, so use an explicitly usable account in both cases.
    var r: ProbeResult = .{
        .path = try a.dupe(u8, "claude"),
        .available = true,
        .timed_out = true,
        .account = .{ .logged_in = true },
        .account_changed = true,
    };
    defer r.deinit(a);
    r.latest_version = try a.dupe(u8, "2.2.0");
    const cached_json =
        \\{"Path":"claude","Available":true,"Version":"2.1.337","Models":[{"id":"old"}]}
    ;
    var cached = try std.json.parseFromSlice(std.json.Value, a, cached_json, .{});
    defer cached.deinit();
    try testing.expect(try reuseTimedOutVersion(a, &r, cached.value) == null);
    const info = try infoJsonAlloc(a, findSpec("claude").?, &r, cached.value);
    defer a.free(info);
    var parsed = try std.json.parseFromSlice(std.json.Value, a, info, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("2.1.337", jsonStrField(parsed.value.object, "Version"));
    try testing.expect(parsed.value.object.get("UpdateAvailable").?.bool);
    try testing.expect(!parsed.value.object.contains("Models"));

    // The same valid cached model remains visible for an unchanged account.
    r.account_changed = false;
    const same = try infoJsonAlloc(a, findSpec("claude").?, &r, cached.value);
    defer a.free(same);
    var control = try std.json.parseFromSlice(std.json.Value, a, same, .{});
    defer control.deinit();
    const models = control.value.object.get("Models") orelse return error.MissingCachedModels;
    try testing.expectEqual(1, models.array.items.len);
    try testing.expectEqualStrings("old", jsonStrField(models.array.items[0].object, "id"));
}

test "infoJson recomputes UpdateAvailable against cached LatestVersion when version changes" {
    const a = testing.allocator;
    const spec = findSpec("codex").?;
    var extra = try std.json.parseFromSlice(std.json.Value, a, "{\"LatestVersion\":\"0.175.0\",\"UpdateAvailable\":false}", .{});
    defer extra.deinit();

    var r: ProbeResult = .{
        .path = try a.dupe(u8, "/usr/bin/codex"),
        .version = try a.dupe(u8, "codex-cli 0.174.0"),
        .available = true,
    };
    defer r.deinit(a);
    const info = try infoJsonAlloc(a, spec, &r, extra.value);
    defer a.free(info);
    const P = struct { LatestVersion: []const u8 = "", UpdateAvailable: bool = false };
    const parsed = try std.json.parseFromSlice(P, a, info, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try testing.expectEqualStrings("0.175.0", parsed.value.LatestVersion);
    try testing.expect(parsed.value.UpdateAvailable);

    const oc_spec = findSpec("opencode").?;
    var oc_extra = try std.json.parseFromSlice(std.json.Value, a, "{\"LatestVersion\":\"2.5.1\",\"UpdateAvailable\":false}", .{});
    defer oc_extra.deinit();
    var oc_r: ProbeResult = .{
        .path = try a.dupe(u8, "/usr/bin/opencode2"),
        .version = try a.dupe(u8, "opencode v2.2.5"),
        .available = true,
    };
    defer oc_r.deinit(a);
    const oc_info = try infoJsonAlloc(a, oc_spec, &oc_r, oc_extra.value);
    defer a.free(oc_info);
    const parsed_oc = try std.json.parseFromSlice(P, a, oc_info, .{ .ignore_unknown_fields = true });
    defer parsed_oc.deinit();
    try testing.expectEqualStrings("2.5.1", parsed_oc.value.LatestVersion);
    try testing.expect(parsed_oc.value.UpdateAvailable);
}

test "probeAll preserves cached catalog fields and skips non-selected runtimes" {
    const a = testing.allocator;
    var env = Env.initEmpty(a);
    defer env.deinit();
    try env.map.put("PATH", if (is_windows) "C:\\definitely\\missing" else "/definitely/missing");
    const prev =
        \\{"pi":{"ID":"pi","Name":"Pi","Available":true,"Path":"/x/pi","Models":[{"ID":"m1"}]}}
    ;
    const out = try probeAllWithEnvJsonAlloc(a, &env, "", prev, "{\"runtimes\":{\"codex\":{\"executable\":\"/missing/kephal-test-agent\"}}}", "codex", 1000);
    defer a.free(out);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, out, .{});
    defer parsed.deinit();
    for (runtime_specs) |s| try testing.expect(parsed.value.object.get(s.id) != null);
    // pi untouched (not selected), codex re-probed and missing.
    try testing.expect(parsed.value.object.get("pi").?.object.get("Models") != null);
    try testing.expect(!parsed.value.object.get("codex").?.object.get("Available").?.bool);
    const agents = try availableAgentsJsonAlloc(a, out);
    defer a.free(agents);
    try testing.expect(std.mem.indexOf(u8, agents, "\"pi\"") != null);
    try testing.expect(std.mem.indexOf(u8, agents, "\"codex\"") == null);
}

test "parsePiRpcModelsJsonAlloc parses Google AI Ultra and OpenAI Codex models with efforts" {
    const a = testing.allocator;
    const sample =
        \\{"id":"m1","type":"response","command":"get_available_models","success":true,"data":{"models":[
        \\{"id":"gemini-4-neon","name":"Gemini 4 Neon","provider":"google-ai-ultra","reasoning":true,"thinkingLevelMap":{"off":null,"minimal":null,"low":"low","medium":"medium","high":"high","xhigh":null,"max":null},"input":["text","image"],"contextWindow":1048576,"maxTokens":65536},
        \\{"id":"gpt-5.6-sol","name":"GPT-5.6 Sol","provider":"openai-codex","reasoning":true,"thinkingLevelMap":{"xhigh":"xhigh","max":"max","minimal":"low"},"input":["text","image"],"contextWindow":272000,"maxTokens":128000}
        \\]}}
        \\
    ;
    // Strip newlines inside the single-line JSON response so it matches NDJSON framing.
    var line_buf: std.ArrayList(u8) = .empty;
    defer line_buf.deinit(a);
    for (sample) |ch| {
        if (ch != '\n') try line_buf.append(a, ch);
    }
    try line_buf.append(a, '\n');

    const json = try parsePiRpcModelsJsonAlloc(a, line_buf.items);
    defer a.free(json);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, json, .{});
    defer parsed.deinit();
    try testing.expect(parsed.value == .array);
    try testing.expectEqual(@as(usize, 2), parsed.value.array.items.len);

    const g = parsed.value.array.items[0].object;
    try testing.expectEqualStrings("google-ai-ultra/gemini-4-neon", g.get("id").?.string);
    try testing.expectEqualStrings("Gemini 4 Neon (google-ai-ultra)", g.get("name").?.string);
    try testing.expect(g.get("reasoning").?.bool);
    try testing.expect(g.get("input_images").?.bool);
    try testing.expectEqual(@as(i64, 1048576), g.get("context_window").?.object.get("max").?.integer);
    try testing.expectEqual(@as(usize, 3), g.get("efforts").?.array.items.len); // low, medium, high
    try testing.expectEqualStrings("high", g.get("default_effort").?.string);

    const c = parsed.value.array.items[1].object;
    try testing.expectEqualStrings("openai-codex/gpt-5.6-sol", c.get("id").?.string);
    try testing.expectEqual(@as(usize, 6), c.get("efforts").?.array.items.len); // minimal..max
}

test "parseModelListJsonAlloc keeps provider/model lines only and resolves human-readable names" {
    const a = std.testing.allocator;
    const out = try parseModelListJsonAlloc(a, "Warning: banner\nopencode/big-pickle\r\n\nanthropic/claude-sonnet-4-6\nnot a model\n/bad\n");
    defer a.free(out);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, out, .{});
    defer parsed.deinit();
    try testing.expectEqual(@as(usize, 2), parsed.value.array.items.len);
    const m0 = parsed.value.array.items[0].object;
    try testing.expectEqualStrings("opencode/big-pickle", m0.get("id").?.string);
    try testing.expectEqualStrings("Big Pickle", m0.get("name").?.string);
    const m1 = parsed.value.array.items[1].object;
    try testing.expectEqualStrings("anthropic/claude-sonnet-4-6", m1.get("id").?.string);
    try testing.expectEqualStrings("Claude Sonnet 4.6", m1.get("name").?.string);
    try testing.expect(m1.get("reasoning").?.bool);
    try testing.expect(m1.get("input_images").?.bool);
    try testing.expectError(error.NoModelsListed, parseModelListJsonAlloc(a, "no models\n"));
}

test "parseModelListWithCatalogJsonAlloc enriches OpenCode 2 models from models.json cache" {
    const a = std.testing.allocator;
    const cat_json =
        \\{
        \\  "unrelated": {"id":"unrelated","models":{"foo":{"name":"Should Skip"}}},
        \\  "opencode": {
        \\    "id": "opencode",
        \\    "models": {
        \\      "deepseek-v4.1-flash-free": {
        \\        "name": "DeepSeek V4.1 Flash 1214 Free",
        \\        "reasoning": true,
        \\        "tool_call": true,
        \\        "modalities": {"input": ["text", "image"], "output": ["text"]},
        \\        "limit": {"context": 200000, "output": 32000}
        \\      },
        \\      "nemotron-3.5-super-vl-free": {
        \\        "name": "Nemotron 3.5 Super VL Free",
        \\        "reasoning": true,
        \\        "tool_call": true,
        \\        "modalities": {"input": ["text", "image"], "output": ["text"]},
        \\        "limit": {"context": 1048576, "output": 131072}
        \\      }
        \\    }
        \\  }
        \\}
    ;
    const out = try parseModelListWithCatalogJsonAlloc(
        a,
        "opencode/deepseek-v4.1-flash-free\nopencode/nemotron-3.5-super-vl-free\nopencode/subq-savant-1.4-free\n",
        cat_json,
    );
    defer a.free(out);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, out, .{});
    defer parsed.deinit();
    try testing.expectEqual(@as(usize, 3), parsed.value.array.items.len);

    const ds = parsed.value.array.items[0].object;
    try testing.expectEqualStrings("opencode/deepseek-v4.1-flash-free", ds.get("id").?.string);
    try testing.expectEqualStrings("DeepSeek V4.1 Flash 1214 Free", ds.get("name").?.string);
    try testing.expect(ds.get("reasoning").?.bool);
    try testing.expect(ds.get("input_images").?.bool);
    try testing.expect(ds.get("tool_calling").?.bool);
    try testing.expectEqual(@as(i64, 32000), ds.get("max_tokens").?.integer);
    try testing.expectEqual(@as(i64, 200000), ds.get("context_window").?.object.get("default").?.integer);

    const nem = parsed.value.array.items[1].object;
    try testing.expectEqualStrings("Nemotron 3.5 Super VL Free", nem.get("name").?.string);
    try testing.expectEqual(@as(i64, 1048576), nem.get("context_window").?.object.get("max").?.integer);
    try testing.expectEqual(@as(i64, 131072), nem.get("max_tokens").?.integer);

    // Model absent from models.json still resolves to a clean display name via fallback.
    const subq = parsed.value.array.items[2].object;
    try testing.expectEqualStrings("opencode/subq-savant-1.4-free", subq.get("id").?.string);
    try testing.expectEqualStrings("SubQ Savant 1.4 Free", subq.get("name").?.string);
}

test "parseAgyModelsOutputAlloc collapses effort variants and consolidates Orchestrator" {
    const a = std.testing.allocator;
    const raw =
        "gemini-4-neon-high\tGemini 4 Neon (High)\n" ++
        "gemini-4-neon-xhigh\tGemini 4 Neon (XHigh)\n" ++
        "gemini-4-neon-low\tGemini 4 Neon (Low)\n" ++
        "gemini-4-hydrogen-medium\tGemini 4 Hydrogen (Medium)\n" ++
        "gemini-4-hydrogen-high\tGemini 4 Hydrogen (High)\n" ++
        "gemini-pro-orchestrator-neon\tOrchestrator (Neon)\n" ++
        "gemini-pro-orchestrator\tOrchestrator (Carbon)\n" ++
        "claude-opus-5-5-low\tClaude Opus 5.5 (Low)\n" ++
        "claude-opus-5-5-high\tClaude Opus 5.5 (High)\n";
    const json = try parseAgyModelsOutputAlloc(a, raw);
    defer a.free(json);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, json, .{});
    defer parsed.deinit();
    try testing.expectEqual(@as(usize, 4), parsed.value.array.items.len);

    const neon = parsed.value.array.items[0].object;
    try testing.expectEqualStrings("gemini-4-neon", neon.get("id").?.string);
    try testing.expectEqualStrings("Gemini 4 Neon", neon.get("name").?.string);
    try testing.expect(neon.get("is_default").?.bool);
    try testing.expectEqual(@as(usize, 3), neon.get("efforts").?.array.items.len);
    try testing.expectEqualStrings("low", neon.get("efforts").?.array.items[0].string);
    try testing.expectEqualStrings("high", neon.get("efforts").?.array.items[1].string);
    try testing.expectEqualStrings("xhigh", neon.get("efforts").?.array.items[2].string);
    try testing.expectEqual(@as(i64, 1_048_576), neon.get("context_window").?.object.get("default").?.integer);

    const orch = parsed.value.array.items[2].object;
    try testing.expectEqualStrings("Orchestrator", orch.get("name").?.string);
    try testing.expectEqual(@as(usize, 1), orch.get("aliases").?.array.items.len);
    try testing.expectEqualStrings("gemini-pro-orchestrator", orch.get("aliases").?.array.items[0].string);
    try testing.expect(orch.get("orchestrator") != null);
}

test "empty discovery results release each partial model list once" {
    const a = std.testing.allocator;
    try std.testing.expectError(error.NoModelsListed, parseCodexModelListResultAlloc(a, &.{}, &.empty));
    try std.testing.expectError(error.NoModelsListed, parseDimModelsQueryAlloc(a,
        \\{"result":{"models":[{"disabled":true}]}}
    ));
}

test "parseCodexModelListResultAlloc merges debug context windows and skips hidden models" {
    const a = std.testing.allocator;
    const dbg_raw =
        \\{"models":[{"slug":"gpt-6.2-sol","context_window":500000,"max_context_window":872000,"effective_context_window_percent":95}]}
    ;
    var windows = try parseCodexDebugContextWindowsAlloc(a, dbg_raw);
    defer {
        var kit = windows.keyIterator();
        while (kit.next()) |k| a.free(k.*);
        windows.deinit(a);
    }

    const page_raw =
        \\{"data":[
        \\{"id":"gpt-6.2-sol","model":"gpt-6.2-sol","displayName":"GPT-6.2 Sol","hidden":false,"isDefault":true,"defaultReasoningEffort":"high","supportedReasoningEfforts":[{"reasoningEffort":"low"},{"reasoningEffort":"high"},{"reasoningEffort":"xhigh"}],"serviceTiers":[{"id":"priority","name":"Fast"}],"defaultServiceTier":"standard","inputModalities":["text","image"]},
        \\{"id":"gpt-6.3-astra","model":"gpt-6.3-astra","defaultReasoningEffort":"medium","supportedReasoningEfforts":[{"reasoningEffort":"low"},"medium","high","xhigh","max"," PERSISTENT ","ultra",{"reasoningEffort":"persistent"},"unknown"]},
        \\{"id":"secret-hidden","model":"secret-hidden","displayName":"Hidden","hidden":true}
        \\]}
    ;
    const page = try std.json.parseFromSlice(std.json.Value, a, page_raw, .{});
    defer page.deinit();
    const pages = [_]std.json.ObjectMap{page.value.object};
    const json = try parseCodexModelListResultAlloc(a, &pages, &windows);
    defer a.free(json);

    const parsed = try std.json.parseFromSlice(std.json.Value, a, json, .{});
    defer parsed.deinit();
    try testing.expectEqual(@as(usize, 2), parsed.value.array.items.len);
    const m = parsed.value.array.items[0].object;
    try testing.expectEqualStrings("gpt-6.2-sol", m.get("id").?.string);
    try testing.expectEqual(@as(usize, 3), m.get("efforts").?.array.items.len);
    const astra = parsed.value.array.items[1].object;
    try testing.expectEqualStrings("medium", astra.get("default_effort").?.string);
    const levels = astra.get("efforts").?.array.items;
    try testing.expectEqual(@as(usize, 7), levels.len);
    try testing.expectEqualStrings("ultra", levels[5].string);
    try testing.expectEqualStrings("persistent", levels[6].string);
    try testing.expect(m.get("is_default").?.bool);
    try testing.expect(m.get("input_images").?.bool);
    try testing.expectEqual(@as(i64, 500_000), m.get("context_window").?.object.get("default").?.integer);
    try testing.expectEqual(@as(i64, 872_000), m.get("context_window").?.object.get("max").?.integer);
    try testing.expectEqual(@as(i64, 95), m.get("context_window").?.object.get("effective_percent").?.integer);
    try testing.expectEqual(@as(usize, 2), m.get("service_tiers").?.array.items.len);
}

test "parseClaudeInitModelsAlloc extracts concrete models, default flag, efforts and 1M context" {
    const a = std.testing.allocator;
    const ndjson =
        \\{"type":"system","subtype":"hook_started"}
        \\{"type":"control_response","response":{"subtype":"success","request_id":"init_1","response":{"models":[{"value":"default","resolvedModel":"claude-opus-5-5","displayName":"Default"},{"value":"opus","resolvedModel":"claude-opus-5-5","displayName":"Opus","description":"Opus 5.5 · Best for complex tasks","supportedEffortLevels":["low","medium","high","max"]},{"value":"sonnet[1m]","resolvedModel":"claude-sonnet-5-5[1m]","displayName":"Sonnet 1M","description":"Sonnet 5.5 · 1M context","supportedEffortLevels":["low","high"]}]}}}
        \\
    ;
    const json = try parseClaudeInitModelsAlloc(a, ndjson);
    defer a.free(json);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, json, .{});
    defer parsed.deinit();
    try testing.expectEqual(@as(usize, 2), parsed.value.array.items.len);
    const opus = parsed.value.array.items[0].object;
    try testing.expectEqualStrings("opus", opus.get("id").?.string);
    try testing.expectEqualStrings("Claude Opus 5.5", opus.get("name").?.string);
    try testing.expect(opus.get("is_default").?.bool);
    try testing.expectEqual(@as(i64, 200_000), opus.get("context_window").?.object.get("default").?.integer);
    const sonnet = parsed.value.array.items[1].object;
    try testing.expectEqual(@as(i64, 1_000_000), sonnet.get("context_window").?.object.get("default").?.integer);
}

test "parseDimModelsQueryAlloc parses selectable Dim models and filters disabled rows" {
    const a = std.testing.allocator;
    const line =
        \\{"jsonrpc":"2.0","id":2,"result":{"models":[{"providerId":"dim","providerName":"Dim","disabled":false,"model":{"id":"dim-pro","name":"Dim Pro","capabilities":{"contextWindow":262144,"reasoning":true},"metadata":{"description":"Fast model","reasoning":{"effortOptions":["low","high"]}}}},{"providerId":"dim","disabled":true,"model":{"id":"off","name":"Off"}}]}}
    ;
    const json = try parseDimModelsQueryAlloc(a, line);
    defer a.free(json);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, json, .{});
    defer parsed.deinit();
    try testing.expectEqual(@as(usize, 1), parsed.value.array.items.len);
    const m = parsed.value.array.items[0].object;
    try testing.expectEqualStrings("dim/dim-pro", m.get("id").?.string);
    try testing.expectEqual(@as(i64, 262_144), m.get("context_window").?.object.get("max").?.integer);
}

test "OpenCode 2 rejects legacy aliases" {
    try std.testing.expect(!isOpenCode2("1.19.6"));
    try std.testing.expect(isOpenCode2("opencode v2.5.1"));
    try std.testing.expectEqualStrings("opencode2", findSpec("opencode").?.candidates[0]);
}

test "mergeVerifiedRuntimeJsonAlloc immediately marks installed runtime available while preserving siblings" {
    const a = testing.allocator;
    const prev =
        \\{"codex":{"ID":"codex","Available":true,"Version":"0.177.4"},"opencode":{"ID":"opencode","Available":false,"LatestVersion":"2.5.1","UpdateAvailable":true}}
    ;
    const merged = try mergeVerifiedRuntimeJsonAlloc(a, prev, "{}", "opencode", "C:\\npm\\opencode2.cmd", "opencode v2.5.1");
    defer a.free(merged);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, merged, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    const codex = obj.get("codex").?.object;
    try testing.expect(codex.get("Available").?.bool);
    try testing.expectEqualStrings("0.177.4", codex.get("Version").?.string);
    const oc = obj.get("opencode").?.object;
    try testing.expect(oc.get("Available").?.bool);
    try testing.expectEqualStrings("C:\\npm\\opencode2.cmd", oc.get("Path").?.string);
    try testing.expectEqualStrings("opencode v2.5.1", oc.get("Version").?.string);
    try testing.expect(!oc.get("UpdateAvailable").?.bool);
}

test "sharedProcIo prevents concurrent child spawns from leaking stdio pipe handles and causing --version timeouts" {
    if (!is_windows) return error.SkipZigTest;
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = workspace.sharedProcIo();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);

    const fast_bat = try std.fs.path.join(a, &.{ root, "fast.cmd" });
    defer a.free(fast_bat);
    try tmp.dir.writeFile(io, .{ .sub_path = "fast.cmd", .data = "@echo 1.2.3\r\n" });

    var env = try Env.initProcess(a);
    defer env.deinit();

    // Launch a long-lived sibling child through sharedProcIo concurrently with 6 fast
    // verifyExecutableAlloc calls; with unified process_spawn_mutex, none of the fast
    // --version pipes can be inherited by the sleeper, so all 6 complete well under 1.5s.
    const SleepJob = struct {
        io: std.Io,
        started: std.atomic.Value(bool) = .init(false),
        fn run(self: *@This()) void {
            var child = std.process.spawn(self.io, .{
                .argv = &.{ "cmd.exe", "/d", "/c", "ping -n 4 127.0.0.1 >nul" },
                .stdin = .ignore,
                .stdout = .ignore,
                .stderr = .ignore,
                .create_no_window = true,
            }) catch return;
            self.started.store(true, .release);
            _ = child.wait(self.io) catch {};
        }
    };
    const FastJob = struct {
        a: Allocator,
        path: []const u8,
        env: *const std.process.Environ.Map,
        ok: bool = false,
        fn run(self: *@This()) void {
            var r = verifyExecutableAlloc(self.a, self.path, 1500, self.env) catch return;
            defer r.deinit(self.a);
            self.ok = r.available and std.mem.eql(u8, r.version, "1.2.3");
        }
    };

    var sleepers: [2]SleepJob = .{ .{ .io = io }, .{ .io = io } };
    var sleep_ths: [2]std.Thread = undefined;
    for (&sleepers, 0..) |*sj, i| sleep_ths[i] = try std.Thread.spawn(.{}, SleepJob.run, .{sj});
    defer for (sleep_ths) |th| th.join();

    var fasts: [6]FastJob = undefined;
    var fast_ths: [6]std.Thread = undefined;
    for (&fasts, 0..) |*fj, i| {
        fj.* = .{ .a = a, .path = fast_bat, .env = &env.map };
        fast_ths[i] = try std.Thread.spawn(.{}, FastJob.run, .{fj});
    }
    for (fast_ths) |th| th.join();
    for (fasts) |fj| try testing.expect(fj.ok);
}

test "quota cache requires the same usable login, plan and workspace" {
    const a = testing.allocator;
    const cached = try std.json.parseFromSlice(std.json.Value, a,
        \\{"Account":{"logged_in":true,"auth_method":"chatgpt","email":"alice@test","workspace":"one","plan":"Pro"},"Quota":{"credits":"100"},"Models":[{"id":"cached"}]}
    , .{});
    defer cached.deinit();
    const Case = struct {
        email: []const u8 = "ALICE@test",
        workspace: []const u8 = "one",
        plan: []const u8 = "Pro",
        changed: bool = false,
        keep: bool = false,
    };
    for ([_]Case{
        .{ .keep = true },       .{ .email = "bob@test" }, .{ .email = "" },
        .{ .workspace = "two" }, .{ .plan = "Team" },      .{ .changed = true },
    }) |case| {
        var r: ProbeResult = .{
            .available = true,
            .account_changed = case.changed,
            .account = .{
                .logged_in = true,
                .auth_method = try a.dupe(u8, "chatgpt"),
                .email = try a.dupe(u8, case.email),
                .plan = try a.dupe(u8, case.plan),
                .workspace = try a.dupe(u8, case.workspace),
            },
        };
        defer r.deinit(a);
        const raw = try infoJsonAlloc(a, findSpec("codex").?, &r, cached.value);
        defer a.free(raw);
        const parsed = try std.json.parseFromSlice(std.json.Value, a, raw, .{});
        defer parsed.deinit();
        try testing.expectEqual(case.keep, parsed.value.object.contains("Quota"));
        if (case.changed) try testing.expect(!parsed.value.object.contains("Models"));
    }
}

test "infoJsonAlloc strips stale models and quota for expired accounts and filters expired multi-OAuth providers" {
    const a = testing.allocator;
    // 1. Single-account runtime (Codex) with expired login must strip both fresh and cached official models + quota.
    {
        const spec = findSpec("codex").?;
        var acc: auth_probe.AccountInfo = .{
            .logged_in = false,
            .auth_method = try a.dupe(u8, "chatgpt"),
            .email = try a.dupe(u8, "me@codex.test"),
            .status = try a.dupe(u8, "expired"),
            .needs_relogin = true,
            .status_message = try a.dupe(u8, "Session expired"),
        };
        var r: ProbeResult = .{
            .available = true,
            .path = try a.dupe(u8, "/usr/bin/codex"),
            .version = try a.dupe(u8, "0.177.4"),
            .account = acc,
        };
        acc = .{};
        defer r.deinit(a);

        const cached = try std.json.parseFromSlice(std.json.Value, a,
            \\{"Models":[{"id":"gpt-5.4","name":"GPT-5.4"}],"Quota":{"credits":"100"}}
        , .{});
        defer cached.deinit();

        const raw = try infoJsonAlloc(a, spec, &r, cached.value);
        defer a.free(raw);
        const parsed = try std.json.parseFromSlice(std.json.Value, a, raw, .{});
        defer parsed.deinit();
        try testing.expect(parsed.value.object.get("Models") == null);
        try testing.expect(parsed.value.object.get("Quota") == null);
        const acc_obj = parsed.value.object.get("Account").?.object;
        try testing.expect(!acc_obj.get("logged_in").?.bool);
        try testing.expect(acc_obj.get("needs_relogin").?.bool);
        try testing.expectEqualStrings("expired", acc_obj.get("status").?.string);
    }

    // 2. OpenCode with expired `openai` OAuth filters out `openai/*` while preserving `opencode/*` free models.
    {
        const spec = findSpec("opencode").?;
        var ops = try a.alloc(auth_probe.OAuthProviderStatus, 1);
        ops[0] = .{
            .id = try a.dupe(u8, "openai"),
            .name = try a.dupe(u8, "OpenAI"),
            .connected = false,
            .needs_relogin = true,
            .auth_type = try a.dupe(u8, "needs_auth"),
            .status = try a.dupe(u8, "expired"),
        };
        var r: ProbeResult = .{
            .available = true,
            .path = try a.dupe(u8, "/usr/bin/opencode2"),
            .version = try a.dupe(u8, "2.5.1"),
            .account = .{
                .logged_in = false,
                .needs_relogin = true,
                .status = try a.dupe(u8, "expired"),
                .oauth_providers = ops,
            },
            .models_json = try a.dupe(u8, "[{\"id\":\"opencode/big-pickle\",\"name\":\"Big Pickle\"},{\"id\":\"openai/gpt-5.4\",\"name\":\"GPT-5.4\"}]"),
        };
        defer r.deinit(a);

        const raw = try infoJsonAlloc(a, spec, &r, null);
        defer a.free(raw);
        const parsed = try std.json.parseFromSlice(std.json.Value, a, raw, .{});
        defer parsed.deinit();
        const models = parsed.value.object.get("Models").?.array.items;
        try testing.expectEqual(@as(usize, 1), models.len);
        try testing.expectEqualStrings("opencode/big-pickle", models[0].object.get("id").?.string);
    }

    // 3. Pi with expired `anthropic` OAuth and valid `openai-codex` OAuth filters out `anthropic/*` only.
    {
        const spec = findSpec("pi").?;
        var ops = try a.alloc(auth_probe.OAuthProviderStatus, 2);
        ops[0] = .{
            .id = try a.dupe(u8, "anthropic"),
            .name = try a.dupe(u8, "Anthropic"),
            .connected = false,
            .needs_relogin = true,
            .auth_type = try a.dupe(u8, "needs_auth"),
            .status = try a.dupe(u8, "expired"),
        };
        ops[1] = .{
            .id = try a.dupe(u8, "openai-codex"),
            .name = try a.dupe(u8, "OpenAI Codex"),
            .connected = true,
            .auth_type = try a.dupe(u8, "oauth"),
            .status = try a.dupe(u8, "valid"),
        };
        var r: ProbeResult = .{
            .available = true,
            .path = try a.dupe(u8, "/usr/bin/pi"),
            .version = try a.dupe(u8, "1.9.1"),
            .account = .{
                .logged_in = true,
                .status = try a.dupe(u8, "valid"),
                .oauth_providers = ops,
            },
            .models_json = try a.dupe(u8, "[{\"id\":\"anthropic/claude-opus-4-6\",\"name\":\"Claude\"},{\"id\":\"openai-codex/gpt-5.4\",\"name\":\"GPT-5.4\"}]"),
        };
        defer r.deinit(a);

        const raw = try infoJsonAlloc(a, spec, &r, null);
        defer a.free(raw);
        const parsed = try std.json.parseFromSlice(std.json.Value, a, raw, .{});
        defer parsed.deinit();
        const models = parsed.value.object.get("Models").?.array.items;
        try testing.expectEqual(@as(usize, 1), models.len);
        try testing.expectEqualStrings("openai-codex/gpt-5.4", models[0].object.get("id").?.string);
    }
}
