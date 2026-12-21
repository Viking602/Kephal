//! Unix domain socket (AF_UNIX) server & persistent client transport.
//! Matches Kephal's exact path convention (`/tmp/kephal-<uid>/<sha256(dir)[:28]>.sock`),
//! private 0700 directory verification, flock single-daemon lock, and peer PID verification.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;

pub const is_supported = builtin.os.tag == .macos or builtin.os.tag == .linux or builtin.os.tag == .freebsd;

pub fn currentUid() u32 {
    if (!is_supported) return 0;
    return if (builtin.os.tag == .linux) std.os.linux.getuid() else std.c.getuid();
}

pub fn socketDir(a: Allocator, uid: u32) ![]u8 {
    return std.fmt.allocPrint(a, "/tmp/kephal-{d}", .{uid});
}

pub fn socketPath(a: Allocator, uid: u32, data_dir: []const u8) ![]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data_dir, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    return std.fmt.allocPrint(a, "/tmp/kephal-{d}/{s}.sock", .{ uid, hex[0..28] });
}

pub const Fd = std.c.fd_t;

const SOCK_STREAM: c_int = 1;
const AF_UNIX: u8 = 1;
const LOCK_SH: c_int = 1;
const LOCK_EX: c_int = 2;
const LOCK_NB: c_int = 4;

extern "c" fn flock(fd: c_int, operation: c_int) c_int;

/// Closing the socket and releasing the single-instance lock are separate
/// steps. Probe the existing lock without creating a socket or a lock file.
pub fn instanceLockReleased(a: Allocator, data_dir: []const u8) bool {
    if (!is_supported) return true;
    const path = socketPath(a, currentUid(), data_dir) catch return false;
    defer a.free(path);
    const lock = std.fmt.allocPrintSentinel(a, "{s}.lock", .{path}, 0) catch return false;
    defer a.free(lock);
    const fd = std.c.open(lock.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NOFOLLOW = true }, @as(c_uint, 0));
    if (fd < 0) return std.c._errno().* == @backingInt(std.c.E.NOENT);
    defer _ = std.c.close(fd);
    return flock(fd, LOCK_SH | LOCK_NB) == 0;
}

/// The daemon spawns runtimes, probes and git. Without close-on-exec each child
/// inherits these fds: a child that outlives the daemon then keeps the instance
/// flock, and the next daemon exits with AlreadyRunning.
fn setCloexec(fd: Fd) void {
    _ = std.c.fcntl(fd, std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC));
}

const SockAddrUn = if (builtin.os.tag == .macos) extern struct {
    len: u8,
    family: u8,
    path: [104]u8,
} else extern struct {
    family: u16,
    path: [108]u8,
};

fn makeSockAddr(path: []const u8) !struct { addr: SockAddrUn, len: std.c.socklen_t } {
    var addr: SockAddrUn = std.mem.zeroes(SockAddrUn);
    if (path.len >= addr.path.len) return error.PathTooLong;
    @memcpy(addr.path[0..path.len], path);
    addr.path[path.len] = 0;
    if (builtin.os.tag == .macos) {
        addr.family = AF_UNIX;
        addr.len = @intCast(@offsetOf(SockAddrUn, "path") + path.len + 1);
        return .{ .addr = addr, .len = addr.len };
    } else {
        addr.family = AF_UNIX;
        return .{ .addr = addr, .len = @intCast(@offsetOf(SockAddrUn, "path") + path.len + 1) };
    }
}

pub fn queryPeerPid(fd: Fd) ?u32 {
    if (!is_supported) return null;
    if (builtin.os.tag == .macos) {
        var pid: c_int = 0;
        var len: std.c.socklen_t = @sizeOf(c_int);
        // SOL_LOCAL (0), LOCAL_PEERPID (2)
        if (std.c.getsockopt(fd, 0, 2, &pid, &len) == 0 and pid > 0) {
            return @intCast(pid);
        }
    } else if (builtin.os.tag == .linux) {
        const Ucred = extern struct { pid: i32, uid: u32, gid: u32 };
        var cred: Ucred = .{ .pid = 0, .uid = 0, .gid = 0 };
        var len: std.c.socklen_t = @sizeOf(Ucred);
        if (std.c.getsockopt(fd, std.c.SOL.SOCKET, std.c.SO.PEERCRED, &cred, &len) == 0 and cred.pid > 0) {
            return @intCast(cred.pid);
        }
    }
    return null;
}

