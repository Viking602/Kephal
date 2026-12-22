//! Only file-based login is shared with the host. Threads, rollouts and
//! resumable SQLite state belong to the Kephal data directory.
//!
//! OpenAI OAuth uses single-use rotating refresh tokens: if an isolated Codex
//! profile and the host store diverge, reusing a retired refresh token revokes
//! the entire session family. We therefore treat the host `auth.json` as the
//! single canonical store, keep POSIX profiles symlinked to it, use atomic
//! single-link copies (never hard links) on Windows where unprivileged symlinks
//! fail, and reconcile strictly fresher same-account refreshes back to host
//! before any other profile runs.
const std = @import("std");
const builtin = @import("builtin");
const shared = @import("shared");
const auth = @import("auth.zig");
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const Env = std.process.Environ.Map;

const is_windows = builtin.os.tag == .windows;
const sync_marker_name = ".kephal-auth-sync";
const max_auth_bytes: usize = 256 << 10;

pub const Profile = enum { home, ephemeral, cli, probe };

const all_profiles = [_]Profile{ .home, .ephemeral, .cli, .probe };

/// Serializes cross-profile auth reconciliation and atomic writes so concurrent
/// probe threads and turns never race on `auth.json` (especially on Windows).
var sync_mu: std.Io.Mutex = .init;
var temp_seq: std.atomic.Value(u64) = .init(1);

pub fn pathAlloc(a: Allocator, data_dir: []const u8, profile: Profile) ![]u8 {
    if (data_dir.len == 0 or std.mem.eql(u8, data_dir, ":memory:")) return error.MissingCodexDataDir;
    return std.fs.path.join(a, &.{ data_dir, "runtime-profiles", "codex", @tagName(profile) });
}

fn eqlPath(x: []const u8, y: []const u8) bool {
    const xt = std.mem.trimEnd(u8, x, "/\\");
    const yt = std.mem.trimEnd(u8, y, "/\\");
    return if (is_windows) std.ascii.eqlIgnoreCase(xt, yt) else std.mem.eql(u8, xt, yt);
}

const AuthMeta = struct {
    valid_json: bool = false,
    has_tokens: bool = false,
    has_access: bool = false,
    has_refresh: bool = false,
    has_api_key: bool = false,
    auth_mode: []u8 = &.{},
    account_id: []u8 = &.{},
    last_refresh_sec: i64 = 0,
    last_refresh_us: i64 = 0,
    issued_sec: i64 = 0,
    access_exp: i64 = 0,
    hash: u64 = 0,

    fn deinit(self: *AuthMeta, a: Allocator) void {
        if (self.auth_mode.len > 0) a.free(self.auth_mode);
        if (self.account_id.len > 0) a.free(self.account_id);
        self.* = .{};
    }

    fn isLoggedIn(self: *const AuthMeta) bool {
        return self.has_tokens or self.has_api_key;
    }

    fn sameAccount(self: *const AuthMeta, other: *const AuthMeta) bool {
        if (!self.valid_json or !other.valid_json) return false;
        if (!std.ascii.eqlIgnoreCase(self.auth_mode, other.auth_mode)) return false;
        // An opaque token and a later refresh time cannot establish that
        // a profile belongs to the current host account.
        return self.account_id.len != 0 and std.ascii.eqlIgnoreCase(self.account_id, other.account_id);
    }

    /// True when `self` carries a strictly fresher OAuth token set than `other`
    /// for the same account (so promoting `self` -> `other` preserves a recent
    /// rotating refresh token without ever regressing to a stale credential).
    fn isStrictlyFresherOAuthThan(self: *const AuthMeta, other: *const AuthMeta) bool {
        if (!self.valid_json or !self.has_tokens or !self.has_access or !self.has_refresh) return false;
        if (!self.sameAccount(other)) return false;
        if (self.hash == other.hash) return false;
        if (self.issued_sec != other.issued_sec) return self.issued_sec > other.issued_sec;
        if (self.last_refresh_sec != other.last_refresh_sec) return self.last_refresh_sec > other.last_refresh_sec;
        if (self.last_refresh_us != other.last_refresh_us) return self.last_refresh_us > other.last_refresh_us;
        if (self.access_exp != other.access_exp) return self.access_exp > other.access_exp;
        return false;
    }
};

fn normalizeUnixSeconds(raw: i64) i64 {
    return if (raw >= 1_000_000_000_000) @divTrunc(raw, 1000) else raw;
}

const JwtTiming = struct {
    iat: i64 = 0,
    exp: i64 = 0,
    email: []u8 = &.{},

    fn deinit(self: *JwtTiming, a: Allocator) void {
        if (self.email.len > 0) a.free(self.email);
        self.* = .{};
    }
};

