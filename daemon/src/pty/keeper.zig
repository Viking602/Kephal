//! PTY keeper: the parent process of the program in a CLI terminal tab.
//!
//! The daemon used to own the PTY master of every terminal tab. When the daemon
//! stopped (a crash, an update, a restart), the kernel closed the last master
//! and sent SIGHUP to the program, so an agent session in the tab was lost.
//!
//! Now the daemon forks a small keeper for the primary pane of each CLI tab
//! (`kephal pty-keeper`). The keeper is the parent of the program and keeps a
//! copy of the PTY master. It listens on a Unix socket. Each client that
//! connects gets the line "K1 <pid>\n" with the master in SCM_RIGHTS, and the
//! line "X <code>\n" when the program exits. A daemon that starts after a
//! restart reads the tab records in <data_dir>/pty-keepers, connects to each
//! keeper and takes the terminal back (PtyManager.reclaimKeepers).
const std = @import("std");
const builtin = @import("builtin");

pub const supported = builtin.os.tag == .linux or builtin.os.tag == .macos;

/// Directory of the keeper sockets and tab records, under the data dir.
pub const dir_name = "pty-keepers";

const AF_UNIX: c_int = 1;
const SOCK_STREAM: c_int = 1;
const SOL_SOCKET: c_int = if (builtin.os.tag == .macos) 0xffff else 1;
const SCM_RIGHTS: c_int = 1;
const F_SETFD: c_int = 2;
const FD_CLOEXEC: c_int = 1;
const POLLIN: i16 = 0x001;
const WNOHANG: c_int = 1;
const SIG_IGN: usize = 1;
const SIGHUP: c_int = 1;
const SIGINT: c_int = 2;
const SIGPIPE: c_int = 13;

// The original daemon owns the keeper, and only the keeper can prove the
// program is still its child after the program gives up its controlling tty.
// Block both requests in the keeper fork before reporting the program pid.
// They remain pending across exec, even for a tab closed during startup.
const Stop = struct {
    var requests: std.atomic.Value(u8) = .init(0);

    fn mask(how: u32) void {
        var set = std.posix.sigemptyset();
        std.posix.sigaddset(&set, .USR1);
        std.posix.sigaddset(&set, .USR2);
        std.posix.sigprocmask(how, &set, null);
    }

    fn handle(sig: std.posix.SIG) callconv(.c) void {
        _ = requests.fetchOr(if (sig == .USR2) 2 else 1, .monotonic);
    }

    fn listenForStop() void {
        const act: std.posix.Sigaction = .{ .handler = .{ .handler = handle }, .mask = std.posix.sigemptyset(), .flags = 0 };
        std.posix.sigaction(.USR1, &act, null);
        std.posix.sigaction(.USR2, &act, null);
        mask(std.posix.SIG.UNBLOCK);
    }
};

pub fn blockStopRequests() void {
    Stop.mask(std.posix.SIG.BLOCK);
}

pub fn requestStop(keeper_pid: c_int, force: bool) void {
    _ = std.c.kill(keeper_pid, if (force) .USR2 else .USR1);
    if (force) _ = std.c.kill(keeper_pid, .CONT);
}

/// Call only after waitpid confirms a live direct child. A just-forked
/// program may not have created its own process group yet.
pub fn stopChild(pid: c_int, force: bool) void {
    if (force) {
        _ = std.c.kill(-pid, .KILL);
        _ = std.c.kill(pid, .KILL);
    } else {
        if (std.c.kill(-pid, .HUP) != 0) _ = std.c.kill(pid, .HUP);
        _ = std.c.kill(pid, .TERM);
    }
}

const SockAddrUn = if (builtin.os.tag == .macos) extern struct {
    len: u8 = 0,
    family: u8 = 0,
    path: [104]u8 = @splat(0),
} else extern struct {
    family: u16 = 0,
    path: [108]u8 = @splat(0),
};

const PollFd = extern struct { fd: c_int, events: i16, revents: i16 };

extern "c" fn socket(domain: c_int, kind: c_int, protocol: c_int) c_int;
extern "c" fn bind(fd: c_int, addr: *const anyopaque, len: u32) c_int;
extern "c" fn listen(fd: c_int, backlog: c_int) c_int;
extern "c" fn accept(fd: c_int, addr: ?*anyopaque, len: ?*u32) c_int;
extern "c" fn connect(fd: c_int, addr: *const anyopaque, len: u32) c_int;
extern "c" fn poll(fds: [*]PollFd, n: c_ulong, timeout: c_int) c_int;
extern "c" fn waitpid(pid: c_int, status: *c_int, options: c_int) c_int;
extern "c" fn fcntl(fd: c_int, cmd: c_int, ...) c_int;
extern "c" fn signal(sig: c_int, handler: usize) usize;
extern "c" fn chmod(path: [*:0]const u8, mode: c_uint) c_int;
extern "c" fn unlink(path: [*:0]const u8) c_int;
extern "c" fn read(fd: c_int, buf: [*]u8, n: usize) isize;
extern "c" fn write(fd: c_int, buf: [*]const u8, n: usize) isize;
extern "c" fn close(fd: c_int) c_int;

