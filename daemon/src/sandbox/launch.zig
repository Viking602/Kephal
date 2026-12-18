//! Sandboxed process launches: the policy builder and backend argv of Go
//! internal/sandbox/{policy,argv}.go, plus the dag-shell part of Go
//! internal/app/sandbox.go (resolveSandbox, applyNodeSandbox, dagIsolation).
//!
//! The global backend comes from Settings > Sandbox (settings_json "sandbox").
//! Backend "none" runs on the host, like Go. A selected backend that this host
//! or this build cannot run gives a Policy with `err` set: the launch then fails
//! with that text and never falls back to the host.
//!
//! Every function takes an arena allocator; results borrow from it.
const std = @import("std");
const builtin = @import("builtin");
const shared = @import("shared");
const sandbox = @import("sandbox.zig");
const discover = @import("../runtime/discover.zig");
const Allocator = std.mem.Allocator;

pub const Access = enum { ro, rw, deny };

/// Go NormalizeSandboxAccess: "" and unknown values are read-only.
pub fn parseAccess(raw: []const u8) Access {
    const n = sandbox.normalizeAccess(raw);
    if (std.mem.eql(u8, n, "rw")) return .rw;
    if (std.mem.eql(u8, n, "deny")) return .deny;
    return .ro;
}

/// One path exposed (or hidden) inside the sandbox at the same path.
pub const Mount = struct {
    path: []const u8,
    access: Access,
    dir: bool,
    why: []const u8,
};

pub const Bind = struct { path: []const u8, access: Access };

/// Go DefaultSandboxImage.
pub const default_image = "docker.io/library/debian:stable-slim";