pub const Listener = struct {
    allocator: Allocator,
    fd: Fd,
    lock_fd: Fd,
    sock_path: []u8,

    pub fn bind(a: Allocator, data_dir: []const u8) !Listener {
        if (!is_supported) return error.UnsupportedPlatform;
        const uid = currentUid();
        const dir_path = try socketDir(a, uid);
        defer a.free(dir_path);
        const dir_z = try a.dupeSentinel(u8, dir_path, 0);
        defer a.free(dir_z);

        // Create private 0700 socket parent directory if needed.
        _ = std.c.mkdir(dir_z.ptr, 0o700);
        // Verify ownership and 0700 permissions on the directory itself.
        const st = if (builtin.os.tag == .linux) blk: {
            const linux = std.os.linux;
            var attrs: linux.Statx = undefined;
            const rc = linux.statx(linux.AT.FDCWD, dir_z.ptr, linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true, .MODE = true, .UID = true }, &attrs);
            if (linux.errno(rc) != .SUCCESS or !attrs.mask.TYPE or !attrs.mask.MODE or !attrs.mask.UID) return error.SocketDirUnavailable;
            break :blk attrs;
        } else blk: {
            var attrs: std.c.Stat = undefined;
            if (std.c.fstatat(std.c.AT.FDCWD, dir_z.ptr, &attrs, std.c.AT.SYMLINK_NOFOLLOW) != 0) return error.SocketDirUnavailable;
            break :blk attrs;
        };
        if ((st.mode & std.c.S.IFMT) != std.c.S.IFDIR or (st.mode & 0o777) != 0o700 or st.uid != uid) {
            return error.InsecureSocketDir;
        }

        const sock_path = try socketPath(a, uid, data_dir);
        errdefer a.free(sock_path);

        const lock_path = try std.fmt.allocPrint(a, "{s}.lock", .{sock_path});
        defer a.free(lock_path);
        const lock_z = try a.dupeSentinel(u8, lock_path, 0);
        defer a.free(lock_z);

        const lock_flags: std.c.O = .{ .ACCMODE = .RDWR, .CREAT = true };
        const lock_fd = std.c.open(lock_z.ptr, lock_flags, @as(c_uint, 0o600));
        if (lock_fd < 0) return error.LockOpenFailed;
        errdefer _ = std.c.close(lock_fd);
        setCloexec(lock_fd);

        if (flock(lock_fd, LOCK_EX | LOCK_NB) != 0) return error.AlreadyRunning;

        const sock_z = try a.dupeSentinel(u8, sock_path, 0);
        defer a.free(sock_z);
        _ = std.c.unlink(sock_z.ptr);

        const fd = std.c.socket(AF_UNIX, SOCK_STREAM, 0);
        if (fd < 0) return error.SocketCreateFailed;
        errdefer _ = std.c.close(fd);
        setCloexec(fd);

        const sa = try makeSockAddr(sock_path);
        if (std.c.bind(fd, @ptrCast(&sa.addr), sa.len) != 0) return error.SocketBindFailed;
        _ = std.c.chmod(sock_z.ptr, 0o600);
        if (std.c.listen(fd, 128) != 0) return error.SocketListenFailed;

        return .{
            .allocator = a,
            .fd = fd,
            .lock_fd = lock_fd,
            .sock_path = sock_path,
        };
    }

    pub fn accept(self: *const Listener) !Fd {
        while (true) {
            const client_fd = std.c.accept(self.fd, null, null);
            if (client_fd >= 0) {
                setCloexec(client_fd);
                return client_fd;
            }
            const e = std.c._errno().*;
            if (e == @backingInt(std.c.E.INTR)) continue;
            return error.AcceptFailed;
        }
    }

    /// Refuse new IPC connections while the daemon drains existing workers.
    /// Keep the instance lock until the store and all workers are closed.
    pub fn stopAccepting(self: *Listener) void {
        if (self.fd >= 0) {
            _ = std.c.close(self.fd);
            self.fd = -1;
        }
    }

    pub fn close(self: *Listener) void {
        self.stopAccepting();
        if (self.allocator.dupeSentinel(u8, self.sock_path, 0)) |z| {
            defer self.allocator.free(z);
            _ = std.c.unlink(z.ptr);
        } else |_| {}
        if (self.lock_fd >= 0) {
            _ = std.c.close(self.lock_fd);
            self.lock_fd = -1;
        }
        self.allocator.free(self.sock_path);
    }
};