fn parseJwtTimingAlloc(a: Allocator, token: []const u8) JwtTiming {
    var out: JwtTiming = .{};
    const trimmed = std.mem.trim(u8, token, " \t\r\n");
    var parts = std.mem.splitScalar(u8, trimmed, '.');
    _ = parts.next() orelse return out;
    const payload_b64 = parts.next() orelse return out;
    if (payload_b64.len == 0) return out;
    const decoded_len = std.base64.url_safe_no_pad.Decoder.calcSizeForSlice(payload_b64) catch return out;
    const payload = a.alloc(u8, decoded_len) catch return out;
    defer a.free(payload);
    std.base64.url_safe_no_pad.Decoder.decode(payload, payload_b64) catch return out;

    const ProfileClaim = struct { email: ?[]const u8 = null };
    const Claims = struct {
        iat: ?i64 = null,
        exp: ?i64 = null,
        email: ?[]const u8 = null,
        @"https://api.openai.com/profile": ?ProfileClaim = null,
    };
    const parsed = std.json.parseFromSlice(Claims, a, payload, .{ .ignore_unknown_fields = true }) catch return out;
    defer parsed.deinit();

    out.iat = normalizeUnixSeconds(parsed.value.iat orelse 0);
    out.exp = normalizeUnixSeconds(parsed.value.exp orelse 0);
    const raw_email = blk: {
        if (parsed.value.email) |e| {
            const t = std.mem.trim(u8, e, " \t\r\n");
            if (t.len > 0) break :blk t;
        }
        if (parsed.value.@"https://api.openai.com/profile") |prof| {
            if (prof.email) |e| {
                const t = std.mem.trim(u8, e, " \t\r\n");
                if (t.len > 0) break :blk t;
            }
        }
        break :blk "";
    };
    if (raw_email.len > 0) {
        out.email = a.dupe(u8, raw_email[0..@min(raw_email.len, 200)]) catch &.{};
    }
    return out;
}

fn parseAuthMetaAlloc(a: Allocator, raw: []const u8) AuthMeta {
    var out: AuthMeta = .{ .hash = std.hash.Wyhash.hash(0, raw) };
    const Tokens = struct {
        id_token: ?[]const u8 = null,
        access_token: ?[]const u8 = null,
        refresh_token: ?[]const u8 = null,
        account_id: ?[]const u8 = null,
    };
    const Doc = struct {
        auth_mode: ?[]const u8 = null,
        OPENAI_API_KEY: ?[]const u8 = null,
        last_refresh: ?[]const u8 = null,
        tokens: ?Tokens = null,
    };
    const parsed = std.json.parseFromSlice(Doc, a, raw, .{ .ignore_unknown_fields = true }) catch return out;
    defer parsed.deinit();
    out.valid_json = true;

    if (parsed.value.last_refresh) |lr| {
        if (shared.time.parse(std.mem.trim(u8, lr, " \t\r\n"), .{ .allow_space = true, .allow_leap_second = true })) |ts| {
            out.last_refresh_sec = ts.seconds;
            out.last_refresh_us = ts.micros;
        }
    }

    if (parsed.value.OPENAI_API_KEY) |k| {
        if (std.mem.trim(u8, k, " \t\r\n").len > 0) out.has_api_key = true;
    }

    var id_jwt: JwtTiming = .{};
    defer id_jwt.deinit(a);
    var acc_jwt: JwtTiming = .{};
    defer acc_jwt.deinit(a);

    if (parsed.value.tokens) |tok| {
        const id_t = std.mem.trim(u8, tok.id_token orelse "", " \t\r\n");
        const acc_t = std.mem.trim(u8, tok.access_token orelse "", " \t\r\n");
        const ref_t = std.mem.trim(u8, tok.refresh_token orelse "", " \t\r\n");
        const aid = std.mem.trim(u8, tok.account_id orelse "", " \t\r\n");
        out.has_access = acc_t.len > 0;
        out.has_refresh = ref_t.len > 0;
        out.has_tokens = id_t.len > 0 or out.has_access or out.has_refresh;
        if (id_t.len > 0) id_jwt = parseJwtTimingAlloc(a, id_t);
        if (acc_t.len > 0) acc_jwt = parseJwtTimingAlloc(a, acc_t);
        if (aid.len > 0) {
            out.account_id = a.dupe(u8, aid) catch &.{};
        } else if (id_jwt.email.len > 0) {
            out.account_id = a.dupe(u8, id_jwt.email) catch &.{};
        } else if (acc_jwt.email.len > 0) {
            out.account_id = a.dupe(u8, acc_jwt.email) catch &.{};
        }
    }

    const mode_src = blk: {
        if (parsed.value.auth_mode) |m| {
            const t = std.mem.trim(u8, m, " \t\r\n");
            if (t.len > 0) break :blk t;
        }
        if (out.has_tokens) break :blk "chatgpt";
        if (out.has_api_key) break :blk "api_key";
        break :blk "";
    };
    if (mode_src.len > 0) {
        if (a.alloc(u8, mode_src.len)) |lower| {
            for (mode_src, lower) |ch, *dst| dst.* = std.ascii.toLower(ch);
            out.auth_mode = lower;
        } else |_| {}
    }
    out.access_exp = if (acc_jwt.exp > 0) acc_jwt.exp else id_jwt.exp;
    out.issued_sec = @max(out.last_refresh_sec, @max(acc_jwt.iat, id_jwt.iat));
    return out;
}