/// A resolved launch description for one backend. `err` set: every launch fails.
pub const Policy = struct {
    backend: []const u8,
    exe: []const u8 = "",
    cwd: []const u8 = "",
    home: []const u8 = "",
    mounts: []const Mount = &.{},
    network: bool = true,
    gpu: bool = false,
    interactive: bool = false,
    image: []const u8 = "",
    uid: u32 = 0,
    gid: u32 = 0,
    notes: []const []const u8 = &.{},
    err: []const u8 = "",

    /// Go DenyEnforced: Landlock cannot hide a path inside an allowed tree.
    pub fn denyEnforced(p: Policy) bool {
        if (!std.mem.eql(u8, p.backend, "landlock")) return true;
        for (p.mounts) |m| if (m.access == .deny) return false;
        return true;
    }

    /// Variables the sandbox sets for the child (Go EnvOverrides).
    pub fn envOverrides(p: Policy, a: Allocator, host_path: []const u8) ![]const [2][]const u8 {
        var out: std.ArrayList([2][]const u8) = .empty;
        try out.append(a, .{ "KEPHAL_SANDBOX", p.backend });
        if (!std.mem.eql(u8, p.backend, "landlock") and !std.mem.eql(u8, p.backend, "sandbox-exec"))
            try out.append(a, .{ "TMPDIR", "/tmp" });
        if (isContainer(p.backend)) {
            const std_path = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin";
            const path = if (host_path.len > 0) try std.fmt.allocPrint(a, "{s}:{s}", .{ host_path, std_path }) else std_path;
            try out.append(a, .{ "PATH", path });
            try out.append(a, .{ "HOME", p.home });
        }
        return out.items;
    }

    /// The wrapper argv in front of the target program (Go Prefix). `env_names`
    /// lists variables to forward by name for backends that do not inherit them.
    pub fn prefix(p: Policy, a: Allocator, env_names: []const []const u8) ![]const []const u8 {
        if (p.err.len > 0) return error.SandboxUnavailable;
        const b = p.backend;
        if (std.mem.eql(u8, b, "bwrap")) return p.bwrapArgs(a);
        if (std.mem.eql(u8, b, "firejail")) return p.firejailArgs(a);
        if (std.mem.eql(u8, b, "systemd-run")) return p.systemdRunArgs(a, env_names);
        if (std.mem.eql(u8, b, "nsjail")) return p.nsjailArgs(a);
        if (std.mem.eql(u8, b, "landlock")) return p.landlockArgs(a);
        if (isContainer(b)) return p.containerArgs(a, env_names);
        if (std.mem.eql(u8, b, "sandbox-exec")) {
            const out = try a.alloc([]const u8, 3);
            out[0] = p.exe;
            out[1] = "-p";
            out[2] = try p.seatbeltProfile(a);
            return out;
        }
        return error.SandboxUnavailable;
    }

    fn bwrapArgs(p: Policy, a: Allocator) ![]const []const u8 {
        var v: std.ArrayList([]const u8) = .empty;
        try v.appendSlice(a, &.{ p.exe, "--die-with-parent", "--unshare-pid", "--unshare-ipc", "--unshare-uts", "--unshare-cgroup-try" });
        // No controlling TTY to protect: a new session also blocks TIOCSTI escapes.
        if (!p.interactive) try v.append(a, "--new-session");
        if (!p.network) try v.append(a, "--unshare-net");
        try v.appendSlice(a, &.{ "--ro-bind", "/", "/", "--dev", "/dev", "--proc", "/proc", "--tmpfs", "/tmp", "--tmpfs", "/var/tmp", "--tmpfs", "/run/user" });
        if (p.home.len > 0 and !std.mem.eql(u8, p.home, "/")) try v.appendSlice(a, &.{ "--tmpfs", p.home });
        if (p.gpu) for (try gpuDevices(a)) |d| try v.appendSlice(a, &.{ "--dev-bind-try", d, d });
        for (p.mounts) |m| switch (m.access) {
            .rw => try v.appendSlice(a, &.{ "--bind-try", m.path, m.path }),
            .ro => try v.appendSlice(a, &.{ "--ro-bind-try", m.path, m.path }),
            .deny => if (m.dir)
                try v.appendSlice(a, &.{ "--perms", "0000", "--tmpfs", m.path, "--remount-ro", m.path })
            else
                try v.appendSlice(a, &.{ "--ro-bind", "/dev/null", m.path }),
        };
        if (p.cwd.len > 0) try v.appendSlice(a, &.{ "--chdir", p.cwd });
        try v.append(a, "--");
        return v.items;
    }

    fn firejailArgs(p: Policy, a: Allocator) ![]const []const u8 {
        var v: std.ArrayList([]const u8) = .empty;
        try v.appendSlice(a, &.{ p.exe, "--noprofile", "--quiet", "--deterministic-exit-code", "--nonewprivs", "--caps.drop=all", "--seccomp", "--noroot" });
        if (!p.network) try v.append(a, "--net=none");
        if (!p.gpu) try v.append(a, "--no3d");
        var need_tmp = false;
        for (p.mounts) |m| if (within(m.path, "/tmp") and m.access != .deny) {
            need_tmp = true;
        };
        if (!need_tmp) try v.append(a, "--private-tmp");
        try v.append(a, "--read-only=/");
        var home_listed = false;
        for (p.mounts) |m| switch (m.access) {
            .deny => try v.append(a, try cat(a, "--blacklist=", m.path)),
            else => {
                if (within(m.path, p.home) or within(m.path, "/tmp")) {
                    try v.append(a, try cat(a, "--whitelist=", m.path));
                    if (within(m.path, p.home)) home_listed = true;
                }
                if (m.access == .rw) {
                    try v.append(a, try cat(a, "--read-write=", m.path));
                } else if (within(m.path, p.home)) {
                    try v.append(a, try cat(a, "--read-only=", m.path));
                }
            },
        };
        if (!home_listed and p.home.len > 0) try v.append(a, "--private");
        try v.append(a, "--");
        return v.items;
    }

    fn systemdRunArgs(p: Policy, a: Allocator, env_names: []const []const u8) ![]const []const u8 {
        var v: std.ArrayList([]const u8) = .empty;
        try v.appendSlice(a, &.{ p.exe, "--user", "--quiet", "--collect", "--wait", "--same-dir" });
        try v.append(a, if (p.interactive) "--pty" else "--pipe");
        try v.appendSlice(a, &.{
            "-p", "PrivateUsers=yes",         "-p", "NoNewPrivileges=yes",
            "-p", "ProtectSystem=strict",     "-p", "ProtectHome=tmpfs",
            "-p", "PrivateTmp=yes",           "-p", "ProtectKernelTunables=yes",
            "-p", "ProtectControlGroups=yes", "-p", "RestrictSUIDSGID=yes",
        });
        if (!p.network) try v.appendSlice(a, &.{ "-p", "PrivateNetwork=yes" });
        if (!p.gpu) try v.appendSlice(a, &.{ "-p", "PrivateDevices=yes" });
        for (p.mounts) |m| {
            const q = try unitQuote(a, m.path);
            const key = switch (m.access) {
                .rw => "BindPaths=-",
                .ro => "BindReadOnlyPaths=-",
                .deny => "InaccessiblePaths=-",
            };
            try v.appendSlice(a, &.{ "-p", try cat(a, key, q) });
        }
        for (env_names) |n| try v.appendSlice(a, &.{ "-E", n });
        try v.append(a, "--");
        return v.items;
    }

    /// Go landlockArgs: the Kephal binary in its "sandbox-landlock" mode. Deny
    /// mounts are not passed: Landlock cannot hide a path inside an allowed tree.
    fn landlockArgs(p: Policy, a: Allocator) ![]const []const u8 {
        var v: std.ArrayList([]const u8) = .empty;
        try v.appendSlice(a, &.{ p.exe, landlock_helper_mode });
        for (p.mounts) |m| switch (m.access) {
            .rw => try v.appendSlice(a, &.{ "--rw", m.path }),
            .ro => try v.appendSlice(a, &.{ "--ro", m.path }),
            .deny => {},
        };
        if (p.home.len > 0) try v.appendSlice(a, &.{ "--hide", p.home });
        if (!p.network) try v.append(a, "--no-net");
        if (p.cwd.len > 0) try v.appendSlice(a, &.{ "--chdir", p.cwd });
        try v.append(a, "--");
        return v.items;
    }

    /// Go Policy.Signature: a digest of the wrapper argv. Warm process pools use it
    /// so a process started under one sandbox is never reused under another.
    pub fn signature(p: Policy, a: Allocator) ![]const u8 {
        const pre = p.prefix(a, &.{}) catch return "";
        var h = std.crypto.hash.sha2.Sha256.init(.{});
        for (pre, 0..) |s, i| {
            if (i > 0) h.update("\x00");
            h.update(s);
        }
        var out: [32]u8 = undefined;
        h.final(&out);
        const hex = std.fmt.bytesToHex(out, .lower);
        return a.dupe(u8, &hex);
    }

    fn nsjailArgs(p: Policy, a: Allocator) ![]const []const u8 {
        var v: std.ArrayList([]const u8) = .empty;
        try v.appendSlice(a, &.{
            p.exe,               "-Mo",            "--really_quiet", "--chroot",        "/",
            "--time_limit",      "0",              "--rlimit_as",    "inf",             "--rlimit_cpu",
            "inf",               "--rlimit_fsize", "inf",            "--rlimit_nofile", "max",
            "--rlimit_nproc",    "max",            "--rlimit_stack", "max",             "--keep_env",
            "--forward_signals",
        });
        try v.appendSlice(a, &.{ "-u", try std.fmt.allocPrint(a, "{d}:{d}:1", .{ p.uid, p.uid }), "-g", try std.fmt.allocPrint(a, "{d}:{d}:1", .{ p.gid, p.gid }) });
        if (p.interactive) try v.append(a, "--skip_setsid");
        if (p.network) try v.append(a, "--disable_clone_newnet");
        try v.appendSlice(a, &.{ "--tmpfsmount", "/tmp" });
        if (p.home.len > 0) try v.appendSlice(a, &.{ "--tmpfsmount", p.home });
        if (p.gpu) for (try gpuDevices(a)) |d| try v.appendSlice(a, &.{ "--bindmount", d });
        for (p.mounts) |m| switch (m.access) {
            .rw => try v.appendSlice(a, &.{ "--bindmount", m.path }),
            .ro => try v.appendSlice(a, &.{ "--bindmount_ro", m.path }),
            .deny => if (m.dir)
                try v.appendSlice(a, &.{ "--mount", try std.fmt.allocPrint(a, "none:{s}:tmpfs:mode=0000", .{m.path}) })
            else
                try v.appendSlice(a, &.{ "--bindmount_ro", try cat(a, "/dev/null:", m.path) }),
        };
        if (p.cwd.len > 0) try v.appendSlice(a, &.{ "--cwd", p.cwd });
        try v.append(a, "--");
        return v.items;
    }

    /// Host variables that must not leak into an OCI container (Go containerEnvSkip).
    const container_env_skip = [_][]const u8{ "PATH", "HOSTNAME", "TERM_PROGRAM", "XDG_RUNTIME_DIR", "DBUS_SESSION_BUS_ADDRESS", "DISPLAY", "WAYLAND_DISPLAY", "LD_LIBRARY_PATH", "LD_PRELOAD" };

    fn containerArgs(p: Policy, a: Allocator, env_names: []const []const u8) ![]const []const u8 {
        const podman = std.mem.eql(u8, p.backend, "podman");
        var v: std.ArrayList([]const u8) = .empty;
        try v.appendSlice(a, &.{ p.exe, "run", "--rm", "-i", "--init" });
        if (p.interactive) try v.append(a, "-t");
        try v.append(a, if (p.network) "--network=host" else "--network=none");
        if (podman) {
            try v.append(a, "--userns=keep-id");
        } else {
            try v.appendSlice(a, &.{ "--user", try std.fmt.allocPrint(a, "{d}:{d}", .{ p.uid, p.gid }) });
        }
        try v.appendSlice(a, &.{ "--security-opt=no-new-privileges", "--cap-drop=all" });
        if (p.home.len > 0) {
            if (podman) {
                try v.appendSlice(a, &.{ "--tmpfs", try cat(a, p.home, ":rw,mode=1777") });
            } else {
                try v.appendSlice(a, &.{ "--mount", try std.fmt.allocPrint(a, "type=tmpfs,destination={s},tmpfs-mode=1777", .{p.home}) });
            }
        }
        if (existsDir("/nix/store")) try v.appendSlice(a, &.{ "-v", "/nix:/nix:ro" });
        if (p.gpu) {
            if (!podman) try v.appendSlice(a, &.{ "--gpus", "all" });
            for (try gpuDevices(a)) |d| try v.appendSlice(a, &.{ "--device", d });
        }
        for (p.mounts) |m| switch (m.access) {
            .rw => try v.appendSlice(a, &.{ "-v", try std.fmt.allocPrint(a, "{s}:{s}:rw", .{ m.path, m.path }) }),
            .ro => try v.appendSlice(a, &.{ "-v", try std.fmt.allocPrint(a, "{s}:{s}:ro", .{ m.path, m.path }) }),
            .deny => if (!m.dir)
                try v.appendSlice(a, &.{ "-v", try std.fmt.allocPrint(a, "/dev/null:{s}:ro", .{m.path}) })
            else if (podman)
                try v.appendSlice(a, &.{ "--tmpfs", try cat(a, m.path, ":rw,mode=000") })
            else
                try v.appendSlice(a, &.{ "--mount", try std.fmt.allocPrint(a, "type=tmpfs,destination={s},tmpfs-mode=0000", .{m.path}) }),
        };
        if (p.cwd.len > 0) try v.appendSlice(a, &.{ "-w", p.cwd });
        const names = try a.dupe([]const u8, env_names);
        std.mem.sort([]const u8, names, {}, struct {
            fn lt(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.lessThan(u8, x, y);
            }
        }.lt);
        for (names) |n| {
            var skip = false;
            for (container_env_skip) |s| if (std.mem.eql(u8, s, n)) {
                skip = true;
            };
            if (skip and !std.mem.eql(u8, n, "PATH")) continue;
            try v.appendSlice(a, &.{ "-e", n });
        }
        try v.append(a, p.image);
        return v.items;
    }

    /// The macOS SBPL profile (Go SeatbeltProfile).
    fn seatbeltProfile(p: Policy, a: Allocator) ![]const u8 {
        var b: std.ArrayList(u8) = .empty;
        try b.appendSlice(a, "(version 1)\n(allow default)\n(deny file-write*)\n");
        try b.appendSlice(a, "(allow file-write* (subpath \"/private/tmp\") (subpath \"/private/var/folders\") (subpath \"/dev\"))\n");
        if (p.home.len > 0) try b.print(a, "(deny file-read* (subpath {f}))\n", .{std.json.fmt(p.home, .{})});
        for (p.mounts) |m| {
            const filter = if (m.dir) "subpath" else "literal";
            switch (m.access) {
                .ro => try b.print(a, "(allow file-read* ({s} {f}))\n", .{ filter, std.json.fmt(m.path, .{}) }),
                .rw => try b.print(a, "(allow file-read* file-write* ({s} {f}))\n", .{ filter, std.json.fmt(m.path, .{}) }),
                .deny => {},
            }
        }
        for (p.mounts) |m| if (m.access == .deny) {
            const filter = if (m.dir) "subpath" else "literal";
            try b.print(a, "(deny file-read* file-write* ({s} {f}))\n", .{ filter, std.json.fmt(m.path, .{}) });
        };
        if (!p.network) try b.appendSlice(a, "(deny network*)\n(allow network* (remote unix-socket))\n");
        return std.mem.trimEnd(u8, b.items, "\n");
    }
};

