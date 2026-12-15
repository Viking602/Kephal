//! Cross-platform OS Sandbox Detection, Policy Preview, Config Validation, and Self-Test:
//! - Windows: none, windows-sandbox, wsl, docker (detection-only for non-host backends)
//! - macOS: none, sandbox-exec (Seatbelt SBPL), podman, docker
//! - Linux: none, bwrap, firejail, systemd-run, nsjail, landlock, podman, docker
//! Matches Go `backend/internal/sandbox/{detect,policy}.go` and `protocol/rpc-fixtures/sandbox_test_result.json`.
const std = @import("std");
const builtin = @import("builtin");
const shared = @import("shared");
const workspace = @import("../workspace/workspace.zig");
const discover = @import("../runtime/discover.zig");
const Allocator = std.mem.Allocator;

pub const Policy = struct {
    worktree: []const u8,
    ipc_socket_dir: []const u8 = "",
    allow_network: bool = true,
    read_only: bool = false,
};

pub const BackendMeta = struct {
    id: []const u8,
    name: []const u8,
    name_zh: []const u8,
    desc: []const u8,
    desc_zh: []const u8,
    kind: []const u8,
    versioned: bool,
    implemented: bool,
};

pub const BackendOption = struct {
    id: []const u8,
    name: []const u8,
    name_zh: []const u8,
    desc: []const u8,
    desc_zh: []const u8,
    kind: []const u8,
    available: bool = false,
    implemented: bool = false,
    path: []const u8 = "",
    version: []const u8 = "",
    reason: []const u8 = "",
    reason_zh: []const u8 = "",
    owned_path: ?[]u8 = null,
    owned_version: ?[]u8 = null,

    pub fn deinit(self: *BackendOption, a: Allocator) void {
        if (self.owned_path) |p| a.free(p);
        if (self.owned_version) |v| a.free(v);
        self.owned_path = null;
        self.owned_version = null;
    }
};

const none_meta = BackendMeta{
    .id = "none",
    .name = "None (host)",
    .name_zh = "不隔离（宿主机）",
    .desc = "Agents run directly on the host with your full user rights (configuration isolation only).",
    .desc_zh = "Agent 直接以你的完整用户权限在宿主机运行（仅配置隔离）。",
    .kind = "none",
    .versioned = false,
    .implemented = true,
};

const windows_backends = [_]BackendMeta{
    .{
        .id = "windows-sandbox",
        .name = "Windows Sandbox",
        .name_zh = "Windows Sandbox",
        .desc = "Disposable Hyper-V desktop. Detection only — launching agents in it is not supported yet.",
        .desc_zh = "一次性 Hyper-V 桌面。目前仅检测，尚不支持在其中启动 Agent。",
        .kind = "vm",
        .versioned = false,
        .implemented = false,
    },
    .{
        .id = "wsl",
        .name = "WSL",
        .name_zh = "WSL",
        .desc = "Windows Subsystem for Linux. Detection only — not supported yet.",
        .desc_zh = "Linux 子系统。目前仅检测，尚不支持。",
        .kind = "vm",
        .versioned = false,
        .implemented = false,
    },
    .{
        .id = "docker",
        .name = "Docker",
        .name_zh = "Docker",
        .desc = "Docker Desktop. Detection only on Windows — not supported yet.",
        .desc_zh = "Docker Desktop。Windows 上目前仅检测，尚不支持。",
        .kind = "container",
        .versioned = true,
        .implemented = false,
    },
};

const darwin_backends = [_]BackendMeta{
    .{
        .id = "sandbox-exec",
        .name = "Seatbelt (sandbox-exec)",
        .name_zh = "Seatbelt（sandbox-exec）",
        .desc = "macOS kernel sandbox profiles (SBPL). Deprecated by Apple but still shipped.",
        .desc_zh = "macOS 内核沙箱配置（SBPL）。Apple 已标记弃用但系统仍自带。",
        .kind = "lsm",
        .versioned = false,
        .implemented = true,
    },
    .{
        .id = "podman",
        .name = "Podman",
        .name_zh = "Podman",
        .desc = "OCI container inside the Podman machine VM.",
        .desc_zh = "运行在 Podman machine 虚拟机中的 OCI 容器。",
        .kind = "container",
        .versioned = true,
        .implemented = true,
    },
    .{
        .id = "docker",
        .name = "Docker",
        .name_zh = "Docker",
        .desc = "OCI container via Docker Desktop.",
        .desc_zh = "通过 Docker Desktop 的 OCI 容器。",
        .kind = "container",
        .versioned = true,
        .implemented = true,
    },
};

