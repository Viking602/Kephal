//! Cross-Process Single-Writer Advisory Locks + Process Termination Helpers.
//! Prevents concurrent turns (across clients, windows, or daemon instances) from ever writing
//! simultaneously to the same Kephal thread or underlying runtime session / Codex rollout file.
//!
//! Ownership invariants:
//! - Locks are acquired BEFORE spawning any runtime child process and held until AFTER the child
//!   process has been completely reaped (`wait`/`kill`) and final DB updates have committed.
//! - Deterministic lock acquisition order: `thread-<hash>.lock` FIRST, then `session-<hash>.lock`.
//!   If the session lock is busy, the thread lock is immediately released (deadlock-free).
//! - Each lock file records the active writer's diagnostic JSON (`writer_id`, `pid`, `thread_id`,
//!   `run_id`, `session_key`, `epoch`) so multi-writer contention is immediately visible.
const std = @import("std");
const builtin = @import("builtin");
const shared = @import("shared");
const Allocator = std.mem.Allocator;

pub const LockError = error{
    LockBusy,
    OutOfMemory,
    OpenFailed,
};

pub const OwnerMeta = struct {
    writer_id: []const u8,
    thread_id: []const u8,
    run_id: []const u8,
    session_key: []const u8 = "",
    epoch: u64 = 0,
};

const WinApi = if (builtin.os.tag == .windows) struct {
    const Handle = *anyopaque;
    const INVALID_HANDLE: Handle = @ptrFromInt(std.math.maxInt(usize));
    const GENERIC_READ: u32 = 0x8000_0000;
    const GENERIC_WRITE: u32 = 0x4000_0000;
    const FILE_SHARE_READ: u32 = 0x0000_0001;
    const FILE_SHARE_WRITE: u32 = 0x0000_0002;
    const FILE_SHARE_DELETE: u32 = 0x0000_0004;
    const OPEN_ALWAYS: u32 = 4;
    const FILE_ATTRIBUTE_NORMAL: u32 = 0x0000_0080;
    const LOCKFILE_FAIL_IMMEDIATELY: u32 = 0x0000_0001;
    const LOCKFILE_EXCLUSIVE_LOCK: u32 = 0x0000_0002;
    const FILE_BEGIN: u32 = 0;

    const Overlapped = extern struct {
        internal: usize = 0,
        internal_high: usize = 0,
        offset: u32 = 0,
        offset_high: u32 = 0,
        event: ?Handle = null,
    };

    extern "kernel32" fn CreateFileW(
        lpFileName: [*:0]const u16,
        dwDesiredAccess: u32,
        dwShareMode: u32,
        lpSecurityAttributes: ?*anyopaque,
        dwCreationDisposition: u32,
        dwFlagsAndAttributes: u32,
        hTemplateFile: ?Handle,
    ) callconv(.winapi) Handle;
    extern "kernel32" fn LockFileEx(
        hFile: Handle,
        dwFlags: u32,
        dwReserved: u32,
        nNumberOfBytesToLockLow: u32,
        nNumberOfBytesToLockHigh: u32,
        lpOverlapped: *Overlapped,
    ) callconv(.winapi) i32;
    extern "kernel32" fn UnlockFileEx(
        hFile: Handle,
        dwReserved: u32,
        nNumberOfBytesToUnlockLow: u32,
        nNumberOfBytesToUnlockHigh: u32,
        lpOverlapped: *Overlapped,
    ) callconv(.winapi) i32;
    extern "kernel32" fn SetFilePointerEx(hFile: Handle, liDistanceToMove: i64, lpNewFilePointer: ?*i64, dwMoveMethod: u32) callconv(.winapi) i32;
    extern "kernel32" fn SetEndOfFile(hFile: Handle) callconv(.winapi) i32;
    extern "kernel32" fn WriteFile(hFile: Handle, lpBuffer: [*]const u8, nNumberOfBytesToWrite: u32, lpNumberOfBytesWritten: ?*u32, lpOverlapped: ?*Overlapped) callconv(.winapi) i32;
    extern "kernel32" fn CloseHandle(hObject: Handle) callconv(.winapi) i32;
    extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) u32;
    extern "kernel32" fn TerminateProcess(hProcess: std.os.windows.HANDLE, uExitCode: u32) callconv(.winapi) i32;
    extern "kernel32" fn GetProcessId(Process: std.os.windows.HANDLE) callconv(.winapi) u32;
} else struct {
    const LOCK_EX: c_int = 2;
    const LOCK_NB: c_int = 4;
    const LOCK_UN: c_int = 8;
    extern "c" fn flock(fd: c_int, operation: c_int) c_int;
    extern "c" fn ftruncate(fd: c_int, length: i64) c_int;
    extern "c" fn lseek(fd: c_int, offset: i64, whence: c_int) i64;
    extern "c" fn getpid() c_int;
};

