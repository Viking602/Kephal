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
    non_oauth: bool = false,
    auth_mode: []u8 = &.{},
    account_id: []u8 = &.{},
    user_id: []u8 = &.{},
    email: []u8 = &.{},
    last_refresh_sec: i64 = 0,
    last_refresh_us: i64 = 0,
    issued_sec: i64 = 0,
    access_exp: i64 = 0,
    hash: u64 = 0,

    fn deinit(self: *AuthMeta, a: Allocator) void {
        if (self.auth_mode.len > 0) a.free(self.auth_mode);
        if (self.account_id.len > 0) a.free(self.account_id);
        if (self.user_id.len > 0) a.free(self.user_id);
        if (self.email.len > 0) a.free(self.email);
        self.* = .{};
    }

    fn isLoggedIn(self: *const AuthMeta) bool {
        return self.has_tokens or self.non_oauth;
    }

    fn hasIdentity(self: *const AuthMeta) bool {
        return self.account_id.len != 0 or self.user_id.len != 0 or self.email.len != 0;
    }

    fn sameAccount(self: *const AuthMeta, other: *const AuthMeta) bool {
        // An account_id can identify a shared workspace. Keep its members
        // distinct even when another member has refreshed more recently.
        return self.valid_json and other.valid_json and self.hasIdentity() and
            std.mem.eql(u8, self.auth_mode, other.auth_mode) and
            std.mem.eql(u8, self.account_id, other.account_id) and
            std.mem.eql(u8, self.user_id, other.user_id) and
            std.mem.eql(u8, self.email, other.email);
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
    account_id: []const u8 = "",
    user_id: []const u8 = "",
    email: []const u8 = "",
};

fn firstClaim(values: []const ?[]const u8) []const u8 {
    for (values) |value| {
        const s = std.mem.trim(u8, value orelse continue, " \t\r\n");
        if (s.len > 0) return s;
    }
    return "";
}

/// Returned claims borrow the decoded payload in the caller's scratch arena.
fn parseJwtTimingInArena(arena: Allocator, token: []const u8) JwtTiming {
    var out: JwtTiming = .{};
    const trimmed = std.mem.trim(u8, token, " \t\r\n");
    var parts = std.mem.splitScalar(u8, trimmed, '.');
    _ = parts.next() orelse return out;
    const payload_b64 = parts.next() orelse return out;
    if (payload_b64.len == 0) return out;
    const decoded_len = std.base64.url_safe_no_pad.Decoder.calcSizeForSlice(payload_b64) catch return out;
    const payload = arena.alloc(u8, decoded_len) catch return out;
    std.base64.url_safe_no_pad.Decoder.decode(payload, payload_b64) catch return out;

    const ProfileClaim = struct { email: ?[]const u8 = null };
    const AuthClaim = struct {
        chatgpt_account_id: ?[]const u8 = null,
        chatgpt_user_id: ?[]const u8 = null,
        user_id: ?[]const u8 = null,
    };
    const Claims = struct {
        iat: ?i64 = null,
        exp: ?i64 = null,
        email: ?[]const u8 = null,
        @"https://api.openai.com/profile": ?ProfileClaim = null,
        @"https://api.openai.com/auth": ?AuthClaim = null,
    };
    const claims = std.json.parseFromSliceLeaky(Claims, arena, payload, .{ .ignore_unknown_fields = true }) catch return out;
    const profile = claims.@"https://api.openai.com/profile" orelse ProfileClaim{};
    const identity = claims.@"https://api.openai.com/auth" orelse AuthClaim{};
    out.iat = normalizeUnixSeconds(claims.iat orelse 0);
    out.exp = normalizeUnixSeconds(claims.exp orelse 0);
    out.email = firstClaim(&.{ claims.email, profile.email });
    out.user_id = firstClaim(&.{ identity.chatgpt_user_id, identity.user_id });
    out.account_id = firstClaim(&.{identity.chatgpt_account_id});
    return out;
}