/// Atomically writes `data` into `dir/name` using a unique sibling temp file and
/// rename, ensuring `nlink == 1` (never hard-linked) and `0600` perms on POSIX.
fn atomicWriteFileInDir(io: std.Io, dir: Dir, name: []const u8, data: []const u8) !void {
    const seq = temp_seq.fetchAdd(1, .monotonic);
    const ts = std.Io.Clock.awake.now(io).nanoseconds;
    var tmp_buf: [64]u8 = undefined;
    const tmp_name = std.fmt.bufPrint(&tmp_buf, ".kephal-auth-{x}-{x}.tmp", .{ seq, @as(u64, @truncate(@as(u96, @bitCast(ts)))) }) catch ".kephal-auth.tmp";

    var f = try dir.createFile(io, tmp_name, .{
        .truncate = true,
        .permissions = if (is_windows) .default_file else .fromMode(0o600),
    });
    var keep_tmp = false;
    errdefer {
        if (!keep_tmp) dir.deleteFile(io, tmp_name) catch {};
    }
    {
        defer f.close(io);
        try f.writeStreamingAll(io, data);
    }
    // Detach any legacy hard link or read-only symlink before replacing.
    if (dir.statFile(io, name, .{ .follow_symlinks = false })) |st| {
        if (st.kind == .sym_link or st.nlink > 1) {
            dir.deleteFile(io, name) catch {};
        }
    } else |_| {}
    try dir.rename(tmp_name, dir, name, io);
    keep_tmp = true;
}

fn atomicWriteHostFile(io: std.Io, host_path: []const u8, data: []const u8) !void {
    const parent = std.fs.path.dirname(host_path) orelse return error.InvalidHostAuthPath;
    const base = std.fs.path.basename(host_path);
    var dir = try Dir.cwd().openDir(io, parent, .{});
    defer dir.close(io);
    try atomicWriteFileInDir(io, dir, base, data);
}

fn hasSyncMarker(io: std.Io, dir: Dir) bool {
    _ = dir.statFile(io, sync_marker_name, .{ .follow_symlinks = false }) catch return false;
    return true;
}

fn writeSyncMarker(io: std.Io, dir: Dir, hash: u64) void {
    var buf: [32]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "{x}\n", .{hash}) catch return;
    atomicWriteFileInDir(io, dir, sync_marker_name, line) catch {};
}

fn clearSyncMarker(io: std.Io, dir: Dir) void {
    dir.deleteFile(io, sync_marker_name) catch {};
}

fn readSymlinkTargetAlloc(a: Allocator, io: std.Io, dir: Dir, name: []const u8) ?[]u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = dir.readLink(io, name, &buf) catch return null;
    return a.dupe(u8, buf[0..n]) catch null;
}

/// Checks all existing Kephal Codex profiles for a strictly fresher same-account
/// OAuth token set than `host_path` (which happens when a profile refreshes a
/// rotating refresh token) and atomically promotes the freshest one back to
/// `host_path` before any other profile runs. Caller must hold `sync_mu`.
fn reconcileHostFromProfilesLocked(a: Allocator, io: std.Io, data_dir: []const u8, host_path: []const u8) void {
    const cwd = Dir.cwd();
    const host_real = cwd.realPathFileAlloc(io, host_path, a) catch return;
    defer a.free(host_real);
    const host_raw = cwd.readFileAlloc(io, host_real, a, .limited(max_auth_bytes)) catch return;
    defer a.free(host_raw);
    var host_meta = parseAuthMetaAlloc(a, host_raw);
    defer host_meta.deinit(a);
    if (!host_meta.valid_json or !host_meta.has_tokens) return;

    var best_raw: ?[]u8 = null;
    defer if (best_raw) |r| a.free(r);
    var best_meta = parseAuthMetaAlloc(a, host_raw);
    defer best_meta.deinit(a);

    for (all_profiles) |prof| {
        const pdir_path = pathAlloc(a, data_dir, prof) catch continue;
        defer a.free(pdir_path);
        var pdir = cwd.openDir(io, pdir_path, .{ .follow_symlinks = false }) catch continue;
        defer pdir.close(io);

        const st = pdir.statFile(io, "auth.json", .{ .follow_symlinks = false }) catch continue;
        if (st.kind != .file) continue;
        const raw = pdir.readFileAlloc(io, "auth.json", a, .limited(max_auth_bytes)) catch continue;
        var meta = parseAuthMetaAlloc(a, raw);
        if (meta.isStrictlyFresherOAuthThan(&best_meta)) {
            if (best_raw) |old| a.free(old);
            best_raw = raw;
            best_meta.deinit(a);
            best_meta = meta;
        } else {
            meta.deinit(a);
            a.free(raw);
        }
    }

    const winner = best_raw orelse return;
    // Guard against concurrent external writes to host auth.json before promoting.
    const latest_host_raw = cwd.readFileAlloc(io, host_real, a, .limited(max_auth_bytes)) catch return;
    defer a.free(latest_host_raw);
    if (std.hash.Wyhash.hash(0, latest_host_raw) != host_meta.hash) return;
    atomicWriteHostFile(io, host_real, winner) catch return;
}