pub fn currentPid() u64 {
    if (builtin.os.tag == .windows) {
        return WinApi.GetCurrentProcessId();
    } else {
        const p = WinApi.getpid();
        return if (p > 0) @intCast(p) else 0;
    }
}

/// Spawn option for runtime children. On POSIX the child leads a new process
/// group whose id is its pid, so terminateChild reaches every descendant.
pub const child_pgid: ?std.process.Child.Id = if (builtin.os.tag == .windows) null else 0;

/// Terminate a spawned runtime child and its descendants.
/// POSIX: signal the process group of a child spawned with child_pgid, and fall
/// back to the single pid when no such group exists.
/// Windows: `taskkill /T` walks the tree by parent pid, so it runs before the
/// child itself is terminated.
pub fn terminateChild(pid: std.process.Child.Id, force: bool) void {
    if (builtin.os.tag == .windows) {
        killWindowsTree(pid);
        _ = WinApi.TerminateProcess(pid, 1);
    } else {
        const sig: std.c.SIG = if (force) std.c.SIG.KILL else std.c.SIG.TERM;
        if (std.c.kill(-pid, sig) != 0) _ = std.c.kill(pid, sig);
    }
}

/// SIGKILL the process group of a child spawned with child_pgid. run.cancel
/// calls it after the reap, so descendants that ignored SIGTERM do not outlive
/// the run; the DAG engine calls it to stop a shell node. The kernel keeps the
/// group id reserved while any member lives, so the id cannot name another
/// group. A pid of 0 or less names no child and is ignored (kill(0) would hit
/// the daemon's own group). No-op on Windows: terminateChild already ended the
/// tree there.
pub fn killCancelledGroup(pid: std.process.Child.Id) void {
    if (builtin.os.tag == .windows) return;
    if (pid <= 0) return;
    _ = std.c.kill(-pid, std.c.SIG.KILL);
}

fn killWindowsTree(handle: std.process.Child.Id) void {
    if (builtin.os.tag != .windows) return;
    const win_pid = WinApi.GetProcessId(handle);
    if (win_pid == 0) return;
    var buf: [16]u8 = undefined;
    const pid_str = std.fmt.bufPrint(&buf, "{d}", .{win_pid}) catch return;
    const io = @import("../workspace/workspace.zig").sharedProcIo();
    var child = std.process.spawn(io, .{
        .argv = &.{ "taskkill", "/T", "/F", "/PID", pid_str },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .create_no_window = true,
    }) catch return;
    _ = child.wait(io) catch {};
}

fn formatOwnerJsonAlloc(a: Allocator, meta: OwnerMeta) ![]u8 {
    var rb: shared.json_raw.RawBuilder = .{};
    errdefer rb.deinit(a);
    var f = true;
    try rb.beginObject(a);
    try rb.fieldString(a, &f, "writer_id", meta.writer_id);
    try rb.fieldInt(a, &f, "pid", @as(i64, @intCast(currentPid())));
    try rb.fieldString(a, &f, "thread_id", meta.thread_id);
    try rb.fieldString(a, &f, "run_id", meta.run_id);
    if (meta.session_key.len > 0) try rb.fieldString(a, &f, "session_key", meta.session_key);
    try rb.fieldInt(a, &f, "epoch", @as(i64, @intCast(meta.epoch)));
    try rb.endObject(a);
    return rb.buf.toOwnedSlice(a);
}