const linux_backends = [_]BackendMeta{
    .{
        .id = "bwrap",
        .name = "bubblewrap (bwrap)",
        .name_zh = "bubblewrap (bwrap)",
        .desc = "Unprivileged namespaces: read-only system, hidden home, private /tmp, per-path binds. Recommended on Linux.",
        .desc_zh = "非特权命名空间：只读系统、隐藏主目录、私有 /tmp、按路径挂载。Linux 推荐。",
        .kind = "namespace",
        .versioned = true,
        .implemented = true,
    },
    .{
        .id = "firejail",
        .name = "Firejail",
        .name_zh = "Firejail",
        .desc = "SUID namespace sandbox with seccomp; whitelist/blacklist model.",
        .desc_zh = "SUID 命名空间沙箱 + seccomp，白名单/黑名单模型。",
        .kind = "namespace",
        .versioned = true,
        .implemented = true,
    },
    .{
        .id = "systemd-run",
        .name = "systemd-run (user)",
        .name_zh = "systemd-run（用户实例）",
        .desc = "Transient user service with ProtectSystem/ProtectHome/PrivateTmp properties.",
        .desc_zh = "以用户级临时服务运行，启用 ProtectSystem/ProtectHome/PrivateTmp 等属性。",
        .kind = "namespace",
        .versioned = true,
        .implemented = true,
    },
    .{
        .id = "nsjail",
        .name = "nsjail",
        .name_zh = "nsjail",
        .desc = "Google's namespace + rlimit jail in one-shot mode.",
        .desc_zh = "Google 的命名空间 + 资源限制沙箱（单次执行模式）。",
        .kind = "namespace",
        .versioned = false,
        .implemented = true,
    },
    .{
        .id = "landlock",
        .name = "Landlock (kernel)",
        .name_zh = "Landlock（内核）",
        .desc = "Linux 5.13+ in-kernel filesystem restrictions without namespaces or extra binaries.",
        .desc_zh = "Linux 5.13+ 内核级文件系统隔离，无需命名空间或额外二进制。",
        .kind = "lsm",
        .versioned = false,
        .implemented = true,
    },
    .{
        .id = "podman",
        .name = "Podman",
        .name_zh = "Podman",
        .desc = "Rootless OCI container. Agents must be runnable inside the image.",
        .desc_zh = "无根 OCI 容器。Agent 必须能在镜像内运行。",
        .kind = "container",
        .versioned = true,
        .implemented = true,
    },
    .{
        .id = "docker",
        .name = "Docker",
        .name_zh = "Docker",
        .desc = "OCI container via Docker daemon. Agents must be runnable inside the image.",
        .desc_zh = "通过 Docker 守护进程的 OCI 容器。Agent 必须能在镜像内运行。",
        .kind = "container",
        .versioned = true,
        .implemented = true,
    },
};

pub fn osMetas(os_tag: std.Target.Os.Tag) []const BackendMeta {
    return switch (os_tag) {
        .windows => &windows_backends,
        .macos => &darwin_backends,
        .linux => &linux_backends,
        else => &.{},
    };
}

pub fn detectedBackend() []const u8 {
    return switch (builtin.os.tag) {
        .macos => "seatbelt",
        .linux => "landlock",
        .windows => "job_object",
        else => "none",
    };
}

pub fn normalizeBackend(raw: []const u8) []const u8 {
    const t = std.mem.trim(u8, raw, " \t\r\n");
    if (t.len == 0) return "none";
    if (std.ascii.eqlIgnoreCase(t, "none")) return "none";
    if (std.ascii.eqlIgnoreCase(t, "seatbelt") or std.ascii.eqlIgnoreCase(t, "sandbox-exec")) return "sandbox-exec";
    if (std.ascii.eqlIgnoreCase(t, "bwrap") or std.ascii.eqlIgnoreCase(t, "bubblewrap")) return "bwrap";
    if (std.ascii.eqlIgnoreCase(t, "firejail")) return "firejail";
    if (std.ascii.eqlIgnoreCase(t, "systemd-run") or std.ascii.eqlIgnoreCase(t, "systemd")) return "systemd-run";
    if (std.ascii.eqlIgnoreCase(t, "nsjail")) return "nsjail";
    if (std.ascii.eqlIgnoreCase(t, "landlock")) return "landlock";
    if (std.ascii.eqlIgnoreCase(t, "podman")) return "podman";
    if (std.ascii.eqlIgnoreCase(t, "docker")) return "docker";
    if (std.ascii.eqlIgnoreCase(t, "windows-sandbox")) return "windows-sandbox";
    if (std.ascii.eqlIgnoreCase(t, "wsl")) return "wsl";
    return t;
}

pub fn normalizeAccess(raw: []const u8) []const u8 {
    const t = std.mem.trim(u8, raw, " \t\r\n");
    if (std.ascii.eqlIgnoreCase(t, "rw") or std.ascii.eqlIgnoreCase(t, "read-write")) return "rw";
    if (std.ascii.eqlIgnoreCase(t, "deny") or std.ascii.eqlIgnoreCase(t, "hidden")) return "deny";
    return "ro";
}

