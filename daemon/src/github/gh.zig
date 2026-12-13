//! gh CLI runner and repository detection for the GitHub panel and board sync.
//! The daemon uses the login of the user's own gh CLI (gh auth login). It does
//! not store a GitHub token. Every command runs without a terminal or prompt.
const std = @import("std");
const builtin = @import("builtin");
const discover = @import("../runtime/discover.zig");
const workspace = @import("../workspace/workspace.zig");
const Allocator = std.mem.Allocator;
const is_windows = builtin.os.tag == .windows;

/// Tests point this at a fake gh script.
pub var bin_override: ?[]const u8 = null;

/// Environment that stops gh and git from opening prompts, pagers or spinners.
const silent_env = [_][2][]const u8{
    .{ "GH_PROMPT_DISABLED", "1" },
    .{ "GH_NO_UPDATE_NOTIFIER", "1" },
    .{ "GH_SPINNER_DISABLED", "1" },
    .{ "GH_PAGER", "" },
    .{ "PAGER", "" },
    .{ "NO_COLOR", "1" },
    .{ "CLICOLOR", "0" },
    .{ "TERM", "dumb" },
    .{ "GIT_TERMINAL_PROMPT", "0" },
    .{ "GIT_OPTIONAL_LOCKS", "0" },
    .{ "GCM_INTERACTIVE", "never" },
    .{ "GIT_ASKPASS", "" },
    .{ "SSH_ASKPASS", "" },
    .{ "SSH_ASKPASS_REQUIRE", "never" },
};

/// Finds the gh executable: PATH, the agent CLI folders, then the usual gh install folders.
/// Returns null when gh is not installed.
pub fn resolveBinAlloc(a: Allocator) !?[]u8 {
    if (bin_override) |p| return try a.dupe(u8, p);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();
    var env = try discover.Env.initProcess(ar);
    const found = try discover.searchDirsAlloc(ar, &env);
    var dirs: std.ArrayList([]const u8) = .empty;
    for (found) |d| try dirs.append(ar, d);
    if (is_windows) {
        if (env.get("ProgramFiles")) |pf| try dirs.append(ar, try std.fs.path.join(ar, &.{ pf, "GitHub CLI" }));
        if (env.get("ProgramFiles(x86)")) |pf| try dirs.append(ar, try std.fs.path.join(ar, &.{ pf, "GitHub CLI" }));
        if (env.get("LOCALAPPDATA")) |la| try dirs.append(ar, try std.fs.path.join(ar, &.{ la, "Programs", "GitHub CLI" }));
    } else {
        try dirs.appendSlice(ar, &.{ "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin" });
        if (env.get("HOME")) |home| {
            try dirs.append(ar, try std.fs.path.join(ar, &.{ home, ".local", "bin" }));
            try dirs.append(ar, try std.fs.path.join(ar, &.{ home, "bin" }));
        }
    }
    const bin = (try discover.resolveInDirsAlloc(ar, "gh", dirs.items, env.get("PATHEXT"))) orelse return null;
    // A .cmd or .bat shim runs through cmd.exe, which expands user text in the arguments.
    if (is_windows and !std.ascii.eqlIgnoreCase(std.fs.path.extension(bin), ".exe")) return null;
    return try a.dupe(u8, bin);
}

pub fn available(a: Allocator) bool {
    const bin = resolveBinAlloc(a) catch return false;
    if (bin) |b| a.free(b);
    return bin != null;
}

pub const Output = struct {
    ok: bool,
    stdout: []u8,
    stderr: []u8,

    pub fn deinit(self: Output, a: Allocator) void {
        a.free(self.stdout);
        a.free(self.stderr);
    }

    /// The first part of stderr, for an error report.
    pub fn errText(self: Output) []const u8 {
        const t = std.mem.trim(u8, self.stderr, " \t\r\n");
        return t[0..@min(t.len, 2000)];
    }
};

/// Runs gh with args in cwd. Kills gh and returns error.GhTimeout after timeout_ms.
pub fn run(a: Allocator, bin: []const u8, cwd: []const u8, args: []const []const u8, timeout_ms: i64) !Output {
    var env = try discover.childEnvAlloc(a);
    defer env.deinit();
    for (silent_env) |kv| try env.put(kv[0], kv[1]);
    const argv = try a.alloc([]const u8, args.len + 1);
    defer a.free(argv);
    argv[0] = bin;
    @memcpy(argv[1..], args);

    var threaded = std.Io.Threaded.init(a, .{ .environ = workspace.processEnviron() });
    defer threaded.deinit();
    const io = threaded.io();
    const timeout: std.Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(timeout_ms), .clock = .awake } };
    const res = std.process.run(a, io, .{
        .argv = argv,
        .cwd = if (cwd.len > 0) .{ .path = cwd } else .inherit,
        .environ_map = &env,
        .stdout_limit = .limited(16 << 20),
        .stderr_limit = .limited(1 << 20),
        .timeout = timeout.toDeadline(io),
        .create_no_window = true,
    }) catch |err| return switch (err) {
        error.Timeout => error.GhTimeout,
        else => err,
    };
    const ok = switch (res.term) {
        .exited => |c| c == 0,
        else => false,
    };
    return .{ .ok = ok, .stdout = res.stdout, .stderr = res.stderr };
}