pub fn hashKeyHex(prefix: []const u8, raw: []const u8, out: *[64]u8) []const u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(raw, &digest, .{});
    const hex = std.fmt.bytesToHex(digest[0..16], .lower);
    return std.fmt.bufPrint(out, "{s}-{s}.lock", .{ prefix, &hex }) catch "writer.lock";
}

/// Cross-process OS advisory lock on a single lock file.
pub const FileLock = struct {
    handle: if (builtin.os.tag == .windows) WinApi.Handle else c_int,
    path: []u8,

    pub fn tryAcquire(a: Allocator, lock_dir: []const u8, file_name: []const u8, meta: OwnerMeta) LockError!FileLock {
        const io = @import("../workspace/workspace.zig").sharedProcIo();
        std.Io.Dir.cwd().createDirPath(io, lock_dir) catch {};

        const full_path = try std.fs.path.join(a, &.{ lock_dir, file_name });
        errdefer a.free(full_path);

        if (builtin.os.tag == .windows) {
            const wpath = std.unicode.utf8ToUtf16LeAllocZ(a, full_path) catch return error.OpenFailed;
            defer a.free(wpath);
            const h = WinApi.CreateFileW(
                wpath.ptr,
                WinApi.GENERIC_READ | WinApi.GENERIC_WRITE,
                WinApi.FILE_SHARE_READ | WinApi.FILE_SHARE_WRITE | WinApi.FILE_SHARE_DELETE,
                null,
                WinApi.OPEN_ALWAYS,
                WinApi.FILE_ATTRIBUTE_NORMAL,
                null,
            );
            if (h == WinApi.INVALID_HANDLE) return error.OpenFailed;
            errdefer _ = WinApi.CloseHandle(h);

            // Lock a 1-byte sentinel at offset 0x4000_0000 so diagnostics at offset 0 remain readable
            // even while the exclusive OS lock is held!
            var ov: WinApi.Overlapped = .{ .offset = 0x4000_0000 };
            if (WinApi.LockFileEx(h, WinApi.LOCKFILE_EXCLUSIVE_LOCK | WinApi.LOCKFILE_FAIL_IMMEDIATELY, 0, 1, 0, &ov) == 0) {
                return error.LockBusy;
            }
            if (formatOwnerJsonAlloc(a, meta)) |owner_json| {
                defer a.free(owner_json);
                _ = WinApi.SetFilePointerEx(h, 0, null, WinApi.FILE_BEGIN);
                _ = WinApi.SetEndOfFile(h);
                var written: u32 = 0;
                _ = WinApi.WriteFile(h, owner_json.ptr, @intCast(owner_json.len), &written, null);
            } else |_| {}
            return .{ .handle = h, .path = full_path };
        } else {
            const cpath = try a.dupeSentinel(u8, full_path, 0);
            defer a.free(cpath);
            const flags: std.c.O = .{ .ACCMODE = .RDWR, .CREAT = true, .CLOEXEC = true };
            const fd = std.c.open(cpath.ptr, flags, @as(std.c.mode_t, 0o600));
            if (fd < 0) return error.OpenFailed;
            errdefer _ = std.c.close(fd);

            if (WinApi.flock(fd, WinApi.LOCK_EX | WinApi.LOCK_NB) != 0) {
                return error.LockBusy;
            }
            if (formatOwnerJsonAlloc(a, meta)) |owner_json| {
                defer a.free(owner_json);
                _ = WinApi.lseek(fd, 0, 0);
                _ = WinApi.ftruncate(fd, 0);
                _ = std.c.write(fd, owner_json.ptr, owner_json.len);
            } else |_| {}
            return .{ .handle = fd, .path = full_path };
        }
    }

    pub fn release(self: *FileLock, a: Allocator) void {
        if (builtin.os.tag == .windows) {
            var ov: WinApi.Overlapped = .{ .offset = 0x4000_0000 };
            _ = WinApi.UnlockFileEx(self.handle, 0, 1, 0, &ov);
            _ = WinApi.CloseHandle(self.handle);
        } else {
            _ = WinApi.flock(self.handle, WinApi.LOCK_UN);
            _ = std.c.close(self.handle);
        }
        a.free(self.path);
        self.path = &.{};
    }
};