pub fn isContainer(backend: []const u8) bool {
    return std.mem.eql(u8, backend, "podman") or std.mem.eql(u8, backend, "docker");
}

/// What a launch needs from Kephal's side (Go sandbox.Input).
pub const Input = struct {
    backend: []const u8,
    backend_path: []const u8,
    project: []const u8 = "",
    /// Access of the project (worktree) root.
    project_access: Access = .rw,
    cwd: []const u8 = "",
    home: []const u8 = "",
    data_dir: []const u8 = "",
    /// Programs that must stay runnable: their install roots under $HOME are exposed read-only.
    executables: []const []const u8 = &.{},
    /// PATH entries; those under $HOME are exposed read-only.
    path_dirs: []const []const u8 = &.{},
    /// Runtime profile dirs or files (Go ProfileEnv / ProfileDirs): writable. The
    /// targets of symlinks inside a profile dir are exposed too (Go linkTargets).
    profile_dirs: []const []const u8 = &.{},
    /// Node mounts, relative to the project or absolute.
    node_mounts: []const Bind = &.{},
    extra_binds: []const Bind = &.{},
    writable_dirs: []const []const u8 = &.{},
    read_dirs: []const []const u8 = &.{},
    ssh_auth_sock: []const u8 = "",
    network: bool = true,
    gpu: bool = false,
    interactive: bool = false,
    image: []const u8 = "",
    uid: u32 = 0,
    gid: u32 = 0,
};

/// Resolve `in` into a Policy (Go BuildPolicy). Reads the filesystem only to
/// classify paths. Backend "none" returns null.
pub fn buildPolicy(a: Allocator, in: Input) !?Policy {
    const backend = sandbox.normalizeBackend(in.backend);
    if (std.mem.eql(u8, backend, "none")) return null;
    if (std.mem.trim(u8, in.backend_path, " \t\r\n").len == 0) return error.BackendNotInstalled;
    const home = try clean(a, in.home);
    var p: Policy = .{
        .backend = backend,
        .exe = in.backend_path,
        .cwd = if (in.cwd.len > 0) in.cwd else in.project,
        .home = home,
        .network = in.network,
        .gpu = in.gpu,
        .interactive = in.interactive,
        .image = std.mem.trim(u8, in.image, " \t\r\n"),
        .uid = in.uid,
        .gid = in.gid,
    };
    if (isContainer(backend) and p.image.len == 0) p.image = default_image;

    var ms: MountSet = .{};
    // Tool installs under $HOME (native claude, npm-global, nvm, cargo...).
    for (in.executables) |exe| for (try toolRoots(a, exe, home)) |root| try ms.add(a, root, .ro, true, "agent binary");
    for (in.path_dirs) |raw| {
        const d = try clean(a, std.mem.trim(u8, raw, " \t\r\n"));
        if (d.len > 0 and std.fs.path.isAbsolute(d) and within(d, home) and !std.mem.eql(u8, d, home) and existsDir(d))
            try ms.add(a, d, .ro, true, "PATH");
    }
    // Kephal data: only the parts an agent needs.
    if (in.data_dir.len > 0) {
        const dd = try clean(a, in.data_dir);
        const subs = [_]struct { name: []const u8, access: Access, why: []const u8 }{
            .{ .name = "runtime-profiles", .access = .rw, .why = "isolated runtime profiles" },
            .{ .name = "runtime-cli", .access = .ro, .why = "managed agent binaries and helpers" },
            .{ .name = "plugin-data", .access = .rw, .why = "hook shim plugin data" },
            .{ .name = "extensions", .access = .ro, .why = "skills & plugins" },
            .{ .name = "nodes", .access = .ro, .why = "DAG node plugins" },
            .{ .name = "tasks", .access = .ro, .why = "CLI task contracts" },
            .{ .name = "attachments", .access = .ro, .why = "chat attachments" },
        };
        for (subs) |s| {
            const full = try std.fs.path.join(a, &.{ dd, s.name });
            if (existsDir(full)) try ms.add(a, full, s.access, true, s.why);
        }
    }
    // Runtime profiles: writable; their symlink targets are credentials (writable)
    // or other linked files (read-only).
    for (in.profile_dirs) |raw| {
        const v = std.mem.trim(u8, raw, " \t\r\n");
        if (v.len == 0 or !std.fs.path.isAbsolute(v)) continue;
        const d = try clean(a, v);
        if (!existsDir(d)) {
            if (exists(d)) try ms.add(a, d, .rw, false, "runtime profile");
            continue;
        }
        try ms.add(a, d, .rw, true, "runtime profile");
        for (try linkTargets(a, d, 3)) |t| {
            const cred = isCredentialName(std.fs.path.basename(t));
            try ms.add(a, t, if (cred) .rw else .ro, existsDir(t), if (cred) "agent credentials" else "profile link");
        }
    }
    // Project / worktree.
    const proj = try clean(a, if (in.project.len > 0) in.project else in.cwd);
    if (proj.len > 0 and !std.mem.eql(u8, proj, ".")) {
        try ms.add(a, proj, in.project_access, true, "project");
        if (try gitCommonDir(a, proj)) |gd| if (!within(gd, proj)) try ms.add(a, gd, in.project_access, true, "git common dir");
    }
    for (in.node_mounts) |m| {
        var path = std.mem.trim(u8, m.path, " \t\r\n");
        if (path.len == 0) continue;
        if (!std.fs.path.isAbsolute(path)) path = try std.fs.path.join(a, &.{ proj, path });
        path = try clean(a, path);
        if (std.mem.eql(u8, path, proj) and m.access != .deny) {
            try ms.add(a, path, m.access, true, "node mount");
            continue;
        }
        try ms.add(a, path, m.access, existsDir(path), "node mount");
    }
    for (in.writable_dirs) |d| if (d.len > 0) try ms.add(a, try clean(a, d), .rw, true, "kephal runtime");
    for (in.read_dirs) |raw| {
        const d = std.mem.trim(u8, raw, " \t\r\n");
        if (d.len > 0) try ms.add(a, try clean(a, d), .ro, existsDir(d), "kephal runtime");
    }
    if (in.ssh_auth_sock.len > 0) try ms.add(a, try clean(a, in.ssh_auth_sock), .rw, false, "ssh-agent socket");
    for (in.extra_binds) |b| {
        var path = std.mem.trim(u8, b.path, " \t\r\n");
        if (std.mem.startsWith(u8, path, "~/")) path = try std.fs.path.join(a, &.{ home, path[2..] });
        if (path.len == 0 or !std.fs.path.isAbsolute(path)) continue;
        try ms.add(a, try clean(a, path), b.access, existsDir(path), "settings");
    }

    // Deny entries that do not exist cannot be masked (bind sources must
    // exist): drop them so every backend sees the same list, and note it.
    var notes: std.ArrayList([]const u8) = .empty;
    var kept: std.ArrayList(Mount) = .empty;
    for (ms.sorted()) |m| {
        if (m.access == .deny and !exists(m.path)) {
            try notes.append(a, try cat(a, "deny path does not exist yet, not masked: ", m.path));
            continue;
        }
        try kept.append(a, m);
    }
    if (std.mem.eql(u8, backend, "landlock")) {
        for (kept.items) |m| if (m.access == .deny)
            try notes.append(a, try cat(a, "Landlock cannot hide a path inside an allowed tree: ", m.path));
    }
    p.mounts = kept.items;
    p.notes = notes.items;
    return p;
}