fn parseAuthMetaAlloc(a: Allocator, raw: []const u8) AuthMeta {
    var out: AuthMeta = .{ .hash = std.hash.Wyhash.hash(0, raw) };
    const Doc = @import("credential_files.zig").CodexAuthFile;
    const parsed = std.json.parseFromSlice(Doc, a, raw, .{ .ignore_unknown_fields = true }) catch return out;
    defer parsed.deinit();
    out.valid_json = true;

    const method = parsed.value.method();
    if (method == .invalid) return out;
    if (method != .oauth) {
        out.non_oauth = true;
        out.auth_mode = a.dupe(u8, @tagName(method)) catch &.{};
        return out;
    }
    if (parsed.value.last_refresh) |lr| if (lr == .string) {
        if (shared.time.parse(std.mem.trim(u8, lr.string, " \t\r\n"), .{ .allow_space = true, .allow_leap_second = true })) |ts| {
            out.last_refresh_sec = ts.seconds;
            out.last_refresh_us = ts.micros;
        }
    };

    if (parsed.value.tokens) |tok| {
        const id_t = std.mem.trim(u8, tok.id_token orelse "", " \t\r\n");
        const acc_t = std.mem.trim(u8, tok.access_token orelse "", " \t\r\n");
        const ref_t = std.mem.trim(u8, tok.refresh_token orelse "", " \t\r\n");
        out.has_access = acc_t.len > 0;
        out.has_refresh = ref_t.len > 0;
        out.has_tokens = id_t.len > 0 or out.has_access or out.has_refresh;
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        const id_jwt = parseJwtTimingInArena(scratch.allocator(), id_t);
        const acc_jwt = parseJwtTimingInArena(scratch.allocator(), acc_t);
        out.access_exp = if (acc_jwt.exp > 0) acc_jwt.exp else id_jwt.exp;
        out.issued_sec = @max(out.last_refresh_sec, @max(acc_jwt.iat, id_jwt.iat));
        const account = firstClaim(&.{ tok.account_id, id_jwt.account_id, acc_jwt.account_id });
        const user = firstClaim(&.{ id_jwt.user_id, acc_jwt.user_id });
        const email = firstClaim(&.{ id_jwt.email, acc_jwt.email });
        out.account_id = a.dupe(u8, account) catch return .{};
        if (user.len > 0) {
            out.user_id = a.dupe(u8, user) catch {
                out.deinit(a);
                return .{};
            };
        } else if (email.len > 0) {
            out.email = std.ascii.allocLowerString(a, email) catch {
                out.deinit(a);
                return .{};
            };
        }
    }

    const mode_src = blk: {
        if (parsed.value.auth_mode) |m| {
            const t = std.mem.trim(u8, m, " \t\r\n");
            if (t.len > 0) break :blk t;
        }
        if (out.has_tokens) break :blk "chatgpt";
        break :blk "";
    };
    if (mode_src.len > 0) {
        if (a.alloc(u8, mode_src.len)) |lower| {
            for (mode_src, lower) |ch, *dst| dst.* = std.ascii.toLower(ch);
            out.auth_mode = lower;
        } else |_| {}
    }
    return out;
}

/// Match Codex's non-truncating commit lock next to the resolved auth file.
/// A busy CLI must not hold up other probes. The next attempt will reconcile.
fn lockAuthFile(io: std.Io, dir: Dir, basename: []const u8) !std.Io.File {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const lock_name = try std.fmt.bufPrint(&buf, "{s}.json.lock", .{std.fs.path.stem(basename)});
    return dir.createFile(io, lock_name, .{
        .read = true,
        .truncate = false,
        .lock = .exclusive,
        .lock_nonblocking = true,
        .permissions = if (is_windows) .default_file else .fromMode(0o600),
    });
}

/// Replace the directory entry in one operation. Never unlink the last good
/// file first, including legacy hard links left by earlier releases.
fn atomicWriteFileInDir(io: std.Io, dir: Dir, name: []const u8, data: []const u8) !void {
    var tmp = try dir.createFileAtomic(io, name, .{
        .replace = true,
        .permissions = if (is_windows) .default_file else .fromMode(0o600),
    });
    defer tmp.deinit(io);
    try tmp.file.writeStreamingAll(io, data);
    try tmp.replace(io);
}

fn hasSyncMarker(io: std.Io, dir: Dir) bool {
    _ = dir.statFile(io, sync_marker_name, .{ .follow_symlinks = false }) catch return false;
    return true;
}

fn writeSyncMarker(io: std.Io, dir: Dir, hash: u64) !void {
    var buf: [32]u8 = undefined;
    const line = try std.fmt.bufPrint(&buf, "{x}\n", .{hash});
    try atomicWriteFileInDir(io, dir, sync_marker_name, line);
}