fn sockAddr(path: []const u8) !struct { addr: SockAddrUn, len: u32 } {
    var addr: SockAddrUn = .{};
    if (path.len >= addr.path.len) return error.PathTooLong;
    @memcpy(addr.path[0..path.len], path);
    addr.family = @intCast(AF_UNIX);
    const len: u32 = @intCast(@offsetOf(SockAddrUn, "path") + path.len + 1);
    if (builtin.os.tag == .macos) addr.len = @intCast(len);
    return .{ .addr = addr, .len = len };
}

const cmsg_align: usize = if (builtin.os.tag == .macos) 4 else @sizeOf(usize);
const CmsgHdr = std.c.cmsghdr;
const cmsg_data_off = std.mem.alignForward(usize, @sizeOf(CmsgHdr), cmsg_align);
const cmsg_space = std.mem.alignForward(usize, cmsg_data_off + @sizeOf(c_int), cmsg_align);

fn sendFd(sock: c_int, fd: c_int, payload: []const u8) bool {
    var cbuf: [cmsg_space]u8 align(@alignOf(CmsgHdr)) = @splat(0);
    const hdr: *CmsgHdr = @ptrCast(&cbuf);
    hdr.len = @intCast(cmsg_data_off + @sizeOf(c_int));
    hdr.level = SOL_SOCKET;
    hdr.type = SCM_RIGHTS;
    std.mem.writeInt(c_int, cbuf[cmsg_data_off..][0..@sizeOf(c_int)], fd, builtin.cpu.arch.endian());
    var iov = [_]std.posix.iovec_const{.{ .base = payload.ptr, .len = payload.len }};
    var msg: std.c.msghdr_const = std.mem.zeroes(std.c.msghdr_const);
    msg.iov = &iov;
    msg.iovlen = 1;
    msg.control = &cbuf;
    msg.controllen = @intCast(cbuf.len);
    return std.c.sendmsg(sock, &msg, 0) == @as(isize, @intCast(payload.len));
}

fn writeAll(fd: c_int, data: []const u8) void {
    var pos: usize = 0;
    while (pos < data.len) {
        const n = write(fd, data[pos..].ptr, data.len - pos);
        if (n <= 0) return;
        pos += @intCast(n);
    }
}

fn exitCode(status: c_int) u8 {
    const s: u32 = @bitCast(status);
    if (s & 0x7f == 0) return @truncate(s >> 8);
    return @truncate(128 + (s & 0x7f));
}

/// `kephal pty-keeper --sock <path> --pid <pid> --master-fd <fd>`. Runs until
/// the program exits and returns its exit code (128 + signal for a signal).
pub fn main(args: anytype) u8 {
    if (!supported) return 2;
    var sock_path: []const u8 = "";
    var pid: c_int = 0;
    var master: c_int = -1;
    var i: usize = 0;
    while (i + 1 < args.len) : (i += 2) {
        const v = args[i + 1];
        if (std.mem.eql(u8, args[i], "--sock")) sock_path = v else if (std.mem.eql(u8, args[i], "--pid")) pid = std.fmt.parseInt(c_int, v, 10) catch 0 else if (std.mem.eql(u8, args[i], "--master-fd")) master = std.fmt.parseInt(c_int, v, 10) catch -1;
    }
    if (sock_path.len == 0 or pid <= 0 or master < 0) return 2;
    _ = signal(SIGHUP, SIG_IGN);
    _ = signal(SIGINT, SIG_IGN);
    _ = signal(SIGPIPE, SIG_IGN);
    Stop.listenForStop();
    _ = fcntl(master, F_SETFD, FD_CLOEXEC);

    var path_z: [256]u8 = @splat(0);
    if (sock_path.len >= path_z.len) return 2;
    @memcpy(path_z[0..sock_path.len], sock_path);
    const path_c: [*:0]const u8 = @ptrCast(&path_z);

    // Without a listening socket the keeper still holds the PTY: the program
    // survives a daemon restart, but no daemon can take it back.
    const lfd: c_int = blk: {
        const sa = sockAddr(sock_path) catch break :blk -1;
        _ = unlink(path_c);
        const fd = socket(AF_UNIX, SOCK_STREAM, 0);
        if (fd < 0) break :blk -1;
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC);
        if (bind(fd, &sa.addr, sa.len) != 0 or listen(fd, 4) != 0) {
            _ = close(fd);
            break :blk -1;
        }
        _ = chmod(path_c, 0o600);
        break :blk fd;
    };

    var clients: [8]c_int = @splat(-1);
    var hello_buf: [32]u8 = undefined;
    const hello = std.fmt.bufPrint(&hello_buf, "K1 {d}\n", .{pid}) catch unreachable;
    while (true) {
        var status: c_int = 0;
        const child = waitpid(pid, &status, WNOHANG);
        if (child < 0 and std.c.errno(child) == .INTR) continue;
        if (child != 0) {
            const code = if (child == pid) exitCode(status) else 127;
            var line_buf: [16]u8 = undefined;
            const line = std.fmt.bufPrint(&line_buf, "X {d}\n", .{code}) catch unreachable;
            for (clients) |c| if (c >= 0) writeAll(c, line);
            if (lfd >= 0) _ = unlink(path_c);
            return code;
        }
        const requests = Stop.requests.swap(0, .monotonic);
        if (requests != 0) stopChild(pid, requests & 2 != 0);
        var fds: [1 + clients.len]PollFd = undefined;
        var n: usize = 0;
        if (lfd >= 0) {
            fds[n] = .{ .fd = lfd, .events = POLLIN, .revents = 0 };
            n += 1;
        }
        for (clients) |c| if (c >= 0) {
            fds[n] = .{ .fd = c, .events = POLLIN, .revents = 0 };
            n += 1;
        };
        // Check once promptly after signaling, then return to idle polling.
        if (poll(&fds, n, if (requests != 0) 10 else 200) <= 0) continue;
        for (fds[0..n]) |p| {
            if (p.revents == 0) continue;
            if (p.fd == lfd) {
                const c = accept(lfd, null, null);
                if (c < 0) continue;
                _ = fcntl(c, F_SETFD, FD_CLOEXEC);
                const slot = std.mem.indexOfScalar(c_int, &clients, -1) orelse {
                    _ = close(c);
                    continue;
                };
                if (!sendFd(c, master, hello)) {
                    _ = close(c);
                    continue;
                }
                clients[slot] = c;
            } else {
                // A client closed its end (a daemon stopped): forget it.
                var drain: [64]u8 = undefined;
                if (read(p.fd, &drain, drain.len) <= 0) {
                    for (&clients) |*c| if (c.* == p.fd) {
                        _ = close(c.*);
                        c.* = -1;
                    };
                }
            }
        }
    }
}