const MountSet = struct {
    items: std.ArrayList(Mount) = .empty,

    fn add(s: *MountSet, a: Allocator, path: []const u8, access: Access, dir: bool, why: []const u8) !void {
        if (path.len == 0 or std.mem.eql(u8, path, "/")) return;
        for (s.items.items) |*m| if (std.mem.eql(u8, m.path, path)) {
            // Deny always wins; otherwise the later, more specific source wins,
            // except a writable bind is never downgraded by an incidental ro one.
            if (m.access == .deny) return;
            if (access == .deny) {
                m.* = .{ .path = path, .access = access, .dir = dir, .why = why };
                return;
            }
            const incidental = !std.mem.eql(u8, why, "node mount") and !std.mem.eql(u8, why, "project");
            if (m.access == .rw and access == .ro and incidental) return;
            m.* = .{ .path = path, .access = access, .dir = dir or m.dir, .why = why };
            return;
        };
        try s.items.append(a, .{ .path = path, .access = access, .dir = dir, .why = why });
    }

    /// Parent before child (stable), as every mount-based backend requires.
    fn sorted(s: *MountSet) []Mount {
        std.mem.sort(Mount, s.items.items, {}, struct {
            fn lt(_: void, x: Mount, y: Mount) bool {
                return depth(x.path) < depth(y.path);
            }
        }.lt);
        return s.items.items;
    }
};

fn depth(p: []const u8) usize {
    return std.mem.count(u8, p, "/");
}

/// `p` equals `root` or lies inside it. An empty root contains nothing.
pub fn within(p: []const u8, root: []const u8) bool {
    if (root.len == 0) return false;
    const r = std.mem.trimEnd(u8, root, "/");
    if (r.len == 0) return std.mem.startsWith(u8, p, "/");
    return std.mem.eql(u8, p, r) or (std.mem.startsWith(u8, p, r) and p.len > r.len and p[r.len] == '/');
}

fn clean(a: Allocator, p: []const u8) ![]const u8 {
    if (p.len == 0) return "";
    return std.fs.path.resolvePosix(a, &.{p});
}

fn cat(a: Allocator, x: []const u8, y: []const u8) ![]const u8 {
    return std.mem.concat(a, u8, &.{ x, y });
}

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn existsDir(path: []const u8) bool {
    if (path.len == 0) return false;
    const st = std.Io.Dir.cwd().statFile(io(), path, .{}) catch return false;
    return st.kind == .directory;
}

fn exists(path: []const u8) bool {
    std.Io.Dir.cwd().access(io(), path, .{}) catch return false;
    return true;
}

/// The hidden CLI mode of the Landlock helper (Go LandlockHelperMode).
pub const landlock_helper_mode = "sandbox-landlock";

/// Files an agent CLI rewrites in place when it refreshes tokens (Go credentialNames).
const credential_names = [_][]const u8{ ".credentials.json", "auth.json", "mcp-auth.json", "oauth_creds.json", "credentials.json" };

fn isCredentialName(name: []const u8) bool {
    for (credential_names) |c| if (std.mem.eql(u8, c, name)) return true;
    return false;
}

/// Go linkTargets: the resolved targets of symlinks inside dir (at most maxDepth
/// levels deep) that point outside dir.
fn linkTargets(a: Allocator, dir: []const u8, max_depth: usize) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    try walkLinks(a, dir, dir, 0, max_depth, &out);
    return out.items;
}

fn walkLinks(a: Allocator, root: []const u8, dir: []const u8, level: usize, max_depth: usize, out: *std.ArrayList([]const u8)) !void {
    var d = std.Io.Dir.cwd().openDir(io(), dir, .{ .iterate = true }) catch return;
    defer d.close(io());
    var it = d.iterate();
    while (it.next(io()) catch null) |ent| {
        const path = try std.fs.path.join(a, &.{ dir, ent.name });
        switch (ent.kind) {
            .directory => if (level + 1 < max_depth) try walkLinks(a, root, path, level + 1, max_depth, out),
            .sym_link => {
                const t = std.Io.Dir.cwd().realPathFileAlloc(io(), path, a) catch continue;
                if (within(t, root)) continue;
                for (out.items) |x| {
                    if (std.mem.eql(u8, x, t)) break;
                } else try out.append(a, t);
            },
            else => {},
        }
    }
}