fn clearSyncMarker(io: std.Io, dir: Dir) !void {
    dir.deleteFile(io, sync_marker_name) catch |err| if (err != error.FileNotFound) return err;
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
fn reconcileHostFromProfilesLocked(a: Allocator, io: std.Io, data_dir: []const u8, host_path: []const u8) !void {
    const cwd = Dir.cwd();
    const host_real = try cwd.realPathFileAlloc(io, host_path, a);
    defer a.free(host_real);
    const host_raw = try cwd.readFileAlloc(io, host_real, a, .limited(max_auth_bytes));
    defer a.free(host_raw);
    var host_meta = parseAuthMetaAlloc(a, host_raw);
    defer host_meta.deinit(a);
    if (!host_meta.valid_json or !host_meta.has_tokens) return;

    var best_raw: ?[]u8 = null;
    defer if (best_raw) |r| a.free(r);
    var best_meta = parseAuthMetaAlloc(a, host_raw);
    defer best_meta.deinit(a);

    for (all_profiles) |prof| {
        var pdir = openProfileDir(io, data_dir, prof, false) catch continue;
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
    // Hold the CLI's commit lock across the compare and replace. If anything
    // changed, abort the reverse copy too, so the next pass can retry safely.
    const parent = std.fs.path.dirname(host_real) orelse return error.InvalidHostAuthPath;
    const base = std.fs.path.basename(host_real);
    var host_dir = try cwd.openDir(io, parent, .{});
    defer host_dir.close(io);
    const lock = try lockAuthFile(io, host_dir, base);
    defer lock.close(io);
    const latest_path = try cwd.realPathFileAlloc(io, host_path, a);
    defer a.free(latest_path);
    if (!eqlPath(latest_path, host_real)) return error.CodexAuthChanged;
    const latest_host_raw = try host_dir.readFileAlloc(io, base, a, .limited(max_auth_bytes));
    defer a.free(latest_host_raw);
    if (!std.mem.eql(u8, latest_host_raw, host_raw)) return error.CodexAuthChanged;
    // The profile can predate additions or removals in other_sessions. Only
    // promote the active token set, preserving all host-owned metadata.
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    var current = try std.json.parseFromSliceLeaky(std.json.Value, scratch, host_raw, .{});
    const refreshed = try std.json.parseFromSliceLeaky(std.json.Value, scratch, winner, .{});
    for ([_][]const u8{ "tokens", "last_refresh" }) |field| {
        if (refreshed.object.get(field)) |value| try current.object.put(scratch, field, value);
    }
    const updated = try std.json.Stringify.valueAlloc(scratch, current, .{});
    if (updated.len > max_auth_bytes) return error.CodexAuthTooLarge;
    try atomicWriteFileInDir(io, host_dir, base, updated);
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
    profile: Profile,
    host_real: []const u8,
    host_raw: []const u8,
    host_meta: *const AuthMeta,
) !void {
    // CODEX_HOME can itself point to a Kephal profile.
    if (std.mem.eql(u8, std.fs.path.basename(host_real), "auth.json")) {
        const profile_path = try dir.realPathFileAlloc(io, ".", a);
        defer a.free(profile_path);
        if (eqlPath(profile_path, std.fs.path.dirname(host_real) orelse "")) return;
    }

    const lock = try lockAuthFile(io, dir, "auth.json");
    defer lock.close(io);
    const existing: ?Dir.Stat = dir.statFile(io, "auth.json", .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    if (existing) |st| switch (st.kind) {
        .sym_link => {
            if (readSymlinkTargetAlloc(a, io, dir, "auth.json")) |target| {
                defer a.free(target);
                if (eqlPath(target, host_real)) return;
            }
        },
        .file => {
            const raw = try dir.readFileAlloc(io, "auth.json", a, .limited(max_auth_bytes));
            defer a.free(raw);
            if (std.mem.eql(u8, raw, host_raw)) {
                if (is_windows and st.nlink == 1) {
                    if (!hasSyncMarker(io, dir)) try writeSyncMarker(io, dir, host_meta.hash);
                    return;
                }
            } else {
                var meta = parseAuthMetaAlloc(a, raw);
                defer meta.deinit(a);
                // A child can commit a token after the scan, but before this
                // copy. Preserve it for the next reconciliation, even in probe.
                if (meta.isStrictlyFresherOAuthThan(host_meta)) return error.CodexAuthRefreshPending;
                // Do not overwrite a separate login on the basis of its age.
                if (profile != .probe and st.nlink == 1 and !hasSyncMarker(io, dir) and
                    !meta.sameAccount(host_meta) and std.mem.trim(u8, raw, " \r\n\t").len != 0) return;
            }
        },
        else => return error.UnsafeCodexProfile,
    };

    if (!is_windows) {
        if (dir.symLinkAtomic(io, host_real, "auth.json", .{})) |_| {
            try clearSyncMarker(io, dir);
            return;
        } else |err| switch (err) {
            error.AccessDenied, error.PermissionDenied, error.FileSystem => {},
            else => return err,
        }
    }

    try atomicWriteFileInDir(io, dir, "auth.json", host_raw);
    try writeSyncMarker(io, dir, host_meta.hash);
}

fn cleanupProfileAuthWhenHostMissingLocked(io: std.Io, dir: Dir, profile: Profile) !void {
    const lock = try lockAuthFile(io, dir, "auth.json");
    defer lock.close(io);
    const st = dir.statFile(io, "auth.json", .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return clearSyncMarker(io, dir),
        else => return err,
    };
    if (profile != .probe and !hasSyncMarker(io, dir) and st.nlink <= 1) {
        if (st.kind != .sym_link) return;
        // An unmarked link to a still-existing private store is not ours.
        if (dir.access(io, "auth.json", .{})) |_| return else |err| if (err != error.FileNotFound) return err;
    }
    if (st.kind != .sym_link and st.kind != .file) return error.UnsafeCodexProfile;
    dir.deleteFile(io, "auth.json") catch |err| if (err != error.FileNotFound) return err;
    // Keep the marker on failure so the next prepare can retry cleanup.
    try clearSyncMarker(io, dir);
}

pub fn openProfileDir(io: std.Io, data_dir: []const u8, profile: Profile, create: bool) !Dir {
    const perms: Dir.Permissions = if (is_windows) .default_dir else .fromMode(0o700);
    // Never follow legacy links from a profile back into the native state store.
    var dir = try Dir.cwd().openDir(io, data_dir, .{});
    errdefer dir.close(io);
    for ([_][]const u8{ "runtime-profiles", "codex", @tagName(profile) }) |part| {
        if (create) dir.createDir(io, part, perms) catch |err| if (err != error.PathAlreadyExists) return err;
        const next = try dir.openDir(io, part, .{ .follow_symlinks = false, .iterate = create });
        dir.close(io);
        dir = next;
    }
    return dir;
}

fn openAndValidateProfileDirLocked(a: Allocator, io: std.Io, data_dir: []const u8, profile: Profile) !struct { dir: Dir, real: [:0]u8 } {
    if (data_dir.len == 0 or std.mem.eql(u8, data_dir, ":memory:")) return error.MissingCodexDataDir;
    var dir = try openProfileDir(io, data_dir, profile, true);
    errdefer dir.close(io);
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
    const real = try dir.realPathFileAlloc(io, ".", a);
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
            try reconcileHostFromProfilesLocked(a, io, data_dir, host);
            if (cwd.readFileAlloc(io, host_real, a, .limited(max_auth_bytes))) |host_raw| {
                defer a.free(host_raw);
                var host_meta = parseAuthMetaAlloc(a, host_raw);
                defer host_meta.deinit(a);
                try syncProfileDirFromHostLocked(a, io, opened.dir, profile, host_real, host_raw, &host_meta);
            } else |err| return err;
        } else |err| switch (err) {
            error.FileNotFound => try cleanupProfileAuthWhenHostMissingLocked(io, opened.dir, profile),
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

    reconcileHostFromProfilesLocked(a, io, data_dir, host) catch return;

    const host_raw = cwd.readFileAlloc(io, host_real, a, .limited(max_auth_bytes)) catch return;
    defer a.free(host_raw);
    var host_meta = parseAuthMetaAlloc(a, host_raw);
    defer host_meta.deinit(a);

    for (all_profiles) |prof| {
        var pdir = openProfileDir(io, data_dir, prof, false) catch continue;
        defer pdir.close(io);
        // Only touch profiles that already exist and have an auth entry.
        _ = pdir.statFile(io, "auth.json", .{ .follow_symlinks = false }) catch continue;
        syncProfileDirFromHostLocked(a, io, pdir, prof, host_real, host_raw, &host_meta) catch {};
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
    reconcileHostFromProfilesLocked(a, io, data_dir, host) catch return;
}

/// Report failures to the auth job, but continue cleaning the other profiles.
/// Only a missing file means logout. Treating a read error as a missing host
/// can destroy the only usable copy of a rotating credential.
pub fn syncAfterHostAuthChange(a: Allocator, io: std.Io, data_dir: []const u8, host_env: *const Env, logged_out: bool) !void {
    if (data_dir.len == 0 or std.mem.eql(u8, data_dir, ":memory:")) return;
    sync_mu.lockUncancelable(io);
    defer sync_mu.unlock(io);

    const host = (try auth.codexAuthPathAlloc(a, host_env)) orelse return;
    defer a.free(host);
    const cwd = Dir.cwd();
    const real: ?[:0]u8 = cwd.realPathFileAlloc(io, host, a) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    defer if (real) |path| a.free(path);
    const raw = if (real) |path| try cwd.readFileAlloc(io, path, a, .limited(max_auth_bytes)) else null;
    defer if (raw) |bytes| a.free(bytes);
    var meta = if (raw) |bytes| parseAuthMetaAlloc(a, bytes) else AuthMeta{};
    defer meta.deinit(a);
    if (logged_out and meta.isLoggedIn()) return error.CodexLogoutNotConfirmed;

    var failure: ?anyerror = null;
    for (all_profiles) |prof| {
        var dir = openProfileDir(io, data_dir, prof, false) catch |err| {
            if (err != error.FileNotFound and failure == null) failure = err;
            continue;
        };
        defer dir.close(io);
        if (real != null and !logged_out) {
            syncProfileDirFromHostLocked(a, io, dir, prof, real.?, raw.?, &meta) catch |err| {
                // The CLI has already signed in. A busy profile or a later
                // refresh is reconciled again by prepare before its next use.
                if (err == error.WouldBlock or err == error.CodexAuthRefreshPending) continue;
                if (failure == null) failure = err;
            };
        } else {
            cleanupProfileAuthWhenHostMissingLocked(io, dir, prof) catch |err| {
                if (failure == null) failure = err;
            };
        }
    }
    if (failure) |err| return err;
}

/// Stable fingerprint of the active host Codex account identity (auth mode,
/// workspace and member). Changes on account switch or login/logout so
/// warm Codex app-servers never reuse stale account state, while staying stable
/// across same-account OAuth token refreshes.
pub fn authIdentityFingerprint(a: Allocator, io: std.Io, host_env: *const Env) u64 {
    const host = (auth.codexAuthPathAlloc(a, host_env) catch return 0) orelse return 0;
    defer a.free(host);
    const raw = Dir.cwd().readFileAlloc(io, host, a, .limited(max_auth_bytes)) catch return 0;
    defer a.free(raw);
    return authIdentityFingerprintFromJson(a, raw);
}

/// Callers forwarding a bearer must compare the identity from that same
/// snapshot, even if the active login changes concurrently.
pub fn authIdentityFingerprintFromJson(a: Allocator, raw: []const u8) u64 {
    var meta = parseAuthMetaAlloc(a, raw);
    defer meta.deinit(a);
    var h = std.hash.Wyhash.init(0xc0de_a074);
    h.update(&.{@intFromBool(meta.isLoggedIn())});
    h.update(meta.auth_mode);
    h.update(&.{0});
    h.update(meta.account_id);
    h.update(&.{0});
    h.update(meta.user_id);
    h.update(&.{0});
    h.update(meta.email);
    // Without an identifiable login, err on the side of a new process
    // whenever the login changes, even for a same-account refresh.
    if (meta.non_oauth or (meta.has_tokens and !meta.hasIdentity())) {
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

test "Codex distinguishes members of the same workspace when reconciling profiles and reusing servers" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    defer a.free(root);
    var env = Env.init(a);
    defer env.deinit();
    try env.put("CODEX_HOME", root);
    const Fixture = struct {
        fn login(claims: []const u8, day: []const u8) ![]u8 {
            var buf: [512]u8 = undefined;
            const jwt = std.base64.url_safe_no_pad.Encoder.encode(&buf, claims);
            return std.mem.concat(t.allocator, u8, &.{
                "{\"tokens\":{\"account_id\":\"team\",\"id_token\":\"test.", jwt,
                ".test\",\"access_token\":\"access-",                        day,
                "\",\"refresh_token\":\"refresh-",                           day,
                "\"},\"last_refresh\":\"2026-12-",                           day,
                "T00:00:00Z\"}",
            });
        }
    };
    const host = try Fixture.login(
        \\{"https://api.openai.com/auth":{"chatgpt_user_id":"member-A"}}
    , "20");
    defer a.free(host);
    const later = try Fixture.login(
        \\{"https://api.openai.com/auth":{"user_id":"member-A"}}
    , "21");
    defer a.free(later);
    const other = try Fixture.login(
        \\{"https://api.openai.com/auth":{"chatgpt_user_id":"member-B"}}
    , "22");
    defer a.free(other);
    var probe = try openProfileDir(t.io, root, .probe, true);
    defer probe.close(t.io);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "auth.json", .data = host });
    const before = authIdentityFingerprint(a, t.io, &env);
    try probe.writeFile(t.io, .{ .sub_path = "auth.json", .data = other });
    reconcileHostFromProfiles(a, t.io, root, &env);
    var buf: [1024]u8 = undefined;
    try t.expectEqualStrings(host, try tmp.dir.readFile(t.io, "auth.json", &buf));
    try probe.writeFile(t.io, .{ .sub_path = "auth.json", .data = later });
    reconcileHostFromProfiles(a, t.io, root, &env);
    try t.expectEqualStrings(later, try tmp.dir.readFile(t.io, "auth.json", &buf));
    try t.expectEqual(before, authIdentityFingerprint(a, t.io, &env));
    try tmp.dir.writeFile(t.io, .{ .sub_path = "auth.json", .data = other });
    try t.expect(before != authIdentityFingerprint(a, t.io, &env));

    const first = try Fixture.login("{\"email\":\"one@example.invalid\"}", "20");
    defer a.free(first);
    const second = try Fixture.login("{\"email\":\"two@example.invalid\"}", "22");
    defer a.free(second);
    var first_meta = parseAuthMetaAlloc(a, first);
    defer first_meta.deinit(a);
    var second_meta = parseAuthMetaAlloc(a, second);
    defer second_meta.deinit(a);
    try t.expect(!second_meta.isStrictlyFresherOAuthThan(&first_meta));
}

test "Codex local discovery and warm sessions recognize non-OAuth login files without exposing credentials" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    defer a.free(root);
    var env = Env.init(a);
    defer env.deinit();
    try env.put("CODEX_HOME", root);
    const Case = struct { raw: []const u8, method: []const u8 };
    var last: u64 = 0;
    for ([_]Case{
        .{ .raw = "{\"auth_mode\":\"personalAccessToken\",\"personal_access_token\":\"fixture-A\"}", .method = "personal_access_token" },
        .{ .raw = "{\"auth_mode\":\"personalAccessToken\",\"personal_access_token\":\"fixture-B\"}", .method = "personal_access_token" },
        .{ .raw = "{\"agent_identity\":\"fixture-jwt\",\"auth_mode\":\"agentIdentity\"}", .method = "agent_identity" },
        .{ .raw = "{\"auth_mode\":\"agentIdentity\",\"agent_identity\":{\"agent_runtime_id\":\"r\",\"agent_private_key\":\"fixture-private\"}}", .method = "agent_identity" },
        .{ .raw = "{\"bedrock_api_key\":{\"api_key\":\"fixture-A\",\"region\":\"us-east-1\"}}", .method = "bedrock_api_key" },
        .{ .raw = "{\"bedrock_access_keys\":{\"access_key_id\":\"fixture-id\",\"secret_access_key\":\"fixture-private\"}}", .method = "bedrock_access_keys" },
        .{ .raw = "{\"personal_access_token\":\"fixture-C\"}", .method = "personal_access_token" },
        .{ .raw = "{\"auth_mode\":\"apikey\",\"OPENAI_API_KEY\":\"fixture-key\"}", .method = "api_key" },
    }) |case| {
        try tmp.dir.writeFile(t.io, .{ .sub_path = "auth.json", .data = case.raw });
        var result = try auth.probeRuntimeStatusAlloc(a, "codex", "", &env, null, root, 0, false, null);
        defer result.deinit(a);
        try t.expect(result.account.?.isUsable());
        try t.expectEqualStrings(case.method, result.account.?.auth_method);
        const status = try result.account.?.toJsonAlloc(a);
        defer a.free(status);
        try t.expect(std.mem.indexOf(u8, status, "fixture-") == null);
        const fp = authIdentityFingerprint(a, t.io, &env);
        try t.expect(fp != last);
        last = fp;
    }
    for ([_][]const u8{
        "{\"personal_access_token\":\"  \"}",
        "{\"auth_mode\":\"agentIdentity\",\"agent_identity\":{\"agent_runtime_id\":\"r\"}}",
        "{\"bedrock_access_keys\":{\"access_key_id\":\"fixture-id\"}}",
        "{\"bedrock_api_key\":{\"api_key\":\"fixture-key\"}}",
        "{\"auth_mode\":\"personalAccessToken\",\"OPENAI_API_KEY\":\"fixture-key\"}",
    }) |raw| {
        var invalid = try auth.parseCodexAuthJsonAlloc(a, raw);
        defer if (invalid) |*account| account.deinit(a);
        try t.expect(invalid == null);
    }
}

test "Codex OAuth refresh preserves host session metadata and other saved accounts" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    defer a.free(root);
    var env = Env.init(a);
    defer env.deinit();
    try env.put("CODEX_HOME", root);
    const host =
        \\{"tokens":{"account_id":"a","access_token":"x","refresh_token":"r1"},"last_refresh":"2026-12-20T00:00:00Z","session":{"workspaces":[{"account_id":"a","name":"current"}]},"other_sessions":[{"tokens":{"account_id":"b","access_token":"saved"}}]}
    ;
    const refreshed =
        \\{"tokens":{"account_id":"a","access_token":"y","refresh_token":"r2"},"last_refresh":"2026-12-21T00:00:00Z","other_sessions":[]}
    ;
    try tmp.dir.writeFile(t.io, .{ .sub_path = "auth.json", .data = host });
    var probe = try openProfileDir(t.io, root, .probe, true);
    defer probe.close(t.io);
    try probe.writeFile(t.io, .{ .sub_path = "auth.json", .data = refreshed });
    syncBack(a, t.io, root, .probe, &env);
    var buf: [1024]u8 = undefined;
    const after = try tmp.dir.readFile(t.io, "auth.json", &buf);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, after, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try t.expectEqualStrings("r2", obj.get("tokens").?.object.get("refresh_token").?.string);
    try t.expectEqualStrings("2026-12-21T00:00:00Z", obj.get("last_refresh").?.string);
    try t.expect(obj.contains("session"));
    try t.expectEqualStrings("current", obj.get("session").?.object.get("workspaces").?.array.items[0].object.get("name").?.string);
    try t.expectEqual(1, obj.get("other_sessions").?.array.items.len);
    try t.expectEqualStrings("saved", obj.get("other_sessions").?.array.items[0].object.get("tokens").?.object.get("access_token").?.string);
}

test "Codex preserves a pending refresh through host lock contention and a stale reverse sync" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    defer a.free(root);
    var env = Env.init(a);
    defer env.deinit();
    try env.put("CODEX_HOME", root);
    const old =
        \\{"tokens":{"account_id":"acct","access_token":"a1","refresh_token":"r1"},"last_refresh":"2026-12-20T00:00:00Z"}
    ;
    const newer =
        \\{"tokens":{"account_id":"acct","access_token":"a2","refresh_token":"r2"},"last_refresh":"2026-12-21T00:00:00Z"}
    ;
    try tmp.dir.writeFile(t.io, .{ .sub_path = "auth.json", .data = old });
    var probe = try openProfileDir(t.io, root, .probe, true);
    defer probe.close(t.io);
    try probe.writeFile(t.io, .{ .sub_path = "auth.json", .data = newer });
    var buf: [512]u8 = undefined;
    {
        const guard = try lockAuthFile(t.io, tmp.dir, "auth.json");
        defer guard.close(t.io);
        try t.expectError(error.WouldBlock, prepare(a, t.io, root, .probe, &env));
        syncBack(a, t.io, root, .probe, &env);
        try t.expectEqualStrings(old, try tmp.dir.readFile(t.io, "auth.json", &buf));
        try t.expectEqualStrings(newer, try probe.readFile(t.io, "auth.json", &buf));
    }
    // Model worker read the old host just before an auth child committed.
    const host = try tmp.dir.realPathFileAlloc(t.io, "auth.json", a);
    defer a.free(host);
    var meta = parseAuthMetaAlloc(a, old);
    defer meta.deinit(a);
    try t.expectError(error.CodexAuthRefreshPending, syncProfileDirFromHostLocked(a, t.io, probe, .probe, host, old, &meta));
    // A pending newer token or an external lock is not a failed sign-in.
    try syncAfterHostAuthChange(a, t.io, root, &env, false);
    {
        const guard = try lockAuthFile(t.io, probe, "auth.json");
        defer guard.close(t.io);
        try syncAfterHostAuthChange(a, t.io, root, &env, false);
    }
    try t.expectEqualStrings(newer, try probe.readFile(t.io, "auth.json", &buf));
    syncBack(a, t.io, root, .probe, &env);
    try t.expectEqualStrings(newer, try tmp.dir.readFile(t.io, "auth.json", &buf));
    try t.expectEqualStrings(newer, try probe.readFile(t.io, "auth.json", &buf));
}