/// Ensures `dir/auth.json` reflects the canonical `host_real` file:
/// - On POSIX, prefers a symlink to `host_real` (restoring it if Codex replaced
///   it during atomic refresh or if a stale copy existed).
/// - On Windows (where unprivileged symlinks fail and leave empty files behind)
///   or whenever symlinks are disallowed, atomically copies `host_real` with
///   `nlink == 1` and records `.kephal-auth-sync`.
fn syncProfileDirFromHostLocked(
    a: Allocator,
    io: std.Io,
    dir: Dir,
    profile_path: []const u8,
    profile: Profile,
    host_real: []const u8,
    host_raw: []const u8,
    host_meta: *const AuthMeta,
) !void {
    const profile_auth = try std.fs.path.join(a, &.{ profile_path, "auth.json" });
    defer a.free(profile_auth);
    if (eqlPath(profile_auth, host_real)) return;

    const existing_stat: ?Dir.Stat = dir.statFile(io, "auth.json", .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };

    if (!is_windows) {
        if (existing_stat) |st| {
            if (st.kind == .sym_link) {
                if (readSymlinkTargetAlloc(a, io, dir, "auth.json")) |target| {
                    defer a.free(target);
                    if (eqlPath(target, host_real)) return;
                }
                dir.deleteFile(io, "auth.json") catch {};
            } else if (st.kind == .file) {
                if (st.nlink > 1 or profile == .probe or hasSyncMarker(io, dir)) {
                    dir.deleteFile(io, "auth.json") catch {};
                } else if (dir.readFileAlloc(io, "auth.json", a, .limited(max_auth_bytes))) |cur_raw| {
                    defer a.free(cur_raw);
                    var cur_meta = parseAuthMetaAlloc(a, cur_raw);
                    defer cur_meta.deinit(a);
                    // Replace stale regular copies from the same account or an older login;
                    // preserve an unrelated newer private login if one was intentionally created.
                    const replace = cur_meta.hash == host_meta.hash or
                        cur_meta.sameAccount(host_meta) or
                        !cur_meta.isLoggedIn() or
                        (host_meta.issued_sec > 0 and cur_meta.issued_sec <= host_meta.issued_sec);
                    if (!replace) return;
                    dir.deleteFile(io, "auth.json") catch {};
                } else |_| {
                    dir.deleteFile(io, "auth.json") catch {};
                }
            }
        }
        clearSyncMarker(io, dir);
        if (dir.symLink(io, host_real, "auth.json", .{})) |_| {
            return;
        } else |err| switch (err) {
            error.PathAlreadyExists => return,
            error.AccessDenied, error.PermissionDenied, error.FileSystem => {
                // Fall back to atomic copy below if the filesystem/OS rejects symlinks.
                if (dir.statFile(io, "auth.json", .{ .follow_symlinks = false })) |st| {
                    if (st.kind == .file and st.size == 0) dir.deleteFile(io, "auth.json") catch {};
                } else |_| {}
            },
            else => return err,
        }
    }

    // Windows (and POSIX filesystems without symlink support): atomic regular copy (nlink == 1).
    if (existing_stat) |st| {
        if (st.kind == .file and st.nlink == 1) {
            if (dir.readFileAlloc(io, "auth.json", a, .limited(max_auth_bytes))) |cur_raw| {
                defer a.free(cur_raw);
                if (std.hash.Wyhash.hash(0, cur_raw) == host_meta.hash) {
                    writeSyncMarker(io, dir, host_meta.hash);
                    return;
                }
                if (profile != .probe and !hasSyncMarker(io, dir)) {
                    var cur_meta = parseAuthMetaAlloc(a, cur_raw);
                    defer cur_meta.deinit(a);
                    const replace = cur_meta.sameAccount(host_meta) or
                        !cur_meta.isLoggedIn() or
                        (host_meta.issued_sec > 0 and cur_meta.issued_sec <= host_meta.issued_sec);
                    if (!replace) return;
                }
            } else |_| {}
        }
    }
    try atomicWriteFileInDir(io, dir, "auth.json", host_raw);
    writeSyncMarker(io, dir, host_meta.hash);
}