/// Directories that must be visible for `exe` to run when it lives under
/// $HOME: the symlink's directory and the resolved install root (the npm
/// package dir for node_modules scripts, else the binary's directory).
fn toolRoots(a: Allocator, raw: []const u8, home: []const u8) ![]const []const u8 {
    const exe = std.mem.trim(u8, raw, " \t\r\n");
    if (exe.len == 0 or !std.fs.path.isAbsolute(exe)) return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    const exe_dir = std.fs.path.dirname(exe) orelse return &.{};
    if (within(exe, home)) try out.append(a, exe_dir);
    const real = std.Io.Dir.cwd().realPathFileAlloc(io(), exe, a) catch return out.items;
    if (!within(real, home)) return out.items;
    var root: []const u8 = std.fs.path.dirname(real) orelse return out.items;
    const marker = "/node_modules/";
    if (std.mem.lastIndexOf(u8, real, marker)) |i| {
        const rest = real[i + marker.len ..];
        var it = std.mem.splitScalar(u8, rest, '/');
        const first = it.next() orelse "";
        const base = real[0 .. i + marker.len - 1];
        root = if (std.mem.startsWith(u8, first, "@")) blk: {
            const second = it.next() orelse "";
            break :blk try std.fs.path.join(a, &.{ base, first, second });
        } else try std.fs.path.join(a, &.{ base, first });
    }
    if (!std.mem.eql(u8, root, exe_dir)) try out.append(a, root);
    return out.items;
}

/// The shared .git directory of a linked worktree (the "gitdir:" file points
/// into <repo>/.git/worktrees/<name>), else null.
fn gitCommonDir(a: Allocator, proj: []const u8) !?[]const u8 {
    const dot_git = try std.fs.path.join(a, &.{ proj, ".git" });
    const body = std.Io.Dir.cwd().readFileAlloc(io(), dot_git, a, .limited(4096)) catch return null;
    const line = std.mem.trim(u8, body, " \t\r\n");
    if (!std.mem.startsWith(u8, line, "gitdir:")) return null;
    var gd = std.mem.trim(u8, line["gitdir:".len..], " \t\r\n");
    if (!std.fs.path.isAbsolute(gd)) gd = try std.fs.path.join(a, &.{ proj, gd });
    gd = try clean(a, gd);
    const common = try std.fs.path.join(a, &.{ gd, "commondir" });
    if (std.Io.Dir.cwd().readFileAlloc(io(), common, a, .limited(4096))) |c| {
        var cd = std.mem.trim(u8, c, " \t\r\n");
        if (!std.fs.path.isAbsolute(cd)) cd = try std.fs.path.join(a, &.{ gd, cd });
        return try clean(a, cd);
    } else |_| {}
    return gd;
}

/// Host GPU device nodes worth passing through.
fn gpuDevices(a: Allocator) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    if (existsDir("/dev/dri")) try out.append(a, "/dev/dri");
    var dev = std.Io.Dir.cwd().openDir(io(), "/dev", .{ .iterate = true }) catch return out.items;
    defer dev.close(io());
    var it = dev.iterate();
    while (it.next(io()) catch null) |ent| {
        if (std.mem.startsWith(u8, ent.name, "nvidia")) try out.append(a, try cat(a, "/dev/", ent.name));
    }
    return out.items;
}

/// Quote a path for a space-separated systemd path property.
fn unitQuote(a: Allocator, p: []const u8) ![]const u8 {
    if (std.mem.indexOfAny(u8, p, " \t\"\\") == null) return p;
    return std.fmt.allocPrint(a, "{f}", .{std.json.fmt(p, .{})});
}

// ── DAG node sandboxes ─────────────────────────────────────────────────

/// A node's physical isolation (Go NodeSandbox), parsed from sandbox_cfg.
pub const NodeSandbox = struct {
    mode: []const u8 = "",
    image: []const u8 = "",
    gpu: bool = false,
    mounts: []const NodeMount = &.{},

    pub const NodeMount = struct { path: []const u8 = "", access: []const u8 = "" };

    /// Go ResolvedNode.IsReadOnly: modes "readonly" and "blackboard".
    pub fn isReadOnly(s: NodeSandbox) bool {
        const m = std.mem.trim(u8, s.mode, " \t\r\n");
        return std.ascii.eqlIgnoreCase(m, "readonly") or std.ascii.eqlIgnoreCase(m, "blackboard");
    }

    /// Go DegradesOnHost: "container" mode or any "deny" mount.
    pub fn degradesOnHost(s: NodeSandbox) bool {
        if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, s.mode, " \t\r\n"), "container")) return true;
        for (s.mounts) |m| if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, m.access, " \t\r\n"), "deny")) return true;
        return false;
    }
};