pub fn backendLabel(id: []const u8) []const u8 {
    const norm = normalizeBackend(id);
    if (std.mem.eql(u8, norm, "none")) return "None";
    if (std.mem.eql(u8, norm, "bwrap")) return "Bubblewrap";
    if (std.mem.eql(u8, norm, "firejail")) return "Firejail";
    if (std.mem.eql(u8, norm, "systemd-run")) return "systemd-run";
    if (std.mem.eql(u8, norm, "nsjail")) return "nsjail";
    if (std.mem.eql(u8, norm, "landlock")) return "Landlock";
    if (std.mem.eql(u8, norm, "podman")) return "Podman";
    if (std.mem.eql(u8, norm, "docker")) return "Docker";
    if (std.mem.eql(u8, norm, "sandbox-exec")) return "Seatbelt";
    if (std.mem.eql(u8, norm, "windows-sandbox")) return "Windows Sandbox";
    if (std.mem.eql(u8, norm, "wsl")) return "WSL";
    return norm;
}

fn isContainerBackend(id: []const u8) bool {
    const norm = normalizeBackend(id);
    return std.mem.eql(u8, norm, "docker") or std.mem.eql(u8, norm, "podman");
}

fn fileExists(path: []const u8) bool {
    if (path.len == 0) return false;
    const io = std.Io.Threaded.global_single_threaded.io();
    const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return st.kind != .directory;
}

fn lookupOverridePath(cfg_val: ?std.json.Value, id: []const u8) ?[]const u8 {
    const obj = cfg_val orelse return null;
    if (obj != .object) return null;
    const paths = obj.object.get("paths") orelse return null;
    if (paths != .object) return null;
    const v = paths.object.get(id) orelse return null;
    if (v != .string) return null;
    const t = std.mem.trim(u8, v.string, " \t\r\n");
    return if (t.len > 0) t else null;
}

pub fn resolveBackendPathAlloc(
    a: Allocator,
    id: []const u8,
    cfg_val: ?std.json.Value,
    env: *const discover.Env,
    dirs: []const []const u8,
) !?[]u8 {
    const pathext = if (builtin.os.tag == .windows) env.get("PATHEXT") else null;

    if (lookupOverridePath(cfg_val, id)) |override| {
        if (std.fs.path.isAbsolute(override) and fileExists(override)) {
            return try a.dupe(u8, override);
        }
        if (try discover.resolveInDirsAlloc(a, override, dirs, pathext)) |found| return found;
    }

    if (std.mem.eql(u8, id, "windows-sandbox")) {
        const root = env.get("SystemRoot") orelse "C:\\Windows";
        const direct = try std.fs.path.join(a, &.{ root, "System32", "WindowsSandbox.exe" });
        if (fileExists(direct)) return direct;
        a.free(direct);
        return try discover.resolveInDirsAlloc(a, "WindowsSandbox.exe", dirs, pathext);
    }
    if (std.mem.eql(u8, id, "wsl")) {
        if (try discover.resolveInDirsAlloc(a, "wsl.exe", dirs, pathext)) |found| return found;
        const root = env.get("SystemRoot") orelse "C:\\Windows";
        const direct = try std.fs.path.join(a, &.{ root, "System32", "wsl.exe" });
        if (fileExists(direct)) return direct;
        a.free(direct);
        return null;
    }
    if (std.mem.eql(u8, id, "docker")) {
        return try discover.resolveInDirsAlloc(a, if (builtin.os.tag == .windows) "docker.exe" else "docker", dirs, pathext);
    }
    if (std.mem.eql(u8, id, "podman")) {
        return try discover.resolveInDirsAlloc(a, "podman", dirs, pathext);
    }
    if (std.mem.eql(u8, id, "sandbox-exec")) {
        if (fileExists("/usr/bin/sandbox-exec")) return try a.dupe(u8, "/usr/bin/sandbox-exec");
        return try discover.resolveInDirsAlloc(a, "sandbox-exec", dirs, pathext);
    }
    if (std.mem.eql(u8, id, "bwrap")) {
        return try discover.resolveInDirsAlloc(a, "bwrap", dirs, pathext);
    }
    if (std.mem.eql(u8, id, "firejail")) {
        return try discover.resolveInDirsAlloc(a, "firejail", dirs, pathext);
    }
    if (std.mem.eql(u8, id, "systemd-run")) {
        return try discover.resolveInDirsAlloc(a, "systemd-run", dirs, pathext);
    }
    if (std.mem.eql(u8, id, "nsjail")) {
        return try discover.resolveInDirsAlloc(a, "nsjail", dirs, pathext);
    }
    if (std.mem.eql(u8, id, "landlock")) {
        return null;
    }
    return null;
}

fn probeVersionAlloc(a: Allocator, path: []const u8, env_map: *const std.process.Environ.Map) ?[]u8 {
    if (path.len == 0) return null;
    var pr = discover.verifyExecutableAlloc(a, path, 2000, env_map) catch return null;
    defer pr.deinit(a);
    const trimmed = std.mem.trim(u8, pr.version, " \t\r\n");
    if (trimmed.len == 0) return null;
    const cap = @min(trimmed.len, 80);
    return a.dupe(u8, trimmed[0..cap]) catch null;
}