pub fn dial(a: Allocator, data_dir: []const u8) !Fd {
    if (!is_supported) return error.UnsupportedPlatform;
    const sock_path = try socketPath(a, currentUid(), data_dir);
    defer a.free(sock_path);
    const fd = std.c.socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return error.SocketCreateFailed;
    errdefer _ = std.c.close(fd);
    setCloexec(fd);

    const sa = try makeSockAddr(sock_path);
    if (std.c.connect(fd, @ptrCast(&sa.addr), sa.len) != 0) {
        return error.DaemonUnavailable;
    }
    return fd;
}

pub fn readExact(fd: Fd, buf: []u8) !void {
    var pos: usize = 0;
    while (pos < buf.len) {
        const rc = std.c.read(fd, buf[pos..].ptr, buf.len - pos);
        if (rc < 0) {
            const e = std.c._errno().*;
            if (e == @backingInt(std.c.E.INTR)) continue;
            return error.IoReadFailed;
        }
        if (rc == 0) return error.EndOfStream;
        pos += @intCast(rc);
    }
}

pub fn writeAll(fd: Fd, buf: []const u8) !void {
    var pos: usize = 0;
    while (pos < buf.len) {
        // A timed-out client may have closed its socket during a long poll.
        // Report a failed write to the worker without sending SIGPIPE.
        const rc = std.c.send(fd, buf[pos..].ptr, buf.len - pos, std.c.MSG.NOSIGNAL);
        if (rc < 0) {
            const e = std.c._errno().*;
            if (e == @backingInt(std.c.E.INTR)) continue;
            return error.IoWriteFailed;
        }
        if (rc == 0) return error.BrokenPipe;
        pos += @intCast(rc);
    }
}

pub fn closeFd(fd: Fd) void {
    if (fd >= 0) _ = std.c.close(fd);
}

pub fn shutdownReadWrite(fd: Fd) void {
    if (fd >= 0) _ = std.c.shutdown(fd, 2);
}

test "restart must wait for the instance lock even after the socket closes" {
    if (!is_supported) return error.SkipZigTest;
    const a = std.testing.allocator;
    const dir = "/tmp/kephal-restart-lock-unit-test";
    {
        var ln = try Listener.bind(a, dir);
        defer ln.close();
        closeFd(ln.fd);
        ln.fd = -1;
        try std.testing.expect(!instanceLockReleased(a, dir));
    }
    try std.testing.expect(instanceLockReleased(a, dir));
}

test "listener, lock and connection fds close on exec so a child never keeps the daemon lock" {
    if (!is_supported) return error.SkipZigTest;
    const a = std.testing.allocator;
    var ln = try Listener.bind(a, "/tmp/kephal-cloexec-unit-test");
    defer ln.close();
    const client = try dial(a, "/tmp/kephal-cloexec-unit-test");
    defer _ = std.c.close(client);
    const server = try ln.accept();
    defer _ = std.c.close(server);
    for ([_]Fd{ ln.lock_fd, ln.fd, client, server }) |fd| {
        try std.testing.expect(std.c.fcntl(fd, std.c.F.GETFD) & std.c.FD_CLOEXEC != 0);
    }
}

test "Unix AF_UNIX listener + dial + peer PID + readExact/writeAll" {
    if (!is_supported) return;
    const a = std.testing.allocator;
    var ln = try Listener.bind(a, "/tmp/kephal-shared-test-dir-unix");
    defer ln.close();

    const ClientRunner = struct {
        fn run(alloc: Allocator) void {
            const cfd = dial(alloc, "/tmp/kephal-shared-test-dir-unix") catch return;
            defer closeFd(cfd);
            writeAll(cfd, "ping") catch return;
            var reply: [4]u8 = undefined;
            readExact(cfd, &reply) catch return;
        }
    };
    const t = try std.Thread.spawn(.{}, ClientRunner.run, .{a});
    const sfd = try ln.accept();
    defer closeFd(sfd);
    const pid = queryPeerPid(sfd);
    try std.testing.expect(pid != null and pid.? > 0);
    var req: [4]u8 = undefined;
    try readExact(sfd, &req);
    try std.testing.expectEqualStrings("ping", &req);
    try writeAll(sfd, "pong");
    t.join();
}