/// The node sandbox of a DAG node (Go ResolveWorkflow): sandbox_cfg when set
/// (the engine copies a plugin's sandbox there), else read-only "." like Go.
pub fn nodeSandbox(a: Allocator, cfg: ?std.json.Value) NodeSandbox {
    const fallback: NodeSandbox = .{ .mode = "readonly", .mounts = &.{.{ .path = ".", .access = "ro" }} };
    const v = cfg orelse return fallback;
    if (v != .object) return fallback;
    const s = std.json.parseFromValueLeaky(NodeSandbox, a, v, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return fallback;
    if (std.mem.trim(u8, s.mode, " \t\r\n").len == 0 and s.mounts.len == 0) return fallback;
    return s;
}

/// Go NormalizeMountPath: a workspace-relative mount path in slash form, "." for the root.
pub fn normalizeMountPath(a: Allocator, raw: []const u8) ![]const u8 {
    var p = std.mem.trim(u8, raw, " \t\r\n");
    if (p.len == 0) return ".";
    const slashed = try a.dupe(u8, p);
    std.mem.replaceScalar(u8, slashed, '\\', '/');
    p = slashed;
    while (std.mem.startsWith(u8, p, "./")) p = p[2..];
    if (p.len == 0) return ".";
    const absolute = p[0] == '/';
    var r = try std.fs.path.resolvePosix(a, &.{p});
    if (std.mem.eql(u8, r, "/")) return ".";
    if (!absolute) {
        // resolvePosix keeps relative paths relative; strip a leading "/" anyway.
        while (std.mem.startsWith(u8, r, "/")) r = r[1..];
        return if (r.len == 0) "." else r;
    }
    while (std.mem.startsWith(u8, r, "/")) r = r[1..];
    return if (r.len == 0) "." else r;
}

/// Map a node's sandbox onto the launch input (Go applyNodeSandbox): readonly
/// and blackboard modes keep the project read-only; rw mounts listed under the
/// project make only those writable; deny mounts hide paths; gpu and image pass through.
pub fn applyNodeSandbox(a: Allocator, in: *Input, n: NodeSandbox) !void {
    const ro_mode = n.isReadOnly();
    if (ro_mode) in.project_access = .ro;
    var narrow_rw = false;
    var mounts: std.ArrayList(Bind) = .empty;
    try mounts.appendSlice(a, in.node_mounts);
    for (n.mounts) |m| {
        const rel = try normalizeMountPath(a, m.path);
        var acc = parseAccess(m.access);
        if (std.mem.eql(u8, rel, ".")) {
            if (acc == .ro) {
                in.project_access = .ro;
            } else if (acc == .rw and !ro_mode) {
                in.project_access = .rw;
            }
            continue;
        }
        if (acc == .rw) {
            if (ro_mode) acc = .ro else narrow_rw = true;
        }
        try mounts.append(a, .{ .path = rel, .access = acc });
    }
    if (narrow_rw and !projectRW(a, n)) in.project_access = .ro;
    in.node_mounts = mounts.items;
    if (n.gpu) in.gpu = true;
    const img = std.mem.trim(u8, n.image, " \t\r\n");
    if (img.len > 0) in.image = img;
}

fn projectRW(a: Allocator, n: NodeSandbox) bool {
    for (n.mounts) |m| {
        const rel = normalizeMountPath(a, m.path) catch continue;
        if (std.mem.eql(u8, rel, ".") and parseAccess(m.access) == .rw) return true;
    }
    return false;
}

// ── settings and launch decisions ──────────────────────────────────────

/// The Settings > Sandbox config (normalized JSON from sandbox.zig).
pub const Config = struct {
    backend: []const u8 = "none",
    network: bool = true,
    ssh_agent: bool = false,
    gpu: bool = false,
    container_image: []const u8 = "",
    extra_binds: []const struct { path: []const u8 = "", access: []const u8 = "ro" } = &.{},
    /// The whole config object, for backend path overrides.
    raw: ?std.json.Value = null,

    /// Parse the "sandbox" object of the daemon settings JSON.
    pub fn fromSettings(a: Allocator, settings_json: []const u8) !Config {
        const norm = try sandbox.extractSandboxConfigJsonAlloc(a, settings_json);
        const v = try std.json.parseFromSliceLeaky(std.json.Value, a, norm, .{ .allocate = .alloc_always });
        var c = std.json.parseFromValueLeaky(Config, a, v, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch Config{};
        c.raw = v;
        return c;
    }

    /// The project override whose path contains `dir` (longest match).
    pub fn override(c: Config, dir: []const u8) ?struct { backend: []const u8, project_read: bool } {
        const raw = c.raw orelse return null;
        if (raw != .object) return null;
        const projects = raw.object.get("projects") orelse return null;
        if (projects != .object or dir.len == 0) return null;
        var best: ?[]const u8 = null;
        var best_v: ?std.json.Value = null;
        var it = projects.object.iterator();
        while (it.next()) |kv| {
            const k = std.mem.trimEnd(u8, kv.key_ptr.*, "/");
            if (!within(dir, k)) continue;
            if (best == null or k.len > best.?.len) {
                best = k;
                best_v = kv.value_ptr.*;
            }
        }
        const ov = best_v orelse return null;
        if (ov != .object) return null;
        const b = if (ov.object.get("backend")) |bv| (if (bv == .string) bv.string else "inherit") else "inherit";
        const pr = if (ov.object.get("project_read")) |pv| (pv == .bool and pv.bool) else false;
        return .{ .backend = b, .project_read = pr };
    }

    /// Go EffectiveBackend: the project override wins over the global backend.
    pub fn effectiveBackend(c: Config, dir: []const u8) []const u8 {
        if (c.override(dir)) |ov| if (!std.mem.eql(u8, ov.backend, "inherit")) return sandbox.normalizeBackend(ov.backend);
        return sandbox.normalizeBackend(c.backend);
    }
};

/// The repository top-level containing dir, never widened to $HOME (Go sandboxProjectRoot).
pub fn projectRoot(a: Allocator, dir_raw: []const u8, home: []const u8) ![]const u8 {
    const dir = try clean(a, std.mem.trim(u8, dir_raw, " \t\r\n"));
    if (dir.len == 0 or std.mem.eql(u8, dir, ".")) return "";
    const h = try clean(a, home);
    var cur = dir;
    while (true) {
        if (h.len > 0 and std.mem.eql(u8, cur, h)) return dir;
        const git = try std.fs.path.join(a, &.{ cur, ".git" });
        if (exists(git)) return cur;
        const parent = std.fs.path.dirname(cur) orelse return dir;
        if (std.mem.eql(u8, parent, cur)) return dir;
        cur = parent;
    }
}

/// How one launch is isolated (Go sandboxDecision). `policy` null: host.
pub const Decision = struct {
    backend: []const u8,
    policy: ?Policy = null,
    /// The node asks for isolation that is not enforced.
    degraded: bool = false,
    warning: []const u8 = "",
};

/// One process launch (Go sandboxLaunch, purpose dag-shell).
pub const Launch = struct {
    cwd: []const u8,
    /// The program that runs inside (the shell).
    executable: []const u8,
    run_dir: []const u8 = "",
    data_dir: []const u8 = "",
    node: ?NodeSandbox = null,
    /// The Kephal binary, kept runnable for "kephal flow" inside nodes. The
    /// Landlock backend runs its "sandbox-landlock" helper.
    kephal_exe: []const u8 = "",
    /// More programs that must stay runnable (Go ExtraExes).
    extra_exes: []const []const u8 = &.{},
    /// Runtime profile dirs (Go ProfileEnv / ProfileDirs), see Input.profile_dirs.
    profile_dirs: []const []const u8 = &.{},
    /// Force the project read-only (Go sandboxLaunch.ReadOnly: read-only subagents).
    read_only: bool = false,
};

/// The Kephal binary that runs the Landlock helper: kephal_exe when set, else
/// this process (the daemon is the kephal binary).
fn landlockHelperAlloc(a: Allocator, kephal_exe: []const u8) ?[]const u8 {
    const k = std.mem.trim(u8, kephal_exe, " \t\r\n");
    if (k.len > 0) return k;
    return std.process.executablePathAlloc(io(), a) catch null;
}

fn failed(backend: []const u8, msg: []const u8) Policy {
    return .{ .backend = backend, .err = msg };
}

/// Decide whether and how a launch is sandboxed (Go resolveSandbox). It never
/// fails open: an unusable backend gives a Policy with `err`, so the launch
/// fails with a clear message instead of running on the host.
pub fn resolve(a: Allocator, cfg: Config, env: *const discover.Env, l: Launch) !Decision {
    const home = env.get("HOME") orelse "";
    const project = try projectRoot(a, l.cwd, home);
    const backend = cfg.effectiveBackend(project);
    var d: Decision = .{ .backend = backend };
    const degrades = if (l.node) |n| n.degradesOnHost() else false;
    if (std.mem.eql(u8, backend, "none")) {
        if (degrades) {
            d.degraded = true;
            d.warning = "container/deny isolation degraded: executed on host (no sandbox backend selected)";
        }
        return d;
    }
    var implemented = false;
    for (sandbox.osMetas(builtin.os.tag)) |m| if (std.mem.eql(u8, m.id, backend)) {
        implemented = m.implemented;
    };
    if (!implemented) {
        d.policy = failed(backend, try std.fmt.allocPrint(a, "backend is not supported on {s} yet", .{@tagName(builtin.os.tag)}));
        return d;
    }
    const dirs = discover.searchDirsAlloc(a, env) catch &.{};
    // Go runs Landlock through the hidden "kephal sandbox-landlock" helper of the
    // Kephal binary itself.
    const path = (if (std.mem.eql(u8, backend, "landlock")) landlockHelperAlloc(a, l.kephal_exe) else sandbox.resolveBackendPathAlloc(a, backend, cfg.raw, env, dirs) catch null) orelse {
        d.policy = failed(backend, "backend executable not found; install it or pick another backend in Settings > Sandbox");
        return d;
    };
    var in: Input = .{
        .backend = backend,
        .backend_path = path,
        .project = project,
        .cwd = l.cwd,
        .home = home,
        .data_dir = l.data_dir,
        .network = cfg.network,
        .gpu = cfg.gpu,
        .image = cfg.container_image,
        .uid = currentUid(),
        .gid = currentGid(),
    };
    if (env.get("PATH")) |p| {
        var list: std.ArrayList([]const u8) = .empty;
        var it = std.mem.splitScalar(u8, p, ':');
        while (it.next()) |x| if (x.len > 0) try list.append(a, x);
        in.path_dirs = list.items;
    }
    var binds: std.ArrayList(Bind) = .empty;
    for (cfg.extra_binds) |b| try binds.append(a, .{ .path = b.path, .access = parseAccess(b.access) });
    in.extra_binds = binds.items;
    in.project_access = .rw;
    if (cfg.override(project)) |ov| if (ov.project_read) {
        in.project_access = .ro;
    };
    if (l.read_only) in.project_access = .ro;
    in.profile_dirs = l.profile_dirs;
    var exes: std.ArrayList([]const u8) = .empty;
    var exe_list: std.ArrayList([]const u8) = .empty;
    try exe_list.appendSlice(a, &.{ l.executable, l.kephal_exe });
    try exe_list.appendSlice(a, l.extra_exes);
    for (exe_list.items) |exe_raw| {
        const exe = std.mem.trim(u8, exe_raw, " \t\r\n");
        if (exe.len == 0) continue;
        if (std.fs.path.isAbsolute(exe)) {
            try exes.append(a, exe);
        } else if (discover.resolveInDirsAlloc(a, exe, dirs, null) catch null) |found| {
            try exes.append(a, found);
        }
    }
    in.executables = exes.items;
    var writable: std.ArrayList([]const u8) = .empty;
    if (l.data_dir.len > 0 and shared.transport_unix.is_supported) {
        const sd = try shared.transport_unix.socketDir(a, shared.transport_unix.currentUid());
        if (existsDir(sd)) try writable.append(a, sd);
    }
    if (l.run_dir.len > 0) try writable.append(a, l.run_dir);
    in.writable_dirs = writable.items;
    if (cfg.ssh_agent) if (env.get("SSH_AUTH_SOCK")) |s| {
        in.ssh_auth_sock = s;
    };
    if (l.node) |n| try applyNodeSandbox(a, &in, n);
    const pol = buildPolicy(a, in) catch |e| {
        d.policy = failed(backend, try std.fmt.allocPrint(a, "cannot build the sandbox policy: {s}", .{@errorName(e)}));
        return d;
    };
    d.policy = pol;
    if (degrades and pol != null and !pol.?.denyEnforced()) {
        d.degraded = true;
        d.warning = try std.fmt.allocPrint(a, "deny mounts are not enforceable with {s}; other restrictions apply", .{sandbox.backendLabel(backend)});
    }
    return d;
}

/// The isolation state of a DAG run (Go dagIsolation): "standard",
/// "sandboxed:<backend>" or "degraded" (a node declares container or deny
/// isolation that the selected backend does not enforce).
pub fn isolation(a: Allocator, cfg: Config, cwd: []const u8, home: []const u8, nodes: []const NodeSandbox) !struct { state: []const u8, warnings: []const []const u8 } {
    const backend = cfg.effectiveBackend(try projectRoot(a, cwd, home));
    var warnings: std.ArrayList([]const u8) = .empty;
    for (nodes, 0..) |n, i| {
        if (!n.degradesOnHost()) continue;
        if (std.mem.eql(u8, backend, "none")) {
            try warnings.append(a, try std.fmt.allocPrint(a, "node #{d}: container/deny isolation degraded: executed on host (no sandbox backend selected)", .{i + 1}));
        } else if (std.mem.eql(u8, backend, "landlock")) {
            for (n.mounts) |m| if (parseAccess(m.access) == .deny) {
                try warnings.append(a, try std.fmt.allocPrint(a, "node #{d}: deny mount {s} not enforceable with Landlock", .{ i + 1, m.path }));
                break;
            };
        }
    }
    if (warnings.items.len > 0) return .{ .state = "degraded", .warnings = warnings.items };
    if (!std.mem.eql(u8, backend, "none")) return .{ .state = try cat(a, "sandboxed:", backend), .warnings = &.{} };
    return .{ .state = "standard", .warnings = &.{} };
}

/// Wrap `argv` for `p` (Go Policy.Wrap): set the sandbox variables in `env`
/// and return the backend argv with the target program after it.
pub fn wrap(a: Allocator, p: Policy, argv: []const []const u8, env: *std.process.Environ.Map) ![]const []const u8 {
    const overrides = try p.envOverrides(a, env.get("PATH") orelse "");
    for (overrides) |kv| try env.put(kv[0], kv[1]);
    var names: std.ArrayList([]const u8) = .empty;
    var it = env.iterator();
    while (it.next()) |kv| try names.append(a, kv.key_ptr.*);
    const pre = try p.prefix(a, names.items);
    return std.mem.concat(a, []const u8, &.{ pre, argv });
}

fn currentUid() u32 {
    return shared.transport_unix.currentUid();
}

fn currentGid() u32 {
    if (!shared.transport_unix.is_supported) return 0;
    return if (builtin.os.tag == .linux) std.os.linux.getgid() else std.c.getgid();
}

// ── tests ──────────────────────────────────────────────────────────────

fn hasSeq(argv: []const []const u8, seq: []const []const u8) bool {
    if (seq.len > argv.len) return false;
    var i: usize = 0;
    while (i + seq.len <= argv.len) : (i += 1) {
        var ok = true;
        for (seq, 0..) |s, k| if (!std.mem.eql(u8, argv[i + k], s)) {
            ok = false;
            break;
        };
        if (ok) return true;
    }
    return false;
}

test "launch: node sandbox maps onto the policy like Go applyNodeSandbox" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // No sandbox_cfg: read-only project (Go ResolveWorkflow default).
    const def = nodeSandbox(a, null);
    try std.testing.expect(def.isReadOnly());
    try std.testing.expect(!def.degradesOnHost());
    var in: Input = .{ .backend = "bwrap", .backend_path = "/usr/bin/bwrap", .project = "/p", .home = "/home/u" };
    try applyNodeSandbox(a, &in, def);
    try std.testing.expectEqual(Access.ro, in.project_access);
    // "." rw keeps the project writable; deny hides a path; narrow rw alone narrows.
    const cfg = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"mode":"host","mounts":[{"path":".","access":"rw"},{"path":"./secrets/","access":"deny"}]}
    , .{});
    const host = nodeSandbox(a, cfg);
    try std.testing.expect(host.degradesOnHost());
    in = .{ .backend = "bwrap", .backend_path = "/usr/bin/bwrap", .project = "/p", .home = "/home/u" };
    try applyNodeSandbox(a, &in, host);
    try std.testing.expectEqual(Access.rw, in.project_access);
    try std.testing.expectEqual(@as(usize, 1), in.node_mounts.len);
    try std.testing.expectEqualStrings("secrets", in.node_mounts[0].path);
    try std.testing.expectEqual(Access.deny, in.node_mounts[0].access);
    const narrow = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"mode":"worktree","mounts":[{"path":"src","access":"rw"},{"path":"tests","access":"ro"}]}
    , .{});
    in = .{ .backend = "bwrap", .backend_path = "/usr/bin/bwrap", .project = "/p", .home = "/home/u" };
    try applyNodeSandbox(a, &in, nodeSandbox(a, narrow));
    try std.testing.expectEqual(Access.ro, in.project_access);
    try std.testing.expectEqualStrings(".", try normalizeMountPath(a, "./"));
    try std.testing.expectEqualStrings("a/b", try normalizeMountPath(a, "a\\b/"));
}