test "Codex preserves an older private login and retries failed cleanup without abandoning other profiles" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    defer a.free(root);
    var env = Env.init(a);
    defer env.deinit();
    try env.put("CODEX_HOME", root);
    const host =
        \\{"tokens":{"account_id":"one","access_token":"host"},"last_refresh":"2026-12-21T00:00:00Z"}
    ;
    const private =
        \\{"tokens":{"account_id":"two","access_token":"local"},"last_refresh":"2026-12-20T00:00:00Z"}
    ;
    try tmp.dir.writeFile(t.io, .{ .sub_path = "auth.json", .data = host });
    var cli = try openProfileDir(t.io, root, .cli, true);
    defer cli.close(t.io);
    try cli.writeFile(t.io, .{ .sub_path = "auth.json", .data = private });
    try syncAfterHostAuthChange(a, t.io, root, &env, false);
    var buf: [512]u8 = undefined;
    try t.expectEqualStrings(private, try cli.readFile(t.io, "auth.json", &buf));
    try t.expectError(error.CodexLogoutNotConfirmed, syncAfterHostAuthChange(a, t.io, root, &env, true));
    try t.expectEqualStrings(host, try tmp.dir.readFile(t.io, "auth.json", &buf));
    try tmp.dir.deleteFile(t.io, "auth.json");
    var home = try openProfileDir(t.io, root, .home, true);
    defer home.close(t.io);
    try writeSyncMarker(t.io, home, 1);
    try home.createDirPath(t.io, "auth.json");
    var probe = try openProfileDir(t.io, root, .probe, true);
    defer probe.close(t.io);
    try probe.writeFile(t.io, .{ .sub_path = "auth.json", .data = host });
    try t.expectError(error.UnsafeCodexProfile, syncAfterHostAuthChange(a, t.io, root, &env, true));
    try t.expect(hasSyncMarker(t.io, home));
    try t.expectError(error.FileNotFound, probe.access(t.io, "auth.json", .{}));
    try t.expectEqualStrings(private, try cli.readFile(t.io, "auth.json", &buf));
    try home.deleteDir(t.io, "auth.json");
    try home.writeFile(t.io, .{ .sub_path = "auth.json", .data = host });
    try syncAfterHostAuthChange(a, t.io, root, &env, true);
    try t.expectError(error.FileNotFound, home.access(t.io, "auth.json", .{}));
    try t.expect(!hasSyncMarker(t.io, home));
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
    try syncAfterHostAuthChange(a, t.io, root, &env, false);
    const home_switched = try tmp.dir.readFileAlloc(t.io, "runtime-profiles/codex/home/auth.json", a, .limited(4096));
    defer a.free(home_switched);
    try t.expectEqualStrings(switched_host, home_switched);

    // 5. Host logout removes synced profile auth files cleanly.
    try tmp.dir.deleteFile(t.io, ".codex/auth.json");
    try syncAfterHostAuthChange(a, t.io, root, &env, true);
    try t.expectError(error.FileNotFound, tmp.dir.access(t.io, "runtime-profiles/codex/home/auth.json", .{}));
    try t.expectError(error.FileNotFound, tmp.dir.access(t.io, "runtime-profiles/codex/probe/auth.json", .{}));
}