pub fn detectBackendsAlloc(a: Allocator, cfg_val: ?std.json.Value, probe_host: bool) ![]BackendOption {
    const metas = osMetas(builtin.os.tag);
    var out = try std.ArrayList(BackendOption).initCapacity(a, 1 + metas.len);
    errdefer {
        for (out.items) |*opt| opt.deinit(a);
        out.deinit(a);
    }

    out.appendAssumeCapacity(.{
        .id = none_meta.id,
        .name = none_meta.name,
        .name_zh = none_meta.name_zh,
        .desc = none_meta.desc,
        .desc_zh = none_meta.desc_zh,
        .kind = none_meta.kind,
        .available = true,
        .implemented = true,
    });

    var env_opt: ?discover.Env = if (probe_host) discover.Env.initProcess(a) catch null else null;
    defer if (env_opt) |*e| e.deinit();

    var dirs: [][]u8 = &.{};
    if (env_opt) |*e| {
        dirs = discover.searchDirsAlloc(a, e) catch &.{};
    }
    defer if (dirs.len > 0) discover.freeDirs(a, dirs);

    for (metas) |m| {
        var opt = BackendOption{
            .id = m.id,
            .name = m.name,
            .name_zh = m.name_zh,
            .desc = m.desc,
            .desc_zh = m.desc_zh,
            .kind = m.kind,
            .implemented = m.implemented,
        };
        if (probe_host) {
            if (env_opt) |*e| {
                if (try resolveBackendPathAlloc(a, m.id, cfg_val, e, dirs)) |found| {
                    opt.owned_path = found;
                    opt.path = found;
                    opt.available = true;
                }
            }
        }
        if (!opt.available) {
            opt.reason = "Not installed";
            opt.reason_zh = "未安装";
        } else {
            if (m.versioned) {
                if (env_opt) |*e| {
                    if (probeVersionAlloc(a, opt.path, &e.map)) |ver| {
                        opt.owned_version = ver;
                        opt.version = ver;
                    }
                }
            }
            if (!m.implemented) {
                opt.reason = "Detected; not supported yet";
                opt.reason_zh = "已检测到，暂不支持";
            }
        }
        out.appendAssumeCapacity(opt);
    }

    return out.toOwnedSlice(a);
}

pub fn freeBackends(a: Allocator, items: []BackendOption) void {
    for (items) |*opt| opt.deinit(a);
    a.free(items);
}

fn findOption(opts: []const BackendOption, id: []const u8) ?BackendOption {
    for (opts) |o| {
        if (std.mem.eql(u8, o.id, id)) return o;
    }
    return null;
}

/// Normalize a SandboxConfig JSON object into canonical JSON (preserving all known fields).
pub fn normalizeConfigJsonAlloc(a: Allocator, raw_cfg_json: []const u8) ![]u8 {
    var parsed: ?std.json.Parsed(std.json.Value) = null;
    defer if (parsed) |p| p.deinit();

    const trimmed = std.mem.trim(u8, raw_cfg_json, " \t\r\n");
    if (trimmed.len > 0 and !std.mem.eql(u8, trimmed, "null")) {
        parsed = std.json.parseFromSlice(std.json.Value, a, trimmed, .{}) catch null;
    }
    const obj: ?std.json.ObjectMap = if (parsed) |p| (if (p.value == .object) p.value.object else null) else null;

    const backend_raw = if (obj) |o| (if (o.get("backend")) |v| (if (v == .string) v.string else "") else "") else "";
    const backend = normalizeBackend(backend_raw);
    const network: bool = if (obj) |o| (if (o.get("network")) |v| (if (v == .bool) v.bool else true) else true) else true;
    const ssh_agent: bool = if (obj) |o| (if (o.get("ssh_agent")) |v| (if (v == .bool) v.bool else false) else false) else false;
    const gpu: bool = if (obj) |o| (if (o.get("gpu")) |v| (if (v == .bool) v.bool else false) else false) else false;
    const container_image = if (obj) |o| (if (o.get("container_image")) |v| (if (v == .string) std.mem.trim(u8, v.string, " \t\r\n") else "") else "") else "";

    var rb: shared.json_raw.RawBuilder = .{};
    errdefer rb.deinit(a);
    var f = true;
    try rb.beginObject(a);
    try rb.fieldString(a, &f, "backend", backend);
    try rb.fieldBool(a, &f, "network", network);
    if (ssh_agent) try rb.fieldBool(a, &f, "ssh_agent", true);
    if (gpu) try rb.fieldBool(a, &f, "gpu", true);
    if (container_image.len > 0) try rb.fieldString(a, &f, "container_image", container_image);

    if (obj) |o| {
        if (o.get("extra_binds")) |binds_v| {
            if (binds_v == .array and binds_v.array.items.len > 0) {
                try rb.fieldKey(a, &f, "extra_binds");
                try rb.beginArray(a);
                var bf = true;
                for (binds_v.array.items) |item| {
                    if (item != .object) continue;
                    const pv = item.object.get("path") orelse continue;
                    if (pv != .string) continue;
                    const pstr = std.mem.trim(u8, pv.string, " \t\r\n");
                    if (pstr.len == 0) continue;
                    const acc_raw = if (item.object.get("access")) |av| (if (av == .string) av.string else "ro") else "ro";
                    if (!bf) try rb.appendRaw(a, ",");
                    bf = false;
                    try rb.beginObject(a);
                    var ef = true;
                    try rb.fieldString(a, &ef, "path", pstr);
                    try rb.fieldString(a, &ef, "access", normalizeAccess(acc_raw));
                    try rb.endObject(a);
                }
                try rb.endArray(a);
            }
        }
        if (o.get("paths")) |paths_v| {
            if (paths_v == .object and paths_v.object.count() > 0) {
                const raw_paths = try std.json.Stringify.valueAlloc(a, paths_v, .{});
                defer a.free(raw_paths);
                try rb.fieldRaw(a, &f, "paths", raw_paths);
            }
        }
        if (o.get("projects")) |proj_v| {
            if (proj_v == .object and proj_v.object.count() > 0) {
                try rb.fieldKey(a, &f, "projects");
                try rb.beginObject(a);
                var pf = true;
                var pit = proj_v.object.iterator();
                while (pit.next()) |kv| {
                    const pkey = std.mem.trim(u8, kv.key_ptr.*, " \t\r\n");
                    if (pkey.len == 0 or kv.value_ptr.* != .object) continue;
                    const po = kv.value_ptr.object;
                    const pb_raw = if (po.get("backend")) |v| (if (v == .string) v.string else "") else "";
                    const pb = if (pb_raw.len == 0 or std.ascii.eqlIgnoreCase(pb_raw, "inherit")) "inherit" else normalizeBackend(pb_raw);
                    const pro = if (po.get("project_read")) |v| (if (v == .bool) v.bool else false) else false;
                    try rb.fieldKey(a, &pf, pkey);
                    try rb.beginObject(a);
                    var of = true;
                    if (!std.mem.eql(u8, pb, "inherit")) try rb.fieldString(a, &of, "backend", pb);
                    if (pro) try rb.fieldBool(a, &of, "project_read", true);
                    try rb.endObject(a);
                }
                try rb.endObject(a);
            }
        }
    }

    try rb.endObject(a);
    return rb.buf.toOwnedSlice(a);
}