fn cleanupProfileAuthWhenHostMissingLocked(io: std.Io, dir: Dir, profile: Profile) void {
    const st = dir.statFile(io, "auth.json", .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => {
            clearSyncMarker(io, dir);
            return;
        },
        else => return,
    };
    if (st.kind == .sym_link) {
        // Only remove dangling symlinks (e.g. host auth.json was deleted on logout).
        if (dir.access(io, "auth.json", .{})) |_| {} else |_| {
            dir.deleteFile(io, "auth.json") catch {};
        }
        clearSyncMarker(io, dir);
        return;
    }
    if (profile == .probe or hasSyncMarker(io, dir) or st.nlink > 1) {
        dir.deleteFile(io, "auth.json") catch {};
        clearSyncMarker(io, dir);
    }
}

fn openAndValidateProfileDirLocked(a: Allocator, io: std.Io, data_dir: []const u8, profile: Profile) !struct { dir: Dir, real: [:0]u8 } {
    const path = try pathAlloc(a, data_dir, profile);
    defer a.free(path);
    const cwd = Dir.cwd();
    const perms: Dir.Permissions = if (is_windows) .default_dir else .fromMode(0o700);
    // Never follow legacy links from a profile back into the native state store.
    var dir = try cwd.openDir(io, data_dir, .{});
    errdefer dir.close(io);
    for ([_][]const u8{ "runtime-profiles", "codex", @tagName(profile) }) |part| {
        dir.createDir(io, part, perms) catch |err| if (err != error.PathAlreadyExists) return err;
        const next = try dir.openDir(io, part, .{ .follow_symlinks = false, .iterate = true });
        dir.close(io);
        dir = next;
    }
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (std.mem.eql(u8, entry.name, "sessions") or std.mem.eql(u8, entry.name, "archived_sessions")) {
            if (entry.kind != .directory) return error.UnsafeCodexProfile;
        } else if (std.mem.indexOf(u8, entry.name, ".sqlite") != null or
            std.mem.eql(u8, entry.name, "session_index.jsonl") or std.mem.eql(u8, entry.name, "history.jsonl"))
        {
            const st = dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch |err| switch (err) {
                error.FileNotFound => continue, // A WAL sidecar can disappear during a checkpoint.
                else => return err,
            };
            if (st.kind != .file or st.nlink > 1) return error.UnsafeCodexProfile;
        }
    }
    const real = try cwd.realPathFileAlloc(io, path, a);
    return .{ .dir = dir, .real = real };
}

pub fn prepare(a: Allocator, io: std.Io, data_dir: []const u8, profile: Profile, env: *const Env) ![:0]u8 {
    sync_mu.lockUncancelable(io);
    defer sync_mu.unlock(io);

    var opened = try openAndValidateProfileDirLocked(a, io, data_dir, profile);
    defer opened.dir.close(io);
    errdefer a.free(opened.real);

    const cwd = Dir.cwd();
    if (try auth.codexAuthPathAlloc(a, env)) |host| {
        defer a.free(host);
        if (cwd.realPathFileAlloc(io, host, a)) |host_real| {
            defer a.free(host_real);
            reconcileHostFromProfilesLocked(a, io, data_dir, host_real);
            if (cwd.readFileAlloc(io, host_real, a, .limited(max_auth_bytes))) |host_raw| {
                defer a.free(host_raw);
                var host_meta = parseAuthMetaAlloc(a, host_raw);
                defer host_meta.deinit(a);
                try syncProfileDirFromHostLocked(a, io, opened.dir, opened.real, profile, host_real, host_raw, &host_meta);
            } else |err| if (err != error.FileNotFound) return err;
        } else |err| switch (err) {
            error.FileNotFound => cleanupProfileAuthWhenHostMissingLocked(io, opened.dir, profile),
            else => return err,
        }
    }
    return opened.real;
}

/// Promotes any strictly fresher same-account OAuth refresh written inside
/// `profile` (or any sibling Kephal profile) back to host `auth.json` and
/// updates existing synced sibling profiles so no profile keeps a retired token.
pub fn syncBack(a: Allocator, io: std.Io, data_dir: []const u8, profile: Profile, host_env: *const Env) void {
    _ = profile;
    if (data_dir.len == 0 or std.mem.eql(u8, data_dir, ":memory:")) return;
    sync_mu.lockUncancelable(io);
    defer sync_mu.unlock(io);

    const host = (auth.codexAuthPathAlloc(a, host_env) catch return) orelse return;
    defer a.free(host);
    const cwd = Dir.cwd();
    const host_real = cwd.realPathFileAlloc(io, host, a) catch return;
    defer a.free(host_real);

    reconcileHostFromProfilesLocked(a, io, data_dir, host_real);

    const host_raw = cwd.readFileAlloc(io, host_real, a, .limited(max_auth_bytes)) catch return;
    defer a.free(host_raw);
    var host_meta = parseAuthMetaAlloc(a, host_raw);
    defer host_meta.deinit(a);

    for (all_profiles) |prof| {
        const pdir_path = pathAlloc(a, data_dir, prof) catch continue;
        defer a.free(pdir_path);
        var pdir = cwd.openDir(io, pdir_path, .{ .follow_symlinks = false }) catch continue;
        defer pdir.close(io);
        // Only touch profiles that already exist and have an auth entry.
        _ = pdir.statFile(io, "auth.json", .{ .follow_symlinks = false }) catch continue;
        syncProfileDirFromHostLocked(a, io, pdir, pdir_path, prof, host_real, host_raw, &host_meta) catch {};
    }
}