/// Read the diagnostic JSON written by whichever writer currently owns a lock file.
pub fn readLockOwnerAlloc(a: Allocator, lock_dir: []const u8, prefix: []const u8, raw_key: []const u8) ?[]u8 {
    var name_buf: [64]u8 = undefined;
    const fname = hashKeyHex(prefix, raw_key, &name_buf);
    const full = std.fs.path.join(a, &.{ lock_dir, fname }) catch return null;
    defer a.free(full);
    const io = @import("../workspace/workspace.zig").sharedProcIo();
    return std.Io.Dir.cwd().readFileAlloc(io, full, a, .limited(4096)) catch null;
}

/// Holds both the thread-level lock and optional runtime session/rollout lock for an entire turn.
pub const TurnLockGuard = struct {
    allocator: Allocator,
    lock_dir: []u8,
    thread_lock: ?FileLock = null,
    session_lock: ?FileLock = null,
    session_key: []u8 = &.{},

    pub fn tryAcquire(
        a: Allocator,
        data_dir: []const u8,
        thread_id: []const u8,
        runtime_id: []const u8,
        provider_id: []const u8,
        writer_id: []const u8,
        run_id: []const u8,
        epoch: u64,
    ) LockError!TurnLockGuard {
        // In-memory unit test daemons have no on-disk data_dir.
        if (data_dir.len == 0 or std.mem.eql(u8, data_dir, ":memory:")) {
            return .{
                .allocator = a,
                .lock_dir = &.{},
            };
        }

        const lock_dir = try std.fs.path.join(a, &.{ data_dir, "locks" });
        errdefer a.free(lock_dir);

        var tname_buf: [64]u8 = undefined;
        const tname = hashKeyHex("thread", thread_id, &tname_buf);
        const sess_key = if (provider_id.len > 0)
            try std.fmt.allocPrint(a, "{s}:{s}", .{ if (runtime_id.len > 0) runtime_id else "codex", provider_id })
        else
            try a.dupe(u8, "");
        errdefer if (sess_key.len > 0) a.free(sess_key);

        var tlock = try FileLock.tryAcquire(a, lock_dir, tname, .{
            .writer_id = writer_id,
            .thread_id = thread_id,
            .run_id = run_id,
            .session_key = sess_key,
            .epoch = epoch,
        });
        errdefer tlock.release(a);

        var slock: ?FileLock = null;
        if (sess_key.len > 0) {
            var sname_buf: [64]u8 = undefined;
            const sname = hashKeyHex("session", sess_key, &sname_buf);
            slock = try FileLock.tryAcquire(a, lock_dir, sname, .{
                .writer_id = writer_id,
                .thread_id = thread_id,
                .run_id = run_id,
                .session_key = sess_key,
                .epoch = epoch,
            });
        }

        return .{
            .allocator = a,
            .lock_dir = lock_dir,
            .thread_lock = tlock,
            .session_lock = slock,
            .session_key = sess_key,
        };
    }

    /// Acquire the session/rollout lock once a brand-new thread binds its runtime `ProviderID`.
    pub fn upgradeSessionLock(
        self: *TurnLockGuard,
        runtime_id: []const u8,
        provider_id: []const u8,
        writer_id: []const u8,
        thread_id: []const u8,
        run_id: []const u8,
        epoch: u64,
    ) LockError!void {
        if (self.lock_dir.len == 0 or provider_id.len == 0) return;
        const a = self.allocator;
        const next_key = try std.fmt.allocPrint(a, "{s}:{s}", .{ if (runtime_id.len > 0) runtime_id else "codex", provider_id });
        if (std.mem.eql(u8, self.session_key, next_key) and self.session_lock != null) {
            a.free(next_key);
            return;
        }
        errdefer a.free(next_key);

        var sname_buf: [64]u8 = undefined;
        const sname = hashKeyHex("session", next_key, &sname_buf);
        const new_lock = try FileLock.tryAcquire(a, self.lock_dir, sname, .{
            .writer_id = writer_id,
            .thread_id = thread_id,
            .run_id = run_id,
            .session_key = next_key,
            .epoch = epoch,
        });
        if (self.session_lock) |*old| old.release(a);
        if (self.session_key.len > 0) a.free(self.session_key);
        self.session_lock = new_lock;
        self.session_key = next_key;
    }

    pub fn release(self: *TurnLockGuard) void {
        const a = self.allocator;
        if (self.session_lock) |*sl| sl.release(a);
        self.session_lock = null;
        if (self.thread_lock) |*tl| tl.release(a);
        self.thread_lock = null;
        if (self.session_key.len > 0) a.free(self.session_key);
        self.session_key = &.{};
        if (self.lock_dir.len > 0) a.free(self.lock_dir);
        self.lock_dir = &.{};
    }
};