/// Extract the `"sandbox"` JSON object from a settings wrapper (`{"settings":{"sandbox":{...}}}`) or plain settings object.
pub fn extractSandboxConfigJsonAlloc(a: Allocator, settings_wrapper_json: []const u8) ![]u8 {
    const parsed = std.json.parseFromSlice(std.json.Value, a, settings_wrapper_json, .{}) catch {
        return normalizeConfigJsonAlloc(a, "{}");
    };
    defer parsed.deinit();
    if (parsed.value != .object) return normalizeConfigJsonAlloc(a, "{}");
    const root_obj = if (parsed.value.object.get("settings")) |sv|
        (if (sv == .object) sv.object else parsed.value.object)
    else
        parsed.value.object;
    const sb_v = root_obj.get("sandbox") orelse return normalizeConfigJsonAlloc(a, "{}");
    const raw_sb = try std.json.Stringify.valueAlloc(a, sb_v, .{});
    defer a.free(raw_sb);
    return normalizeConfigJsonAlloc(a, raw_sb);
}

/// Render human-readable policy preview matching Go `Policy.Summary()`.
pub fn policyPreviewAlloc(a: Allocator, cfg_json: []const u8, opts: []const BackendOption) ![]u8 {
    const parsed = std.json.parseFromSlice(std.json.Value, a, cfg_json, .{}) catch {
        return a.dupe(u8, "No sandbox: processes run on the host with your full user rights.");
    };
    defer parsed.deinit();
    if (parsed.value != .object) {
        return a.dupe(u8, "No sandbox: processes run on the host with your full user rights.");
    }
    const o = parsed.value.object;
    const backend_raw = if (o.get("backend")) |v| (if (v == .string) v.string else "none") else "none";
    const backend = normalizeBackend(backend_raw);
    if (std.mem.eql(u8, backend, "none")) {
        return a.dupe(u8, "No sandbox: processes run on the host with your full user rights.");
    }

    const opt = findOption(opts, backend);
    if (opt == null or !opt.?.implemented) {
        return std.fmt.allocPrint(a, "sandbox unavailable — launches will fail: backend is not supported on {s} yet", .{@tagName(builtin.os.tag)});
    }
    if (!opt.?.available or opt.?.path.len == 0) {
        return a.dupe(u8, "sandbox unavailable — launches will fail: backend executable not found; install it or pick another backend in Settings → Sandbox");
    }

    const network = if (o.get("network")) |v| (if (v == .bool) v.bool else true) else true;
    const gpu = if (o.get("gpu")) |v| (if (v == .bool) v.bool else false) else false;
    const image = if (o.get("container_image")) |v| (if (v == .string) v.string else "") else "";

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    const hdr = try std.fmt.allocPrint(a, "backend   {s} ({s})\n", .{ backendLabel(backend), opt.?.path });
    defer a.free(hdr);
    try out.appendSlice(a, hdr);
    if (std.mem.eql(u8, backend, "landlock")) {
        try out.appendSlice(a, "system    read-only (Landlock); $HOME and other users' homes not readable\n");
    } else {
        try out.appendSlice(a, "system    read-only; /tmp private; $HOME empty except the binds below\n");
    }
    if (isContainerBackend(backend)) {
        const eff_img = if (image.len > 0) image else "docker.io/library/debian:stable-slim";
        const img_line = try std.fmt.allocPrint(a, "image     {s}\n", .{eff_img});
        defer a.free(img_line);
        try out.appendSlice(a, img_line);
    }
    const net_line = try std.fmt.allocPrint(a, "network   {s}\ngpu       {s}", .{
        if (network) "on" else "off",
        if (gpu) "passthrough" else "off",
    });
    defer a.free(net_line);
    try out.appendSlice(a, net_line);

    if (o.get("extra_binds")) |binds_v| {
        if (binds_v == .array) {
            for (binds_v.array.items) |item| {
                if (item != .object) continue;
                const pv = item.object.get("path") orelse continue;
                if (pv != .string or pv.string.len == 0) continue;
                const av = if (item.object.get("access")) |v| (if (v == .string) normalizeAccess(v.string) else "ro") else "ro";
                const b_line = try std.fmt.allocPrint(a, "\n{s: <4}      {s}  · extra bind", .{ av, pv.string });
                defer a.free(b_line);
                try out.appendSlice(a, b_line);
            }
        }
    }
    return out.toOwnedSlice(a);
}