/// Promotes fresher same-account OAuth refreshes from any Kephal profile back to
/// the host `auth.json` before reading host account state.
pub fn reconcileHostFromProfiles(a: Allocator, io: std.Io, data_dir: []const u8, host_env: *const Env) void {
    if (data_dir.len == 0 or std.mem.eql(u8, data_dir, ":memory:")) return;
    sync_mu.lockUncancelable(io);
    defer sync_mu.unlock(io);

    const host = (auth.codexAuthPathAlloc(a, host_env) catch return) orelse return;
    defer a.free(host);
    reconcileHostFromProfilesLocked(a, io, data_dir, host);
}

/// Propagates an explicit host `codex login` or `codex logout` immediately to
/// all existing Kephal profiles so stale or signed-out credentials never linger.
pub fn syncAfterHostAuthChange(a: Allocator, io: std.Io, data_dir: []const u8, host_env: *const Env, logged_out: bool) void {
    if (data_dir.len == 0 or std.mem.eql(u8, data_dir, ":memory:")) return;
    sync_mu.lockUncancelable(io);
    defer sync_mu.unlock(io);

    const host = (auth.codexAuthPathAlloc(a, host_env) catch return) orelse return;
    defer a.free(host);
    const cwd = Dir.cwd();

    if (logged_out) {
        for (all_profiles) |prof| {
            const pdir_path = pathAlloc(a, data_dir, prof) catch continue;
            defer a.free(pdir_path);
            var pdir = cwd.openDir(io, pdir_path, .{ .follow_symlinks = false }) catch continue;
            defer pdir.close(io);
            pdir.deleteFile(io, "auth.json") catch {};
            clearSyncMarker(io, pdir);
        }
        return;
    }

    const host_real = cwd.realPathFileAlloc(io, host, a) catch {
        for (all_profiles) |prof| {
            const pdir_path = pathAlloc(a, data_dir, prof) catch continue;
            defer a.free(pdir_path);
            var pdir = cwd.openDir(io, pdir_path, .{ .follow_symlinks = false }) catch continue;
            defer pdir.close(io);
            cleanupProfileAuthWhenHostMissingLocked(io, pdir, prof);
        }
        return;
    };
    defer a.free(host_real);
    const host_raw = cwd.readFileAlloc(io, host_real, a, .limited(max_auth_bytes)) catch return;
    defer a.free(host_raw);
    var host_meta = parseAuthMetaAlloc(a, host_raw);
    defer host_meta.deinit(a);

    for (all_profiles) |prof| {
        const pdir_path = pathAlloc(a, data_dir, prof) catch continue;
        defer a.free(pdir_path);
        var pdir = cwd.openDir(io, pdir_path, .{ .follow_symlinks = false }) catch continue;
        defer pdir.close(io);
        syncProfileDirFromHostLocked(a, io, pdir, pdir_path, prof, host_real, host_raw, &host_meta) catch {};
    }
}

/// Stable fingerprint of the active host Codex account identity (auth mode +
/// account id + signed-in state). Changes on account switch or login/logout so
/// warm Codex app-servers never reuse stale account state, while staying stable
/// across same-account OAuth token refreshes.
pub fn authIdentityFingerprint(a: Allocator, io: std.Io, host_env: *const Env) u64 {
    const host = (auth.codexAuthPathAlloc(a, host_env) catch return 0) orelse return 0;
    defer a.free(host);
    const raw = Dir.cwd().readFileAlloc(io, host, a, .limited(max_auth_bytes)) catch return 0;
    defer a.free(raw);
    var meta = parseAuthMetaAlloc(a, raw);
    defer meta.deinit(a);
    var h = std.hash.Wyhash.init(0xc0de_a074);
    h.update(&.{@intFromBool(meta.isLoggedIn())});
    h.update(meta.auth_mode);
    h.update(&.{0});
    h.update(meta.account_id);
    // Without an account ID or email, err on the side of a new process
    // whenever the login changes, even for a same-account refresh.
    if ((meta.has_api_key and !meta.has_tokens) or (meta.has_tokens and meta.account_id.len == 0)) {
        h.update(&.{0});
        h.update(std.mem.asBytes(&meta.hash));
    }
    return h.final();
}

