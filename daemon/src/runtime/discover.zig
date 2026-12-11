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
const opencode = @import("opencode.zig");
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
        .capabilities = "{\"approval\":{\"State\":\"unsupported\",\"Reason\":\"Supports supervised plan, auto-accept edits, auto, and full-access modes.\"},\"bypass\":{\"State\":\"supported\",\"Reason\":\"\"},\"interrupt\":{\"State\":\"host_managed\",\"Reason\":\"Stops the managed process and waits for exit.\"},\"queue\":{\"State\":\"host_managed\",\"Reason\":\"\"},\"resume\":{\"State\":\"supported\",\"Reason\":\"\"},\"steer\":{\"State\":\"unsupported\",\"Reason\":\"\"},\"stream\":{\"State\":\"supported\",\"Reason\":\"\"}}",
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
        .name = "OpenCode",
        .candidates = &.{"opencode"},
        .env_override = "KEPHAL_OPENCODE",
        .models_argv = &.{"models"},
        .profile_env = opencode.applyProfileEnv,
        .capabilities = "{\"approval\":{\"State\":\"supported\",\"Reason\":\"ACP session/request_permission\"},\"bypass\":{\"State\":\"supported\",\"Reason\":\"full-access answers permission requests automatically\"},\"interrupt\":{\"State\":\"supported\",\"Reason\":\"Sends ACP session/cancel and stops the process.\"},\"queue\":{\"State\":\"host_managed\",\"Reason\":\"\"},\"resume\":{\"State\":\"supported\",\"Reason\":\"ACP session/resume\"},\"steer\":{\"State\":\"supported\",\"Reason\":\"Concurrent ACP session/prompt\"},\"stream\":{\"State\":\"supported\",\"Reason\":\"opencode acp\"}}",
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
    /// Also consult the live Windows User/System registry PATH (disabled for hermetic tests).
    use_registry: bool = true,
    /// Also query upstream release endpoints for `LatestVersion` / `UpdateAvailable` (disabled for hermetic tests).
    probe_network: bool = true,
    /// Also invoke per-runtime auth status CLIs during probe (disabled for hermetic tests without real CLIs).
    probe_auth_cli: bool = true,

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
        try appendJoined(a, &dirs, home, &.{ ".npm-global", "bin" });
        try appendJoined(a, &dirs, home, &.{ ".bun", "bin" });
        try appendJoined(a, &dirs, home, &.{ ".cargo", "bin" });
        try appendJoined(a, &dirs, home, &.{ ".antigravity", "bin" });
        try appendJoined(a, &dirs, home, &.{ ".gemini", "antigravity-cli", "bin" });
        try appendJoined(a, &dirs, home, &.{ ".pi", "agent", "bin" });
        try appendJoined(a, &dirs, home, &.{ ".claude", "local" });
        try appendJoined(a, &dirs, home, &.{"bin"});
        for ([_][]const u8{ "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin" }) |d| try appendDir(a, &dirs, d);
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

fn resolveRuntimeAlloc(a: Allocator, spec: *const RuntimeSpec, configured: []const u8, dirs: []const []const u8, pathext: ?[]const u8) !?[]u8 {
    const cfg = std.mem.trim(u8, configured, " \t\r\n");
    if (cfg.len > 0) return resolveInDirsAlloc(a, cfg, dirs, pathext);
    for (spec.candidates) |c| {
        if (try resolveInDirsAlloc(a, c, dirs, pathext)) |p| return p;
    }
    return null;
}

pub fn findRuntimeExecutableAlloc(a: Allocator, spec: *const RuntimeSpec) !?[]u8 {
    var env = try Env.initProcess(a);
    defer env.deinit();
    const dirs = try searchDirsAlloc(a, &env);
    defer freeDirs(a, dirs);
    return resolveRuntimeAlloc(a, spec, envOverrideExecutable(&env, spec), dirs, env.get("PATHEXT"));
}

fn setSearchPath(a: Allocator, map: *std.process.Environ.Map, dirs: []const []const u8) !void {
    const joined = try std.mem.join(a, &.{list_sep}, dirs);
    defer a.free(joined);
    try map.put("PATH", joined);
}