/// True when gh failed because the user is not logged in.
pub fn isAuthError(stderr: []const u8) bool {
    const needles = [_][]const u8{ "gh auth login", "not logged into", "authentication", "bad credentials", "http 401" };
    for (needles) |n| {
        if (std.ascii.findIgnoreCase(stderr, n) != null) return true;
    }
    return false;
}

/// Returns "owner/repo" for a GitHub remote URL or a bare "owner/repo", else "".
/// The result is a slice of remote.
pub fn parseSlug(remote: []const u8) []const u8 {
    var r = std.mem.trim(u8, remote, " \t\r\n");
    if (std.mem.endsWith(u8, r, ".git")) r = r[0 .. r.len - 4];
    const prefixes = [_][]const u8{ "https://github.com/", "http://github.com/", "ssh://git@github.com/", "git@github.com:" };
    for (prefixes) |p| {
        if (std.mem.startsWith(u8, r, p)) return firstTwoSegments(std.mem.trim(u8, r[p.len..], "/"));
    }
    if (std.mem.indexOfAny(u8, r, ": ") != null) return "";
    const t = std.mem.trim(u8, r, "/");
    if (std.mem.count(u8, t, "/") != 1) return "";
    return firstTwoSegments(t);
}

fn firstTwoSegments(rest: []const u8) []const u8 {
    const s1 = std.mem.indexOfScalar(u8, rest, '/') orelse return "";
    if (s1 == 0) return "";
    const after = rest[s1 + 1 ..];
    const s2 = std.mem.indexOfScalar(u8, after, '/') orelse after.len;
    if (s2 == 0) return "";
    return rest[0 .. s1 + 1 + s2];
}

pub const Detected = struct {
    slug: []const u8 = "",
    branch: []const u8 = "",
};

/// Reads the GitHub slug (origin, then upstream, then any GitHub remote) and the
/// current branch of the git checkout in dir. Allocates both strings with a.
pub fn detectAlloc(a: Allocator, dir: []const u8) !Detected {
    var out: Detected = .{};
    if (std.mem.trim(u8, dir, " \t\r\n").len == 0) return out;
    for ([_][]const u8{ "origin", "upstream" }) |remote| {
        if (gitOutputAlloc(a, dir, &.{ "git", "remote", "get-url", remote })) |url| {
            defer a.free(url);
            const s = parseSlug(url);
            if (s.len > 0) {
                out.slug = try a.dupe(u8, s);
                break;
            }
        }
    }
    if (out.slug.len == 0) {
        if (gitOutputAlloc(a, dir, &.{ "git", "remote", "-v" })) |list| {
            defer a.free(list);
            var lines = std.mem.splitScalar(u8, list, '\n');
            while (lines.next()) |line| {
                var fields = std.mem.tokenizeAny(u8, line, " \t\r");
                _ = fields.next() orelse continue;
                const url = fields.next() orelse continue;
                const s = parseSlug(url);
                if (s.len > 0) {
                    out.slug = try a.dupe(u8, s);
                    break;
                }
            }
        }
    }
    // symbolic-ref also names an unborn branch and prints nothing for a detached HEAD.
    if (gitOutputAlloc(a, dir, &.{ "git", "symbolic-ref", "--short", "-q", "HEAD" })) |b| {
        defer a.free(b);
        const t = std.mem.trim(u8, b, " \t\r\n");
        if (t.len > 0) out.branch = try a.dupe(u8, t);
    }
    return out;
}

fn gitOutputAlloc(a: Allocator, dir: []const u8, argv: []const []const u8) ?[]u8 {
    const res = workspace.runCommand(a, dir, argv) catch return null;
    a.free(res.stderr);
    if (res.exit_code != 0) {
        a.free(res.stdout);
        return null;
    }
    return res.stdout;
}

test "parseSlug reads GitHub remotes and bare slugs" {
    const t = std.testing;
    try t.expectEqualStrings("acme/kephal", parseSlug("https://github.com/acme/kephal.git\n"));
    try t.expectEqualStrings("acme/kephal", parseSlug("git@github.com:acme/kephal.git"));
    try t.expectEqualStrings("acme/kephal", parseSlug("ssh://git@github.com/acme/kephal"));
    try t.expectEqualStrings("acme/kephal", parseSlug("http://github.com/acme/kephal/tree/main"));
    try t.expectEqualStrings("acme/kephal", parseSlug(" acme/kephal "));
    try t.expectEqualStrings("", parseSlug("https://gitlab.com/acme/kephal.git"));
    try t.expectEqualStrings("", parseSlug("git@github.com:acme"));
    try t.expectEqualStrings("", parseSlug("a/b/c"));
    try t.expectEqualStrings("", parseSlug("https://github.com/acme//kephal"));
}

test "isAuthError matches gh login failures" {
    try std.testing.expect(isAuthError("To get started with GitHub CLI, please run:  gh auth login"));
    try std.testing.expect(isAuthError("HTTP 401: Bad credentials"));
    try std.testing.expect(!isAuthError("HTTP 404: Not Found"));
}
