//! The hidden `kephal sandbox-landlock` helper (Go internal/sandbox/landlock_linux.go
//! RunLandlockHelper). The Landlock backend launches
//!
//!     kephal sandbox-landlock [--ro P] [--rw P] [--hide P] [--no-net] [--chdir D] -- CMD ARGS...
//!
//! The helper restricts itself with a Landlock ruleset and then execs CMD, so CMD
//! inherits the ruleset. Read access covers the whole file system except the
//! hidden paths. Write access covers /tmp, /var/tmp, /dev, /proc and the --rw paths.
//! Exit codes: 125 usage error, 126 Landlock or chdir failure, 127 exec failure.
const std = @import("std");
const builtin = @import("builtin");

const Allocator = std.mem.Allocator;

/// The CLI mode word (Go LandlockHelperMode).
pub const helper_mode = "sandbox-landlock";

// Landlock access bits (linux/landlock.h).
const fs_execute: u64 = 1 << 0;
const fs_write_file: u64 = 1 << 1;
const fs_read_file: u64 = 1 << 2;
const fs_read_dir: u64 = 1 << 3;
const fs_remove_dir: u64 = 1 << 4;
const fs_remove_file: u64 = 1 << 5;
const fs_make_char: u64 = 1 << 6;
const fs_make_dir: u64 = 1 << 7;
const fs_make_reg: u64 = 1 << 8;
const fs_make_sock: u64 = 1 << 9;
const fs_make_fifo: u64 = 1 << 10;
const fs_make_block: u64 = 1 << 11;
const fs_make_sym: u64 = 1 << 12;
const fs_refer: u64 = 1 << 13;
const fs_truncate: u64 = 1 << 14;
const fs_ioctl_dev: u64 = 1 << 15;
const net_bind_tcp: u64 = 1 << 0;
const net_connect_tcp: u64 = 1 << 1;
const create_ruleset_version: usize = 1 << 0;
const rule_path_beneath: usize = 1;

const ll_read: u64 = fs_execute | fs_read_file | fs_read_dir;
const ll_file_only: u64 = fs_execute | fs_write_file | fs_read_file | fs_truncate | fs_ioctl_dev;

const RulesetAttr = extern struct { handled_access_fs: u64, handled_access_net: u64 };
const PathBeneathAttr = extern struct { allowed_access: u64 align(1), parent_fd: i32 align(1) };

/// Parsed helper arguments.
pub const Args = struct {
    ro: []const []const u8 = &.{},
    rw: []const []const u8 = &.{},
    hide: []const []const u8 = &.{},
    no_net: bool = false,
    chdir: []const u8 = "",
    cmd: []const []const u8 = &.{},
};

pub const ParseError = error{ MissingValue, UnknownFlag, MissingCommand, OutOfMemory };

/// Parse the helper arguments (the words after "sandbox-landlock"). `msg` receives the
/// usage error text.
pub fn parseArgs(a: Allocator, args: []const []const u8, msg: *[]const u8) ParseError!Args {
    var ro: std.ArrayList([]const u8) = .empty;
    var rw: std.ArrayList([]const u8) = .empty;
    var hide: std.ArrayList([]const u8) = .empty;
    var out: Args = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const f = args[i];
        if (eql(f, "--ro") or eql(f, "--rw") or eql(f, "--hide") or eql(f, "--chdir")) {
            if (i + 1 >= args.len) {
                msg.* = try std.fmt.allocPrint(a, "sandbox-landlock: {s} needs a value", .{f});
                return error.MissingValue;
            }
            const v = args[i + 1];
            if (eql(f, "--ro")) try ro.append(a, v) else if (eql(f, "--rw")) try rw.append(a, v) else if (eql(f, "--hide")) try hide.append(a, v) else out.chdir = v;
            i += 1;
        } else if (eql(f, "--no-net")) {
            out.no_net = true;
        } else if (eql(f, "--")) {
            i += 1;
            break;
        } else {
            msg.* = try std.fmt.allocPrint(a, "sandbox-landlock: unknown flag \"{s}\"", .{f});
            return error.UnknownFlag;
        }
    }
    if (i >= args.len) {
        msg.* = "sandbox-landlock: missing command after --";
        return error.MissingCommand;
    }
    out.cmd = args[i..];
    out.ro = ro.items;
    out.rw = rw.items;
    out.hide = hide.items;
    return out;
}