/// Codex gives sqlite_home in config.toml precedence over CODEX_SQLITE_HOME.
/// Pin both for the server and its child processes.
pub fn configureServer(a: Allocator, io: std.Io, data_dir: []const u8, profile: Profile, env: *Env) ![]u8 {
    const home = try prepare(a, io, data_dir, profile, env);
    defer a.free(home);
    try env.put("CODEX_HOME", home);
    try env.put("CODEX_SQLITE_HOME", home);
    _ = env.swapRemove("CODEX_THREAD_ID");
    _ = env.swapRemove("CODEX_SESSION_ID");
    const quoted = try std.json.Stringify.valueAlloc(a, home, .{});
    defer a.free(quoted);
    return std.mem.concat(a, u8, &.{ "sqlite_home=", quoted });
}

test "Codex sessions use Kephal state even with inherited host paths and thread ids" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    defer a.free(root);
    try tmp.dir.createDirPath(t.io, "native/sessions");
    const host = try tmp.dir.realPathFileAlloc(t.io, "native", a);
    defer a.free(host);
    var env = Env.init(a);
    defer env.deinit();
    try env.put("CODEX_HOME", host);
    try env.put("CODEX_SQLITE_HOME", host);
    try env.put("CODEX_THREAD_ID", "host-thread");
    try env.put("CODEX_SESSION_ID", "host-session");
    const arg = try configureServer(a, t.io, root, .home, &env);
    defer a.free(arg);
    const expected = try pathAlloc(a, root, .home);
    defer a.free(expected);
    try t.expectEqualStrings(expected, env.get("CODEX_HOME").?);
    try t.expectEqualStrings(expected, env.get("CODEX_SQLITE_HOME").?);
    try t.expect(env.get("CODEX_THREAD_ID") == null and env.get("CODEX_SESSION_ID") == null);
    const value = try std.json.parseFromSlice([]const u8, a, arg["sqlite_home=".len..], .{});
    defer value.deinit();
    try t.expectEqualStrings(expected, value.value);
    try t.expectError(error.MissingCodexDataDir, prepare(a, t.io, "", .home, &env));
    try t.expectError(error.MissingCodexDataDir, prepare(a, t.io, ":memory:", .home, &env));
}

test "Codex shares file login only and rejects linked native history without changing it" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    defer a.free(root);
    try tmp.dir.createDirPath(t.io, ".codex/sessions");
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".codex/auth.json", .data = "fixture" });
    var env = Env.init(a);
    defer env.deinit();
    try env.put("HOME", root);
    for ([_]Profile{ .home, .ephemeral, .cli, .probe }) |kind| {
        const home = try prepare(a, t.io, root, kind, &env);
        defer a.free(home);
        var dir = try Dir.cwd().openDir(t.io, home, .{});
        defer dir.close(t.io);
        try t.expectEqual(.sym_link, (try dir.statFile(t.io, "auth.json", .{ .follow_symlinks = false })).kind);
        var buf: [32]u8 = undefined;
        try t.expectEqualStrings("fixture", try dir.readFile(t.io, "auth.json", &buf));
        try dir.symLink(t.io, "../../../.codex/sessions", "sessions", .{ .is_directory = true });
        try t.expectError(error.UnsafeCodexProfile, prepare(a, t.io, root, kind, &env));
        try dir.deleteFile(t.io, "sessions");
        try dir.symLink(t.io, "../../../.codex/state_5.sqlite", "state_5.sqlite", .{});
        try t.expectError(error.UnsafeCodexProfile, prepare(a, t.io, root, kind, &env));
    }
    try tmp.dir.access(t.io, ".codex/sessions", .{});
    try t.expectError(error.FileNotFound, tmp.dir.access(t.io, ".codex/state_5.sqlite", .{}));
}

test "unidentified Codex logins cannot replace the host account or reuse a warm server" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    defer a.free(root);
    var env = Env.init(a);
    defer env.deinit();
    try env.put(if (is_windows) "USERPROFILE" else "HOME", root);
    try tmp.dir.createDirPath(t.io, ".codex");
    try tmp.dir.createDirPath(t.io, "runtime-profiles/codex/probe");
    const host =
        \\{"tokens":{"access_token":"host","refresh_token":"one"},"last_refresh":"2026-12-21T11:00:00Z"}
    ;
    const newer =
        \\{"tokens":{"access_token":"other","refresh_token":"two"},"last_refresh":"2026-12-21T13:00:00Z"}
    ;
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".codex/auth.json", .data = host });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "runtime-profiles/codex/probe/auth.json", .data = newer });
    const before = authIdentityFingerprint(a, t.io, &env);
    reconcileHostFromProfiles(a, t.io, root, &env);
    const after = try tmp.dir.readFileAlloc(t.io, ".codex/auth.json", a, .limited(4096));
    defer a.free(after);
    try t.expectEqualStrings(host, after);
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".codex/auth.json", .data = newer });
    try t.expect(before != authIdentityFingerprint(a, t.io, &env));
}