test "launch: bwrap, systemd-run, nsjail and container argv follow Go argv.go" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io(), ".", a);
    try tmp.dir.createDirPath(io(), "proj/secrets");
    try tmp.dir.createDirPath(io(), "runtime-cli");
    const packages = try std.fs.path.join(a, &.{ root, "runtime-cli" });
    const proj = try std.fs.path.join(a, &.{ root, "proj" });
    const run_dir = try std.fs.path.join(a, &.{ root, "run" });
    var in: Input = .{
        .backend = "bwrap",
        .backend_path = "/usr/bin/bwrap",
        .project = proj,
        .cwd = proj,
        .data_dir = root,
        .home = "/home/u",
        .network = false,
        .writable_dirs = &.{run_dir},
    };
    const cfg = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"mode":"readonly","mounts":[{"path":"secrets","access":"deny"},{"path":"missing","access":"deny"}]}
    , .{});
    try applyNodeSandbox(a, &in, nodeSandbox(a, cfg));
    const p = (try buildPolicy(a, in)).?;
    try std.testing.expect(p.denyEnforced());
    // A deny path that does not exist is dropped with a note.
    try std.testing.expectEqual(@as(usize, 1), p.notes.len);
    const bw = try p.prefix(a, &.{});
    try std.testing.expectEqualStrings("/usr/bin/bwrap", bw[0]);
    try std.testing.expect(hasSeq(bw, &.{"--unshare-net"}));
    try std.testing.expect(hasSeq(bw, &.{ "--tmpfs", "/home/u" }));
    try std.testing.expect(hasSeq(bw, &.{ "--ro-bind-try", proj, proj }));
    try std.testing.expect(hasSeq(bw, &.{ "--ro-bind-try", packages, packages }));
    try std.testing.expect(hasSeq(bw, &.{ "--bind-try", run_dir, run_dir }));
    const secrets = try std.fs.path.join(a, &.{ proj, "secrets" });
    try std.testing.expect(hasSeq(bw, &.{ "--perms", "0000", "--tmpfs", secrets, "--remount-ro", secrets }));
    try std.testing.expect(hasSeq(bw, &.{ "--chdir", proj, "--" }));

    var sd = p;
    sd.backend = "systemd-run";
    const sr = try sd.prefix(a, &.{"FOO"});
    try std.testing.expect(hasSeq(sr, &.{ "-p", "PrivateNetwork=yes" }));
    try std.testing.expect(hasSeq(sr, &.{ "-p", try cat(a, "BindReadOnlyPaths=-", try unitQuote(a, proj)) }));
    try std.testing.expect(hasSeq(sr, &.{ "-p", try cat(a, "InaccessiblePaths=-", try unitQuote(a, secrets)) }));
    try std.testing.expect(hasSeq(sr, &.{ "-E", "FOO", "--" }));

    var ns = p;
    ns.backend = "nsjail";
    const nj = try ns.prefix(a, &.{});
    try std.testing.expect(hasSeq(nj, &.{ "--bindmount_ro", proj }));
    try std.testing.expect(!hasSeq(nj, &.{"--disable_clone_newnet"}));

    in.backend = "podman";
    in.backend_path = "/usr/bin/podman";
    const pp = (try buildPolicy(a, in)).?;
    try std.testing.expectEqualStrings(default_image, pp.image);
    const pm = try pp.prefix(a, &.{ "PATH", "HOSTNAME", "KEPHAL_DAG_RUN_ID" });
    try std.testing.expect(hasSeq(pm, &.{ "--network=none", "--userns=keep-id" }));
    try std.testing.expect(hasSeq(pm, &.{ "-v", try std.fmt.allocPrint(a, "{s}:{s}:ro", .{ proj, proj }) }));
    try std.testing.expect(hasSeq(pm, &.{ "-e", "KEPHAL_DAG_RUN_ID", "-e", "PATH", default_image }));
    try std.testing.expect(!hasSeq(pm, &.{ "-e", "HOSTNAME" }));
    const ov = try pp.envOverrides(a, "/x/bin");
    try std.testing.expectEqualStrings("KEPHAL_SANDBOX", ov[0][0]);
    try std.testing.expectEqualStrings("podman", ov[0][1]);
}