fn eql(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}

/// The Landlock ABI version of the running kernel; 0 when Landlock is missing.
pub fn abiVersion() u32 {
    if (builtin.os.tag != .linux) return 0;
    const linux = std.os.linux;
    const r = linux.syscall3(.landlock_create_ruleset, 0, 0, create_ruleset_version);
    if (linux.errno(r) != .SUCCESS) return 0;
    return @intCast(r);
}

/// Go llHandled: the file-system access rights this ABI can restrict.
pub fn handledAccess(abi: u32) u64 {
    var h: u64 = fs_execute | fs_write_file | fs_read_file | fs_read_dir | fs_remove_dir | fs_remove_file |
        fs_make_char | fs_make_dir | fs_make_reg | fs_make_sock | fs_make_fifo | fs_make_block | fs_make_sym;
    if (abi >= 2) h |= fs_refer;
    if (abi >= 3) h |= fs_truncate;
    if (abi >= 5) h |= fs_ioctl_dev;
    return h;
}

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

/// Go readRootsExcept: directories that together grant read access to the whole
/// file system except the hidden paths. For each hidden path, every sibling along
/// its ancestry is listed instead of the ancestor itself.
pub fn readRootsExcept(a: Allocator, hidden: []const []const u8) ![]const []const u8 {
    var hide: std.ArrayList([]const u8) = .empty;
    for (hidden) |h| {
        if (h.len == 0 or !std.fs.path.isAbsolute(h)) continue;
        const c = try std.fs.path.resolvePosix(a, &.{h});
        if (!eql(c, "/")) try hide.append(a, c);
    }
    var out: std.ArrayList([]const u8) = .empty;
    if (hide.items.len == 0) {
        try out.append(a, "/");
        return out.items;
    }
    try walkRoots(a, "/", hide.items, &out);
    return out.items;
}

fn walkRoots(a: Allocator, dir: []const u8, hide: []const []const u8, out: *std.ArrayList([]const u8)) !void {
    var d = std.Io.Dir.cwd().openDir(io(), dir, .{ .iterate = true }) catch return;
    defer d.close(io());
    var names: std.ArrayList([]const u8) = .empty;
    var it = d.iterate();
    while (it.next(io()) catch null) |ent| try names.append(a, try a.dupe(u8, ent.name));
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lt);
    for (names.items) |name| {
        const p = try std.fs.path.join(a, &.{ dir, name });
        var hidden = false;
        var ancestor = false;
        for (hide) |h| {
            if (eql(h, p)) hidden = true;
            if (h.len > p.len and std.mem.startsWith(u8, h, p) and h[p.len] == '/') ancestor = true;
        }
        if (hidden) continue;
        if (ancestor) {
            try walkRoots(a, p, hide, out);
            continue;
        }
        try out.append(a, p);
    }
}

pub const ApplyError = error{ Unsupported, CreateRuleset, AddRule, NoNewPrivs, RestrictSelf, OutOfMemory };

/// Go applyLandlock: restrict the calling thread. On failure `msg` names the step.
pub fn apply(a: Allocator, args: Args, msg: *[]const u8) ApplyError!void {
    if (builtin.os.tag != .linux) {
        msg.* = "Landlock is only available on Linux";
        return error.Unsupported;
    }
    const linux = std.os.linux;
    const abi = abiVersion();
    if (abi < 1) {
        msg.* = "landlock is not supported by this kernel";
        return error.Unsupported;
    }
    const handled = handledAccess(abi);
    var attr: RulesetAttr = .{ .handled_access_fs = handled, .handled_access_net = 0 };
    if (args.no_net and abi >= 4) attr.handled_access_net = net_bind_tcp | net_connect_tcp;
    // ABI < 4 kernels know only the first field; they accept the bigger struct when
    // the extra bytes are zero.
    const size: usize = if (attr.handled_access_net != 0) @sizeOf(RulesetAttr) else @sizeOf(u64);
    const rc = linux.syscall3(.landlock_create_ruleset, @intFromPtr(&attr), size, 0);
    if (linux.errno(rc) != .SUCCESS) {
        msg.* = std.fmt.allocPrint(a, "landlock_create_ruleset: {s}", .{@tagName(linux.errno(rc))}) catch "landlock_create_ruleset failed";
        return error.CreateRuleset;
    }
    const fd: i32 = @intCast(rc);
    defer _ = linux.close(fd);

    const roots = try readRootsExcept(a, args.hide);
    for (roots) |r| try addRule(a, fd, r, ll_read, handled, msg);
    const dev_rw = handled & ~(fs_make_block | fs_make_char);
    for ([_][]const u8{ "/tmp", "/var/tmp", "/dev", "/proc" }) |p| try addRule(a, fd, p, dev_rw, handled, msg);
    for (args.ro) |p| try addRule(a, fd, p, ll_read, handled, msg);
    for (args.rw) |p| try addRule(a, fd, p, dev_rw, handled, msg);

    const PR_SET_NO_NEW_PRIVS = 38;
    const pr = linux.prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0);
    if (linux.errno(pr) != .SUCCESS) {
        msg.* = std.fmt.allocPrint(a, "no_new_privs: {s}", .{@tagName(linux.errno(pr))}) catch "no_new_privs failed";
        return error.NoNewPrivs;
    }
    const rs = linux.syscall2(.landlock_restrict_self, @as(usize, @intCast(fd)), 0);
    if (linux.errno(rs) != .SUCCESS) {
        msg.* = std.fmt.allocPrint(a, "landlock_restrict_self: {s}", .{@tagName(linux.errno(rs))}) catch "landlock_restrict_self failed";
        return error.RestrictSelf;
    }
}