test "Codex profile replaces stale auth.json, promotes refreshed OAuth tokens back to host, and cleans up on logout" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    defer a.free(root);
    try tmp.dir.createDirPath(t.io, ".codex");
    try tmp.dir.createDirPath(t.io, "runtime-profiles/codex/probe");

    const stale_probe =
        \\{"auth_mode":"chatgpt","tokens":{"access_token":"old-acc","refresh_token":"rt-old","account_id":"acct-1"},"last_refresh":"2026-12-03T15:03:10Z"}
    ;
    const fresh_host =
        \\{"auth_mode":"chatgpt","tokens":{"access_token":"new-acc","refresh_token":"rt-new","account_id":"acct-1"},"last_refresh":"2026-12-21T12:18:19Z"}
    ;
    const refreshed_home =
        \\{"auth_mode":"chatgpt","tokens":{"access_token":"ref-acc","refresh_token":"rt-refreshed","account_id":"acct-1"},"last_refresh":"2026-12-21T14:00:00Z"}
    ;
    const switched_host =
        \\{"auth_mode":"chatgpt","tokens":{"access_token":"acct2-acc","refresh_token":"rt-acct2","account_id":"acct-2"},"last_refresh":"2026-12-21T13:00:00Z"}
    ;

    try tmp.dir.writeFile(t.io, .{ .sub_path = "runtime-profiles/codex/probe/auth.json", .data = stale_probe });
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".codex/auth.json", .data = fresh_host });

    var env = Env.init(a);
    defer env.deinit();
    try env.put(if (is_windows) "USERPROFILE" else "HOME", root);

    // 1. Stale probe/auth.json MUST be replaced with fresh host auth.json (works on Windows without symlinks too!).
    const probe_dir = try prepare(a, t.io, root, .probe, &env);
    defer a.free(probe_dir);
    const probe_after = try tmp.dir.readFileAlloc(t.io, "runtime-profiles/codex/probe/auth.json", a, .limited(4096));
    defer a.free(probe_after);
    try t.expectEqualStrings(fresh_host, probe_after);

    // 2. Preparing home gets fresh_host with nlink == 1 (never hard-linked).
    const home_dir = try prepare(a, t.io, root, .home, &env);
    defer a.free(home_dir);
    const home_st = try tmp.dir.statFile(t.io, "runtime-profiles/codex/home/auth.json", .{ .follow_symlinks = false });
    try t.expectEqual(@as(u64, 1), home_st.nlink);

    // 3. Simulate Codex atomic token refresh inside home/auth.json (replaces file/symlink with regular file).
    tmp.dir.deleteFile(t.io, "runtime-profiles/codex/home/auth.json") catch {};
    try tmp.dir.writeFile(t.io, .{ .sub_path = "runtime-profiles/codex/home/auth.json", .data = refreshed_home });

    // Preparing probe (or calling syncBack) MUST promote refreshed_home -> host and sync to probe.
    syncBack(a, t.io, root, .home, &env);
    const host_after_refresh = try tmp.dir.readFileAlloc(t.io, ".codex/auth.json", a, .limited(4096));
    defer a.free(host_after_refresh);
    try t.expectEqualStrings(refreshed_home, host_after_refresh);
    const probe_after_refresh = try tmp.dir.readFileAlloc(t.io, "runtime-profiles/codex/probe/auth.json", a, .limited(4096));
    defer a.free(probe_after_refresh);
    try t.expectEqualStrings(refreshed_home, probe_after_refresh);

    // 4. Switching accounts on host MUST NOT promote the old account back, even if old timestamp was later.
    const fp1 = authIdentityFingerprint(a, t.io, &env);
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".codex/auth.json", .data = switched_host });
    const fp2 = authIdentityFingerprint(a, t.io, &env);
    try t.expect(fp1 != fp2);
    syncAfterHostAuthChange(a, t.io, root, &env, false);
    const home_switched = try tmp.dir.readFileAlloc(t.io, "runtime-profiles/codex/home/auth.json", a, .limited(4096));
    defer a.free(home_switched);
    try t.expectEqualStrings(switched_host, home_switched);

    // 5. Host logout removes synced profile auth files cleanly.
    try tmp.dir.deleteFile(t.io, ".codex/auth.json");
    syncAfterHostAuthChange(a, t.io, root, &env, true);
    try t.expectError(error.FileNotFound, tmp.dir.access(t.io, "runtime-profiles/codex/home/auth.json", .{}));
    try t.expectError(error.FileNotFound, tmp.dir.access(t.io, "runtime-profiles/codex/probe/auth.json", .{}));
}