test "launch: an unusable backend fails closed with a clear message" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = discover.Env.initEmpty(a);
    env.path_only = true;
    try env.map.put("HOME", "/home/u");
    const node = nodeSandbox(a, try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"mode":"container","mounts":[{"path":".","access":"rw"}]}
    , .{}));
    // Backend none: the host runs it, and a container node is degraded.
    const none = try resolve(a, .{}, &env, .{ .cwd = "/nonexistent/p", .executable = "/bin/sh", .node = node });
    try std.testing.expect(none.policy == null);
    try std.testing.expect(none.degraded);
    // A backend that is not installed (or unsupported on Windows): launches fail closed, never on the host.
    const missing_backend = switch (builtin.os.tag) {
        .macos => "docker",
        else => "bwrap",
    };
    const missing = try resolve(a, .{ .backend = missing_backend }, &env, .{ .cwd = "/nonexistent/p", .executable = "/bin/sh" });
    if (builtin.os.tag == .windows) {
        try std.testing.expect(std.mem.indexOf(u8, missing.policy.?.err, "not supported") != null);
    } else {
        try std.testing.expect(std.mem.indexOf(u8, missing.policy.?.err, "not found") != null);
    }
    try std.testing.expectError(error.SandboxUnavailable, missing.policy.?.prefix(a, &.{}));
    if (builtin.os.tag == .linux) {
        // Landlock runs through the "sandbox-landlock" helper of the Kephal binary.
        const ll = try resolve(a, .{ .backend = "landlock" }, &env, .{ .cwd = "/nonexistent/p", .executable = "/bin/sh", .kephal_exe = "/opt/kephal" });
        try std.testing.expectEqualStrings("", ll.policy.?.err);
        const lp = try ll.policy.?.prefix(a, &.{});
        try std.testing.expectEqualStrings("/opt/kephal", lp[0]);
        try std.testing.expectEqualStrings("sandbox-landlock", lp[1]);
        try std.testing.expectEqualStrings("--", lp[lp.len - 1]);
    }
    // Isolation state for --require-isolation.
    const iso = try isolation(a, .{}, "/nonexistent/p", "/home/u", &.{node});
    try std.testing.expectEqualStrings("degraded", iso.state);
    const plain = try isolation(a, .{}, "/nonexistent/p", "/home/u", &.{nodeSandbox(a, null)});
    try std.testing.expectEqualStrings("standard", plain.state);
}

test "launch: project overrides pick the backend by the longest matching path" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c = try Config.fromSettings(a,
        \\{"sandbox":{"backend":"bwrap","projects":{"/w":{"backend":"podman"},"/w/inner":{"backend":"inherit","project_read":true}}}}
    );
    try std.testing.expectEqualStrings("bwrap", c.effectiveBackend("/other"));
    try std.testing.expectEqualStrings("podman", c.effectiveBackend("/w/x"));
    try std.testing.expectEqualStrings("bwrap", c.effectiveBackend("/w/inner/y"));
    try std.testing.expect(c.override("/w/inner").?.project_read);
}