/// Allow `access` beneath `path`. A missing path is skipped (optional path).
fn addRule(a: Allocator, ruleset: i32, path: []const u8, access: u64, handled: u64, msg: *[]const u8) ApplyError!void {
    const linux = std.os.linux;
    const z = try a.dupeSentinel(u8, path, 0);
    defer a.free(z);
    const o = linux.open(z.ptr, .{ .PATH = true, .CLOEXEC = true }, 0);
    if (linux.errno(o) != .SUCCESS) return;
    const f: i32 = @intCast(o);
    defer _ = linux.close(f);
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(f, "", linux.AT.EMPTY_PATH, .{ .TYPE = true }, &st)) != .SUCCESS) return;
    var acc = access & handled;
    if (st.mode & linux.S.IFMT != linux.S.IFDIR) acc &= ll_file_only;
    var rule: PathBeneathAttr = .{ .allowed_access = acc, .parent_fd = f };
    const r = linux.syscall4(.landlock_add_rule, @as(usize, @intCast(ruleset)), rule_path_beneath, @intFromPtr(&rule), 0);
    if (linux.errno(r) != .SUCCESS) {
        msg.* = std.fmt.allocPrint(a, "landlock_add_rule {s}: {s}", .{ path, @tagName(linux.errno(r)) }) catch "landlock_add_rule failed";
        return error.AddRule;
    }
}

/// Run the helper (Go RunLandlockHelper). `args` are the words after "sandbox-landlock".
/// Returns the exit code when the exec does not happen.
pub fn run(a: Allocator, proc_io: std.Io, environ: *const std.process.Environ.Map, args: []const []const u8) u8 {
    var msg: []const u8 = "";
    const parsed = parseArgs(a, args, &msg) catch {
        printErr(msg);
        return 125;
    };
    apply(a, parsed, &msg) catch {
        printErr(std.fmt.allocPrint(a, "sandbox-landlock: {s}", .{msg}) catch msg);
        return 126;
    };
    if (parsed.chdir.len > 0) {
        const z = a.dupeSentinel(u8, parsed.chdir, 0) catch return 126;
        const linux = std.os.linux;
        const rc = linux.chdir(z.ptr);
        if (linux.errno(rc) != .SUCCESS) {
            printErr(std.fmt.allocPrint(a, "sandbox-landlock: chdir {s}: {s}", .{ parsed.chdir, @tagName(linux.errno(rc)) }) catch "sandbox-landlock: chdir failed");
            return 126;
        }
    }
    // Exec from this thread: Landlock and no_new_privs apply to the calling thread
    // and pass to the new program image. A bare name is looked up in PATH.
    const err = std.process.replace(proc_io, .{ .argv = parsed.cmd, .environ_map = environ });
    printErr(std.fmt.allocPrint(a, "sandbox-landlock: exec {s}: {s}", .{ parsed.cmd[0], @errorName(err) }) catch "sandbox-landlock: exec failed");
    return 127;
}

fn printErr(s: []const u8) void {
    var buf: [512]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "{s}\n", .{s}) catch s;
    std.Io.File.stderr().writeStreamingAll(io(), line) catch {};
}