/// A terminal taken back from a keeper.
pub const Claimed = struct { master: c_int, pid: c_int, sock: c_int };

/// Connects to the keeper at `sock_path` and receives the PTY master and the
/// program pid. Keep `sock` open: the keeper writes the exit code to it.
pub fn claim(sock_path: []const u8) !Claimed {
    if (!supported) return error.Unsupported;
    const sa = try sockAddr(sock_path);
    const fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return error.SocketFailed;
    errdefer _ = close(fd);
    _ = fcntl(fd, F_SETFD, FD_CLOEXEC);
    if (connect(fd, &sa.addr, sa.len) != 0) return error.KeeperGone;
    var pfd = [_]PollFd{.{ .fd = fd, .events = POLLIN, .revents = 0 }};
    if (poll(&pfd, 1, 2000) <= 0) return error.KeeperTimeout;
    var buf: [32]u8 = undefined;
    var cbuf: [cmsg_space]u8 align(@alignOf(CmsgHdr)) = @splat(0);
    var iov = [_]std.posix.iovec{.{ .base = &buf, .len = buf.len }};
    var msg: std.c.msghdr = std.mem.zeroes(std.c.msghdr);
    msg.iov = &iov;
    msg.iovlen = 1;
    msg.control = &cbuf;
    msg.controllen = @intCast(cbuf.len);
    const n = std.c.recvmsg(fd, &msg, 0);
    if (n <= 0) return error.KeeperGone;
    const line = std.mem.trimEnd(u8, buf[0..@intCast(n)], "\n");
    if (!std.mem.startsWith(u8, line, "K1 ")) return error.BadKeeperReply;
    const pid = std.fmt.parseInt(c_int, line[3..], 10) catch return error.BadKeeperReply;
    const hdr: *const CmsgHdr = @ptrCast(&cbuf);
    if (msg.controllen < cmsg_data_off + @sizeOf(c_int) or hdr.level != SOL_SOCKET or hdr.type != SCM_RIGHTS) return error.NoMasterFd;
    const master = std.mem.readInt(c_int, cbuf[cmsg_data_off..][0..@sizeOf(c_int)], builtin.cpu.arch.endian());
    _ = fcntl(master, F_SETFD, FD_CLOEXEC);
    return .{ .master = master, .pid = pid, .sock = fd };
}

/// Waits up to `timeout_ms` for the "X <code>" line of the keeper.
pub fn readExit(sock: c_int, timeout_ms: c_int) ?i32 {
    var buf: [32]u8 = undefined;
    var len: usize = 0;
    var pfd = [_]PollFd{.{ .fd = sock, .events = POLLIN, .revents = 0 }};
    while (len < buf.len) {
        if (poll(&pfd, 1, timeout_ms) <= 0) return null;
        const n = read(sock, buf[len..].ptr, buf.len - len);
        if (n <= 0) break;
        len += @intCast(n);
        if (std.mem.indexOfScalar(u8, buf[0..len], '\n') != null) break;
    }
    // The keeper sends "K1 <pid>" first only to a new client; skip any line
    // that is not the exit line.
    var it = std.mem.splitScalar(u8, buf[0..len], '\n');
    while (it.next()) |l| if (std.mem.startsWith(u8, l, "X ")) return std.fmt.parseInt(i32, l[2..], 10) catch null;
    return null;
}

pub fn closeFd(fd: c_int) void {
    if (fd >= 0) _ = close(fd);
}