/// A wrapper found through npm, Homebrew or the Windows registry can rely on a
/// sibling interpreter. Use the same search path for discovery and execution.
pub fn childEnvAlloc(a: Allocator) !std.process.Environ.Map {
    var env = try Env.initProcess(a);
    errdefer env.deinit();
    const dirs = try searchDirsAlloc(a, &env);
    defer freeDirs(a, dirs);
    try setSearchPath(a, &env.map, dirs);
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
    diagnostic: []u8 = &.{},
    available: bool = false,

    pub fn deinit(self: *ProbeResult, a: Allocator) void {
        if (self.path.len > 0) a.free(self.path);
        if (self.version.len > 0) a.free(self.version);
        if (self.latest_version.len > 0) a.free(self.latest_version);
        if (self.account) |*acc| acc.deinit(a);
        if (self.quota) |*q| q.deinit(a);
        if (self.models_json.len > 0) a.free(self.models_json);
        if (self.diagnostic.len > 0) a.free(self.diagnostic);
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

/// CLI output on Windows may be in the console code page (e.g. GBK); JSON needs UTF-8.
fn dupeUtf8Sanitized(a: Allocator, s: []const u8) ![]u8 {
    const out = try a.dupe(u8, s);
    if (std.unicode.utf8ValidateSlice(out)) return out;
    var i: usize = 0;
    while (i < out.len) {
        const n = std.unicode.utf8ByteSequenceLength(out[i]) catch {
            out[i] = '?';
            i += 1;
            continue;
        };
        if (i + n > out.len or !std.unicode.utf8ValidateSlice(out[i .. i + n])) {
            out[i] = '?';
            i += 1;
            continue;
        }
        i += n;
    }
    return out;
}

/// Run `<path> --version` (bounded) and classify availability.
pub fn verifyExecutableAlloc(a: Allocator, path: []const u8, timeout_ms: i64, environ_map: *const std.process.Environ.Map) !ProbeResult {
    var res: ProbeResult = .{ .path = try a.dupe(u8, path) };
    errdefer res.deinit(a);

    // Inherit the daemon environment: `Threaded.init(.{})` would hand the child an empty one,
    // so npm `.cmd` shims could not even find `node` (no PATH/PATHEXT).
    var threaded = std.Io.Threaded.init(a, .{ .environ = .{
        .block = if (is_windows) .global else .{ .slice = std.mem.span(std.c.environ) },
    } });
    defer threaded.deinit();
    const io = threaded.io();

    const timeout: std.Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(timeout_ms), .clock = .awake } };
    // Invoke a batch shim through the system command interpreter for this fixed
    // command. Keeping the quoted path in the environment also supports spaces,
    // literal percent signs and shell metacharacters in install directories.
    var batch_env: ?std.process.Environ.Map = null;
    defer if (batch_env) |*e| e.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const temp = arena.allocator();
    const ext = std.fs.path.extension(path);
    const argv: []const []const u8 = if (is_windows and (std.ascii.eqlIgnoreCase(ext, ".cmd") or std.ascii.eqlIgnoreCase(ext, ".bat"))) blk: {
        batch_env = try environ_map.clone(a);
        try batch_env.?.put("KEPHAL_PROBE_CLI", try std.fmt.allocPrint(temp, "\"{s}\"", .{path}));
        const system = try std.unicode.wtf16LeToWtf8Alloc(temp, std.os.windows.getSystemDirectoryWtf16Le());
        const cmd = try std.fs.path.join(temp, &.{ system, "cmd.exe" });
        break :blk &.{ cmd, "/d", "/v:off", "/c", "%KEPHAL_PROBE_CLI%", "--version" };
    } else &.{ path, "--version" };
    const run = std.process.run(a, io, .{
        .argv = argv,
        .environ_map = if (batch_env) |*e| e else environ_map,
        .stdout_limit = .limited(256 << 10),
        .stderr_limit = .limited(256 << 10),
        .timeout = timeout.toDeadline(io),
    }) catch |err| {
        res.diagnostic = try std.fmt.allocPrint(a, "CLI found at {s} but `--version` failed: {s}", .{ path, @errorName(err) });
        return res;
    };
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

fn jsonStrField(obj: std.json.ObjectMap, key: []const u8) []const u8 {
    const v = obj.get(key) orelse return "";
    return if (v == .string) std.mem.trim(u8, v.string, " \t\r\n") else "";
}

fn jsonIntField(obj: std.json.ObjectMap, key: []const u8) i64 {
    const v = obj.get(key) orelse return 0;
    return switch (v) {
        .integer => |n| n,
        .float => |n| @intFromFloat(n),
        else => 0,
    };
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

            const display_name = if (raw_name.len > 0) blk: {
                if (provider.len > 0 and std.mem.indexOf(u8, raw_name, provider) == null) {
                    break :blk try std.fmt.allocPrint(a, "{s} ({s})", .{ raw_name, provider });
                }
                break :blk try a.dupe(u8, raw_name);
            } else try a.dupe(u8, full_id);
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
) ![]u8 {
    var threaded = std.Io.Threaded.init(a, .{ .environ = .{
        .block = if (is_windows) .global else .{ .slice = std.mem.span(std.c.environ) },
    } });
    defer threaded.deinit();
    const io = threaded.io();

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
    });
    defer {
        if (child.stdin) |*in_f| {
            in_f.close(io);
            child.stdin = null;
        }
        child.kill(io);
    }

    if (child.stdin) |*in_f| {
        var w = in_f.writerStreaming(io, &.{});
        try w.interface.writeAll("{\"id\":\"m1\",\"type\":\"get_available_models\"}\n");
        in_f.close(io);
        child.stdin = null;
    }

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    const limit: usize = 2 << 20;
    const budget_ms: i64 = @max(timeout_ms, 2500);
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
fn probeListModelsJsonAlloc(
    a: Allocator,
    spec: *const RuntimeSpec,
    path: []const u8,
    base_env: *const std.process.Environ.Map,
    data_dir: []const u8,
    timeout_ms: i64,
) ![]u8 {
    var threaded = std.Io.Threaded.init(a, .{
        .environ = .{ .block = if (is_windows) .global else .{ .slice = std.mem.span(std.c.environ) } },
    });
    defer threaded.deinit();
    const io = threaded.io();

    var env = try base_env.clone(a);
    defer env.deinit();
    if (spec.profile_env) |apply| try apply(a, io, data_dir, &env);

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(a);
    try argv.append(a, path);
    try argv.appendSlice(a, spec.models_argv);

    var child = try std.process.spawn(io, .{
        .argv = argv.items,
        .environ_map = &env,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    defer {
        if (child.stdin) |*in_f| {
            in_f.close(io);
            child.stdin = null;
        }
        child.kill(io);
    }
    if (child.stdin) |*in_f| {
        in_f.close(io);
        child.stdin = null;
    }

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    const limit: usize = 2 << 20;
    const budget_ms: i64 = @max(timeout_ms, 2500);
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
    return parseModelListJsonAlloc(a, out.items);
}

/// Lines of the form `provider/model` become `{"id":..,"name":..}` entries. Other lines
/// (banners, warnings, empty lines) are skipped.
pub fn parseModelListJsonAlloc(a: Allocator, stdout: []const u8) ![]u8 {
    const Model = struct { id: []const u8, name: []const u8 };
    var models: std.ArrayList(Model) = .empty;
    defer models.deinit(a);
    var it = std.mem.splitScalar(u8, stdout, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        const slash = std.mem.indexOfScalar(u8, line, '/') orelse continue;
        if (slash == 0 or slash + 1 == line.len) continue;
        if (std.mem.indexOfAny(u8, line, " \t\"") != null) continue;
        try models.append(a, .{ .id = line, .name = line });
    }
    if (models.items.len == 0) return error.NoModelsListed;
    return std.json.Stringify.valueAlloc(a, models.items, .{});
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
) !ProbeResult {
    const path = (try resolveRuntimeAlloc(a, spec, configured, dirs, child_env.get("PATHEXT"))) orelse {
        const cfg = std.mem.trim(u8, configured, " \t\r\n");
        return .{
            .diagnostic = if (cfg.len > 0)
                try std.fmt.allocPrint(a, "{s} CLI executable was not found: {s}", .{ spec.name, cfg })
            else
                try std.fmt.allocPrint(a, "{s} CLI executable was not found in PATH (tried: {s}).", .{ spec.name, spec.candidates[0] }),
        };
    };
    defer a.free(path);

    // Run `<cli> --version`, upstream latest-version check, and per-runtime login/quota probe
    // concurrently so total wall-clock latency stays bounded by the slowest single check.
    const LatestJob = struct {
        a: Allocator,
        id: []const u8,
        home: ?[]const u8,
        codex_home: ?[]const u8,
        timeout_ms: u32,
        out: version_check.VersionCheckResult = .{},

        fn run(self: *@This()) void {
            self.out = version_check.checkLatestVersionAlloc(self.a, self.id, "", self.home, self.codex_home, self.timeout_ms) catch .{};
        }
    };
    const AuthJob = struct {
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
            self.out = auth_probe.probeRuntimeStatusAlloc(self.a, self.id, self.path, self.env, self.settings, self.data_dir, self.timeout_ms, self.allow_cli) catch .{};
        }
    };

    const ListModelsJob = struct {
        a: Allocator,
        spec: *const RuntimeSpec,
        path: []const u8,
        env: *const std.process.Environ.Map,
        data_dir: []const u8,
        timeout_ms: i64,
        out: []u8 = &.{},

        fn run(self: *@This()) void {
            self.out = probeListModelsJsonAlloc(self.a, self.spec, self.path, self.env, self.data_dir, self.timeout_ms) catch &.{};
        }
    };
    const PiModelsJob = struct {
        a: Allocator,
        path: []const u8,
        env: *const std.process.Environ.Map,
        settings: ?std.json.Value,
        timeout_ms: i64,
        out: []u8 = &.{},

        fn run(self: *@This()) void {
            self.out = probePiModelsJsonAlloc(self.a, self.path, self.env, self.settings, self.timeout_ms) catch &.{};
        }
    };

    var latest_job: LatestJob = .{
        .a = a,
        .id = spec.id,
        .home = auth_probe.homeDirFromEnv(child_env),
        .codex_home = child_env.get("CODEX_HOME"),
        .timeout_ms = @intCast(@min(@max(timeout_ms, 1000), 3500)),
    };
    var auth_job: AuthJob = .{
        .a = a,
        .id = spec.id,
        .path = path,
        .env = child_env,
        .settings = settings,
        .data_dir = data_dir,
        .timeout_ms = timeout_ms,
        .allow_cli = probe_auth_cli,
    };
    var pi_models_job: PiModelsJob = .{
        .a = a,
        .path = path,
        .env = child_env,
        .settings = settings,
        .timeout_ms = @min(@max(timeout_ms, 2500), 4000),
    };
    var list_models_job: ListModelsJob = .{
        .a = a,
        .spec = spec,
        .path = path,
        .env = child_env,
        .data_dir = data_dir,
        .timeout_ms = @min(@max(timeout_ms, 2500), 4000),
    };

    const want_pi_models = probe_auth_cli and std.mem.eql(u8, spec.id, "pi");
    const latest_th = if (probe_network) std.Thread.spawn(.{}, LatestJob.run, .{&latest_job}) catch null else null;
    const auth_th = std.Thread.spawn(.{}, AuthJob.run, .{&auth_job}) catch null;
    const pi_models_th = if (want_pi_models) std.Thread.spawn(.{}, PiModelsJob.run, .{&pi_models_job}) catch null else null;
    const want_list_models = probe_auth_cli and spec.models_argv.len > 0;
    const list_models_th = if (want_list_models) std.Thread.spawn(.{}, ListModelsJob.run, .{&list_models_job}) catch null else null;

    var res = try verifyExecutableAlloc(a, path, timeout_ms, child_env);
    errdefer res.deinit(a);

    if (latest_th) |th| {
        th.join();
    } else if (probe_network and res.available) {
        latest_job.run();
    }
    defer latest_job.out.deinit(a);

    if (auth_th) |th| {
        th.join();
    } else if (res.available) {
        auth_job.run();
    }
    defer auth_job.out.deinit(a);

    if (pi_models_th) |th| {
        th.join();
    } else if (want_pi_models and res.available) {
        pi_models_job.run();
    }
    defer if (pi_models_job.out.len > 0) a.free(pi_models_job.out);

    if (list_models_th) |th| {
        th.join();
    } else if (want_list_models and res.available) {
        list_models_job.run();
    }
    defer if (list_models_job.out.len > 0) a.free(list_models_job.out);

    if (res.available) {
        if (latest_job.out.latest.len > 0) {
            res.latest_version = latest_job.out.latest;
            latest_job.out.latest = &.{};
            res.update_available = version_check.isNewerVersion(res.version, res.latest_version);
        }
        if (auth_job.out.account != null) {
            res.account = auth_job.out.account;
            auth_job.out.account = null;
        }
        if (auth_job.out.quota != null) {
            res.quota = auth_job.out.quota;
            auth_job.out.quota = null;
        }
        if (pi_models_job.out.len > 0) {
            res.models_json = pi_models_job.out;
            pi_models_job.out = &.{};
        } else if (list_models_job.out.len > 0) {
            res.models_json = list_models_job.out;
            list_models_job.out = &.{};
        }
    }
    return res;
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
        var account_logged_in = false;
        if (r.account) |*acc| {
            account_logged_in = acc.logged_in;
            const acc_raw = try acc.toJsonAlloc(a);
            defer a.free(acc_raw);
            try rb.fieldRaw(a, &f, "Account", acc_raw);
        } else if (extra_obj) |eo| {
            if (eo.get("Account")) |v| if (v != .null) {
                if (v == .object) {
                    if (v.object.get("logged_in")) |li| if (li == .bool) {
                        account_logged_in = li.bool;
                    };
                }
                const raw = try std.json.Stringify.valueAlloc(a, v, .{});
                defer a.free(raw);
                try rb.fieldRaw(a, &f, "Account", raw);
            };
        }

        // Quota: prefer fresh probe; preserve cached quota only while still logged in.
        if (r.quota) |*q| {
            const q_raw = try q.toJsonAlloc(a);
            defer a.free(q_raw);
            try rb.fieldRaw(a, &f, "Quota", q_raw);
        } else if (account_logged_in) {
            if (extra_obj) |eo| {
                if (eo.get("Quota")) |v| if (v != .null) {
                    const raw = try std.json.Stringify.valueAlloc(a, v, .{});
                    defer a.free(raw);
                    try rb.fieldRaw(a, &f, "Quota", raw);
                };
            }
        }

        if (r.models_json.len > 0) {
            try rb.fieldRaw(a, &f, "Models", r.models_json);
        } else if (extra_obj) |eo| {
            if (eo.get("Models")) |v| if (v != .null) {
                const raw = try std.json.Stringify.valueAlloc(a, v, .{});
                defer a.free(raw);
                try rb.fieldRaw(a, &f, "Models", raw);
            };
        }

        if (extra_obj) |eo| {
            inline for (.{ "Commands", "Launch" }) |k| {
                if (eo.get(k)) |v| {
                    if (v != .null) {
                        const raw = try std.json.Stringify.valueAlloc(a, v, .{});
                        defer a.free(raw);
                        try rb.fieldRaw(a, &f, k, raw);
                    }
                }
            }
        }
    }
    try rb.endObject(a);
    return rb.buf.toOwnedSlice(a);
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
fn configuredOrEnvExecutable(env: *const Env, settings: ?std.json.Value, spec: *const RuntimeSpec) []const u8 {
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
    var env = try Env.initProcess(a);
    defer env.deinit();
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
    try setSearchPath(a, &child_env, dirs);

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
        };
        if (prev) |p| {
            if (p.value == .object) cached[i] = p.value.object.get(spec.id);
        }
        if (only.len > 0 and !std.mem.eql(u8, only, spec.id) and cached[i] != null) continue;
        threads[i] = std.Thread.spawn(.{}, ProbeJob.run, .{&jobs[i]}) catch blk: {
            jobs[i].run();
            break :blk null;
        };
    }
    for (threads) |t| if (t) |th| th.join();
    defer for (&jobs) |*j| j.result.deinit(a);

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
        const info = try infoJsonAlloc(a, spec, &jobs[i].result, prev_entry);
        defer a.free(info);
        try rb.fieldRaw(a, &f, spec.id, info);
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
    var r = try probeRuntimeAlloc(a, spec, "", &.{d}, &env.map, null, "", 5000, false, false);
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

    var missing = try probeRuntimeAlloc(a, findSpec("claude").?, "", &.{d}, &env.map, null, "", 5000, false, false);
    defer missing.deinit(a);
    try testing.expect(!missing.available);
    try testing.expect(missing.diagnostic.len > 0);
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

test "parseModelListJsonAlloc keeps provider/model lines only" {
    const a = std.testing.allocator;
    const out = try parseModelListJsonAlloc(a, "Warning: banner\nopencode/big-pickle\r\n\nanthropic/claude-x\nnot a model\n/bad\n");
    defer a.free(out);
    try testing.expectEqualStrings("[{\"id\":\"opencode/big-pickle\",\"name\":\"opencode/big-pickle\"},{\"id\":\"anthropic/claude-x\",\"name\":\"anthropic/claude-x\"}]", out);
    try testing.expectError(error.NoModelsListed, parseModelListJsonAlloc(a, "no models\n"));
}