// -- tests ------------------------------------------------------------------

test "landlock helper: parse flags like Go RunLandlockHelper" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var msg: []const u8 = "";
    const p = try parseArgs(a, &.{ "--ro", "/r", "--rw", "/w", "--hide", "/h", "--no-net", "--chdir", "/w", "--", "/bin/sh", "-c", "x" }, &msg);
    try std.testing.expectEqualStrings("/r", p.ro[0]);
    try std.testing.expectEqualStrings("/w", p.rw[0]);
    try std.testing.expectEqualStrings("/h", p.hide[0]);
    try std.testing.expect(p.no_net);
    try std.testing.expectEqualStrings("/w", p.chdir);
    try std.testing.expectEqual(@as(usize, 3), p.cmd.len);
    try std.testing.expectEqualStrings("/bin/sh", p.cmd[0]);

    // A bare command without "--" is the command (Go: the default case ends flags only for "--").
    try std.testing.expectError(error.UnknownFlag, parseArgs(a, &.{"--bogus"}, &msg));
    try std.testing.expect(std.mem.indexOf(u8, msg, "unknown flag") != null);
    try std.testing.expectError(error.MissingValue, parseArgs(a, &.{"--ro"}, &msg));
    try std.testing.expect(std.mem.indexOf(u8, msg, "--ro needs a value") != null);
    try std.testing.expectError(error.MissingCommand, parseArgs(a, &.{ "--rw", "/w", "--" }, &msg));
    try std.testing.expectError(error.MissingCommand, parseArgs(a, &.{}, &msg));
}

test "landlock helper: handled rights grow with the ABI" {
    const v1 = handledAccess(1);
    try std.testing.expect(v1 & fs_write_file != 0);
    try std.testing.expect(v1 & fs_refer == 0);
    try std.testing.expect(v1 & fs_truncate == 0);
    try std.testing.expect(handledAccess(2) & fs_refer != 0);
    try std.testing.expect(handledAccess(3) & fs_truncate != 0);
    try std.testing.expect(handledAccess(4) & fs_ioctl_dev == 0);
    try std.testing.expect(handledAccess(5) & fs_ioctl_dev != 0);
}

test "landlock helper: read roots list every sibling along the hidden path" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // No hidden path: the whole file system.
    const all = try readRootsExcept(a, &.{});
    try std.testing.expectEqual(@as(usize, 1), all.len);
    try std.testing.expectEqualStrings("/", all[0]);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io(), "home/secret");
    try tmp.dir.createDirPath(io(), "home/work");
    try tmp.dir.writeFile(io(), .{ .sub_path = "home/notes", .data = "x" });
    const root = try tmp.dir.realPathFileAlloc(io(), ".", a);
    const hidden = try std.fs.path.join(a, &.{ root, "home", "secret" });
    const roots = try readRootsExcept(a, &.{hidden});
    for (roots) |r| {
        // Neither the hidden path, a path below it nor one of its ancestors is granted.
        try std.testing.expect(!std.mem.startsWith(u8, r, hidden));
        try std.testing.expect(!std.mem.eql(u8, r, "/"));
        try std.testing.expect(!(hidden.len > r.len and std.mem.startsWith(u8, hidden, r) and hidden[r.len] == '/'));
    }
    // The siblings of the hidden path stay readable.
    for ([_][]const u8{ "work", "notes" }) |name| {
        const want = try std.fs.path.join(a, &.{ root, "home", name });
        var found = false;
        for (roots) |r| if (std.mem.eql(u8, r, want)) {
            found = true;
        };
        try std.testing.expect(found);
    }
}

test "landlock helper: unsupported kernel or OS reports a clear message" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    if (builtin.os.tag != .linux or abiVersion() == 0) {
        var msg: []const u8 = "";
        try std.testing.expectError(error.Unsupported, apply(arena.allocator(), .{ .cmd = &.{"/bin/true"} }, &msg));
        try std.testing.expect(std.mem.indexOf(u8, msg, "Landlock") != null or std.mem.indexOf(u8, msg, "landlock") != null);
        return;
    }
    // A kernel with Landlock: the real restriction runs in the kephal binary
    // (cli/sandbox_e2e_test.zig); applying it here would restrict the test runner.
    try std.testing.expect(abiVersion() >= 1);
}