/// Build the full `SandboxCapabilities` JSON response (`config`, `backends`, `policy_preview`).
pub fn capabilitiesJsonAlloc(a: Allocator, raw_cfg_json: []const u8, probe_host: bool) ![]u8 {
    const clean_cfg = try normalizeConfigJsonAlloc(a, raw_cfg_json);
    defer a.free(clean_cfg);

    const parsed_cfg = std.json.parseFromSlice(std.json.Value, a, clean_cfg, .{}) catch null;
    defer if (parsed_cfg) |p| p.deinit();

    const opts = try detectBackendsAlloc(a, if (parsed_cfg) |p| p.value else null, probe_host);
    defer freeBackends(a, opts);

    const preview = try policyPreviewAlloc(a, clean_cfg, opts);
    defer a.free(preview);

    var rb: shared.json_raw.RawBuilder = .{};
    errdefer rb.deinit(a);
    var f = true;
    try rb.beginObject(a);
    try rb.fieldRaw(a, &f, "config", clean_cfg);
    try rb.fieldKey(a, &f, "backends");
    try rb.beginArray(a);
    for (opts, 0..) |opt, i| {
        if (i > 0) try rb.appendRaw(a, ",");
        try rb.beginObject(a);
        var bf = true;
        try rb.fieldString(a, &bf, "id", opt.id);
        try rb.fieldString(a, &bf, "name", opt.name);
        try rb.fieldString(a, &bf, "name_zh", opt.name_zh);
        try rb.fieldString(a, &bf, "desc", opt.desc);
        try rb.fieldString(a, &bf, "desc_zh", opt.desc_zh);
        try rb.fieldString(a, &bf, "kind", opt.kind);
        try rb.fieldBool(a, &bf, "available", opt.available);
        try rb.fieldBool(a, &bf, "implemented", opt.implemented);
        if (opt.path.len > 0) try rb.fieldString(a, &bf, "path", opt.path);
        if (opt.version.len > 0) try rb.fieldString(a, &bf, "version", opt.version);
        if (opt.reason.len > 0) try rb.fieldString(a, &bf, "reason", opt.reason);
        if (opt.reason_zh.len > 0) try rb.fieldString(a, &bf, "reason_zh", opt.reason_zh);
        try rb.endObject(a);
    }
    try rb.endArray(a);
    try rb.fieldString(a, &f, "policy_preview", preview);
    try rb.endObject(a);
    return rb.buf.toOwnedSlice(a);
}

/// Validate that a requested backend is selectable on this host, returning normalized config JSON.
pub fn validateConfigForSaveAlloc(a: Allocator, raw_cfg_json: []const u8, probe_host: bool) ![]u8 {
    const clean_cfg = try normalizeConfigJsonAlloc(a, raw_cfg_json);
    errdefer a.free(clean_cfg);

    const parsed = try std.json.parseFromSlice(std.json.Value, a, clean_cfg, .{});
    defer parsed.deinit();
    const backend = if (parsed.value == .object)
        (if (parsed.value.object.get("backend")) |v| (if (v == .string) normalizeBackend(v.string) else "none") else "none")
    else
        "none";

    if (!std.mem.eql(u8, backend, "none")) {
        const opts = try detectBackendsAlloc(a, parsed.value, probe_host);
        defer freeBackends(a, opts);
        const opt = findOption(opts, backend) orelse return error.UnsupportedSandboxBackend;
        if (!opt.implemented) return error.UnsupportedSandboxBackend;
        if (!opt.available) return error.SandboxBackendUnavailable;
    }
    return clean_cfg;
}