test "Cross-process TurnLockGuard enforces exclusive thread and Codex session ownership with writer metadata" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    defer a.free(dir);

    // 1. First writer acquires thread + Codex session lock
    var g1 = try TurnLockGuard.tryAcquire(a, dir, "thr-1", "codex", "01a25e21-rollout", "writer-A", "run-1", 1);
    defer g1.release();

    // 2. Second concurrent writer on the SAME thread is rejected with LockBusy
    try std.testing.expectError(
        error.LockBusy,
        TurnLockGuard.tryAcquire(a, dir, "thr-1", "codex", "01a25e21-rollout", "writer-B", "run-2", 2),
    );

    // 3. A DIFFERENT thread attempting to write to the SAME Codex rollout session is ALSO rejected with LockBusy!
    try std.testing.expectError(
        error.LockBusy,
        TurnLockGuard.tryAcquire(a, dir, "thr-2", "codex", "01a25e21-rollout", "writer-C", "run-3", 3),
    );

    // 4. Lock metadata records writer_id & epoch for diagnostics
    const lock_dir = try std.fs.path.join(a, &.{ dir, "locks" });
    defer a.free(lock_dir);
    const owner = readLockOwnerAlloc(a, lock_dir, "session", "codex:01a25e21-rollout") orelse return error.MissingOwner;
    defer a.free(owner);
    try std.testing.expect(std.mem.indexOf(u8, owner, "\"writer_id\":\"writer-A\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, owner, "\"epoch\":1") != null);

    // 5. Once writer 1 releases (after process exit), writer 2 acquires cleanly with epoch 2
    g1.release();
    var g2 = try TurnLockGuard.tryAcquire(a, dir, "thr-1", "codex", "01a25e21-rollout", "writer-B", "run-2", 2);
    defer g2.release();
    const owner2 = readLockOwnerAlloc(a, lock_dir, "thread", "thr-1") orelse return error.MissingOwner;
    defer a.free(owner2);
    try std.testing.expect(std.mem.indexOf(u8, owner2, "\"writer_id\":\"writer-B\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, owner2, "\"epoch\":2") != null);

    // 6. Fresh thread without initial provider_id upgrades to lock newly bound session mid-turn
    var g3 = try TurnLockGuard.tryAcquire(a, dir, "thr-fresh", "codex", "", "writer-D", "run-4", 4);
    defer g3.release();
    try g3.upgradeSessionLock("codex", "new-session-99", "writer-D", "thr-fresh", "run-4", 4);
    try std.testing.expectError(
        error.LockBusy,
        TurnLockGuard.tryAcquire(a, dir, "thr-other", "codex", "new-session-99", "writer-E", "run-5", 5),
    );
}