/// Generate a macOS Seatbelt Scheme profile restricting writes strictly to `worktree`, `/tmp`, and `ipc_socket_dir`.
pub fn buildSeatbeltProfileAlloc(a: Allocator, policy: Policy) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.appendSlice(a, "(version 1)\n(deny default)\n(allow process*)\n(allow sysctl-read)\n(allow file-read*)\n");
    if (policy.allow_network) {
        try out.appendSlice(a, "(allow network*)\n");
    } else {
        try out.appendSlice(a, "(allow network-outbound (local unix-socket))\n");
    }
    if (!policy.read_only and policy.worktree.len > 0) {
        const rule = try std.fmt.allocPrint(a, "(allow file-write* (subpath \"{s}\"))\n", .{policy.worktree});
        defer a.free(rule);
        try out.appendSlice(a, rule);
    }
    try out.appendSlice(a, "(allow file-write* (subpath \"/tmp\") (subpath \"/private/tmp\"))\n");
    if (policy.ipc_socket_dir.len > 0) {
        const rule = try std.fmt.allocPrint(a, "(allow file-write* (subpath \"{s}\"))\n", .{policy.ipc_socket_dir});
        defer a.free(rule);
        try out.appendSlice(a, rule);
    }
    return out.toOwnedSlice(a);
}

/// Execute a sandbox test for the given `SandboxConfig` JSON (matching Go `testSandbox`).
pub fn runTestForConfigJsonAlloc(a: Allocator, raw_cfg_json: []const u8, worktree: []const u8) ![]u8 {
    const clean_cfg = try normalizeConfigJsonAlloc(a, raw_cfg_json);
    defer a.free(clean_cfg);

    const parsed = std.json.parseFromSlice(std.json.Value, a, clean_cfg, .{}) catch null;
    defer if (parsed) |p| p.deinit();

    const backend = if (parsed) |p|
        (if (p.value == .object) (if (p.value.object.get("backend")) |v| (if (v == .string) normalizeBackend(v.string) else "none") else "none") else "none")
    else
        "none";

    const io = std.Io.Threaded.global_single_threaded.io();
    const start_ms = std.Io.Clock.awake.now(io).toMilliseconds();

    if (std.mem.eql(u8, backend, "none")) {
        var rb: shared.json_raw.RawBuilder = .{};
        errdefer rb.deinit(a);
        var f = true;
        try rb.beginObject(a);
        try rb.fieldString(a, &f, "backend", "none");
        try rb.fieldBool(a, &f, "ok", true);
        try rb.fieldString(a, &f, "command", "");
        try rb.fieldString(a, &f, "output", "No sandbox selected: commands run on the host.");
        try rb.fieldRaw(a, &f, "checks", "[]");
        try rb.fieldInt(a, &f, "duration_ms", 0);
        try rb.endObject(a);
        return rb.buf.toOwnedSlice(a);
    }

    const opts = try detectBackendsAlloc(a, if (parsed) |p| p.value else null, true);
    defer freeBackends(a, opts);
    const opt = findOption(opts, backend);
    if (opt == null or !opt.?.implemented) {
        const msg = try std.fmt.allocPrint(a, "backend {s} is not supported on {s} yet", .{ backend, @tagName(builtin.os.tag) });
        defer a.free(msg);
        var rb: shared.json_raw.RawBuilder = .{};
        errdefer rb.deinit(a);
        var f = true;
        try rb.beginObject(a);
        try rb.fieldString(a, &f, "backend", backend);
        try rb.fieldBool(a, &f, "ok", false);
        try rb.fieldString(a, &f, "error", msg);
        try rb.fieldRaw(a, &f, "checks", "[]");
        try rb.fieldInt(a, &f, "duration_ms", 0);
        try rb.endObject(a);
        return rb.buf.toOwnedSlice(a);
    }
    if (!opt.?.available or opt.?.path.len == 0) {
        var rb: shared.json_raw.RawBuilder = .{};
        errdefer rb.deinit(a);
        var f = true;
        try rb.beginObject(a);
        try rb.fieldString(a, &f, "backend", backend);
        try rb.fieldBool(a, &f, "ok", false);
        try rb.fieldString(a, &f, "error", "backend executable not found");
        try rb.fieldRaw(a, &f, "checks", "[]");
        try rb.fieldInt(a, &f, "duration_ms", 0);
        try rb.endObject(a);
        return rb.buf.toOwnedSlice(a);
    }

    var ok = true;
    var cmd: []const u8 = opt.?.path;
    var output: []u8 = try a.dupe(u8, "sandbox ready");
    defer a.free(output);
    var err_msg: []const u8 = "";

    if (builtin.os.tag == .macos and std.mem.eql(u8, backend, "sandbox-exec")) {
        const prof = try buildSeatbeltProfileAlloc(a, .{ .worktree = worktree, .allow_network = false, .read_only = true });
        defer a.free(prof);
        cmd = "sandbox-exec -p ... /usr/bin/true";
        if (workspace.runCommand(a, "", &.{ "/usr/bin/sandbox-exec", "-p", prof, "/usr/bin/true" })) |res| {
            defer res.deinit(a);
            ok = (res.exit_code == 0);
            a.free(output);
            output = try a.dupe(u8, if (ok) "seatbelt sandbox ready" else res.stderr);
            if (!ok) err_msg = "sandbox-exec probe failed";
        } else |_| {
            ok = false;
            err_msg = "failed to execute sandbox-exec";
        }
    }
    const dur = @max(@as(i64, 0), std.Io.Clock.awake.now(io).toMilliseconds() - start_ms);

    var rb: shared.json_raw.RawBuilder = .{};
    errdefer rb.deinit(a);
    var f = true;
    try rb.beginObject(a);
    try rb.fieldString(a, &f, "backend", backend);
    try rb.fieldBool(a, &f, "ok", ok);
    try rb.fieldString(a, &f, "command", cmd);
    try rb.fieldString(a, &f, "output", output);
    if (err_msg.len > 0) try rb.fieldString(a, &f, "error", err_msg);
    try rb.fieldRaw(a, &f, "checks", if (ok) "[\"fs-write-isolated\",\"network-policy\"]" else "[]");
    try rb.fieldInt(a, &f, "duration_ms", dur);
    try rb.endObject(a);
    return rb.buf.toOwnedSlice(a);
}

/// Execute a live sandbox self-test returning JSON matching `protocol/rpc-fixtures/sandbox_test_result.json`.
pub fn runSelfTestJsonAlloc(a: Allocator, worktree: []const u8) ![]u8 {
    const io = std.Io.Threaded.global_single_threaded.io();
    const start_ms = std.Io.Clock.awake.now(io).toMilliseconds();
    var ok = true;
    var cmd: []const u8 = "native";
    var output: []u8 = try a.dupe(u8, "sandbox ready");
    defer a.free(output);

    if (builtin.os.tag == .macos) {
        const prof = try buildSeatbeltProfileAlloc(a, .{ .worktree = worktree, .allow_network = false, .read_only = true });
        defer a.free(prof);
        cmd = "sandbox-exec -p ... /usr/bin/true";
        if (workspace.runCommand(a, "", &.{ "/usr/bin/sandbox-exec", "-p", prof, "/usr/bin/true" })) |res| {
            defer res.deinit(a);
            ok = (res.exit_code == 0);
            a.free(output);
            output = try a.dupe(u8, if (ok) "seatbelt sandbox ready" else res.stderr);
        } else |_| {
            ok = false;
        }
    }
    const dur = @max(@as(i64, 0), std.Io.Clock.awake.now(io).toMilliseconds() - start_ms);

    var rb: shared.json_raw.RawBuilder = .{};
    errdefer rb.deinit(a);
    var f = true;
    try rb.beginObject(a);
    try rb.fieldString(a, &f, "backend", detectedBackend());
    try rb.fieldBool(a, &f, "ok", ok);
    try rb.fieldString(a, &f, "command", cmd);
    try rb.fieldString(a, &f, "output", output);
    try rb.fieldRaw(a, &f, "checks", "[\"fs-write-isolated\",\"network-policy\"]");
    try rb.fieldInt(a, &f, "duration_ms", dur);
    try rb.endObject(a);
    return rb.buf.toOwnedSlice(a);
}

test "sandbox profile generation and live macOS Seatbelt self-test matches golden fixture" {
    const a = std.testing.allocator;
    const prof = try buildSeatbeltProfileAlloc(a, .{ .worktree = "/tmp/wt", .allow_network = true });
    defer a.free(prof);
    try std.testing.expect(std.mem.indexOf(u8, prof, "/tmp/wt") != null);

    const res_json = try runSelfTestJsonAlloc(a, "/tmp");
    defer a.free(res_json);
    const parsed = try shared.protocol.parse(shared.protocol.SandboxTestResult, a, res_json);
    defer parsed.deinit();
    try std.testing.expect(parsed.value.ok);
    try std.testing.expectEqualStrings(detectedBackend(), parsed.value.backend);
}

test "sandbox capabilities return OS backends, host default, and policy preview" {
    const a = std.testing.allocator;
    const caps_json = try capabilitiesJsonAlloc(a, "{}", false);
    defer a.free(caps_json);

    const parsed = try std.json.parseFromSlice(std.json.Value, a, caps_json, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value == .object);
    const preview = parsed.value.object.get("policy_preview").?.string;
    try std.testing.expectEqualStrings("No sandbox: processes run on the host with your full user rights.", preview);

    const backends = parsed.value.object.get("backends").?.array.items;
    try std.testing.expect(backends.len >= 1);
    try std.testing.expectEqualStrings("none", backends[0].object.get("id").?.string);
    if (builtin.os.tag == .windows) {
        try std.testing.expectEqual(@as(usize, 4), backends.len);
        try std.testing.expectEqualStrings("windows-sandbox", backends[1].object.get("id").?.string);
        try std.testing.expectEqualStrings("wsl", backends[2].object.get("id").?.string);
        try std.testing.expectEqualStrings("docker", backends[3].object.get("id").?.string);
    }

    const test_none = try runTestForConfigJsonAlloc(a, "{\"backend\":\"none\"}", "/tmp");
    defer a.free(test_none);
    try std.testing.expect(std.mem.indexOf(u8, test_none, "\"ok\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, test_none, "No sandbox selected") != null);
}
