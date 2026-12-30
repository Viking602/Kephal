//! Cross-platform PTY host (Unix openpty + Windows ConPTY) with 256 KiB reconnect ring buffer,
//! monotonic byte-cursor delta streaming, CLI terminal tab lifecycle (`cli.*` / `cli.pty.*`),
//! and Workspace/Drawer session terminals (`terminal.*`).
//! Contains ZERO server-side VT100 emulation — raw PTY bytes flow straight to `libghostty-vt`.
const std = @import("std");
const builtin = @import("builtin");
const shared = @import("shared");
pub const location = @import("location.zig");
pub const panes = @import("panes.zig");
pub const PaneGroup = panes.PaneGroup;
pub const keeper = @import("keeper.zig");
const discover = @import("../runtime/discover.zig");
const Allocator = std.mem.Allocator;

const is_windows = builtin.os.tag == .windows;
pub const default_ring_bytes: usize = 256 << 10;

pub const RingBuffer = struct {
    buf: []u8,
    head: usize = 0, // next write pos
    len: usize = 0,

    pub fn init(a: Allocator, cap: usize) !RingBuffer {
        return .{ .buf = try a.alloc(u8, cap) };
    }

    pub fn deinit(self: *RingBuffer, a: Allocator) void {
        a.free(self.buf);
    }

    pub fn append(self: *RingBuffer, data: []const u8) void {
        if (data.len == 0 or self.buf.len == 0) return;
        const src = if (data.len >= self.buf.len) data[data.len - self.buf.len ..] else data;
        if (src.len == self.buf.len) {
            @memcpy(self.buf, src);
            self.head = 0;
            self.len = self.buf.len;
            return;
        }
        const first = @min(src.len, self.buf.len - self.head);
        @memcpy(self.buf[self.head..][0..first], src[0..first]);
        const rest = src.len - first;
        if (rest > 0) @memcpy(self.buf[0..rest], src[first..]);
        self.head = (self.head + src.len) % self.buf.len;
        self.len = @min(self.buf.len, self.len + src.len);
    }

    pub fn tailAlloc(self: *const RingBuffer, a: Allocator, want: usize) ![]u8 {
        const take = @min(want, self.len);
        return self.sliceFromTailAlloc(a, take, take);
    }

    /// Return `seg_len` bytes starting `offset_from_end` bytes before the newest byte in the ring.
    pub fn sliceFromTailAlloc(self: *const RingBuffer, a: Allocator, offset_from_end: usize, seg_len: usize) ![]u8 {
        const clamped_off = @min(offset_from_end, self.len);
        const take = @min(seg_len, clamped_off);
        const out = try a.alloc(u8, take);
        if (take == 0) return out;
        const start = (self.head + self.buf.len - clamped_off) % self.buf.len;
        const first = @min(take, self.buf.len - start);
        @memcpy(out[0..first], self.buf[start..][0..first]);
        if (first < take) @memcpy(out[first..], self.buf[0 .. take - first]);
        return out;
    }

    pub fn snapshotAlloc(self: *const RingBuffer, a: Allocator) ![]u8 {
        return self.tailAlloc(a, self.len);
    }
};

const WinSize = extern struct {
    ws_row: u16,
    ws_col: u16,
    ws_xpixel: u16 = 0,
    ws_ypixel: u16 = 0,
};

const unix_pty = if (!is_windows) struct {
    pub extern "c" fn openpty(amaster: *c_int, aslave: *c_int, name: ?[*]u8, termp: ?*anyopaque, winp: ?*const WinSize) c_int;
    pub extern "c" fn setsid() c_int;
    pub extern "c" fn dup2(oldfd: c_int, newfd: c_int) c_int;
    pub extern "c" fn execvp(file: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) c_int;
    pub extern "c" fn chdir(path: [*:0]const u8) c_int;
    pub extern "c" fn ioctl(fd: c_int, req: c_ulong, ...) c_int;
    pub extern "c" fn waitpid(pid: std.c.pid_t, status: ?*c_int, options: c_int) std.c.pid_t;
    pub extern "c" fn tcgetsid(fd: c_int) std.c.pid_t;
    pub extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
    pub extern "c" fn unsetenv(name: [*:0]const u8) c_int;

    pub const TIOCSWINSZ: c_ulong = if (builtin.os.tag == .macos) 0x80087467 else 0x5414;
    pub const TIOCSCTTY: c_ulong = if (builtin.os.tag == .macos) 0x20007461 else 0x540E;

    // Only the master is nonblocking. The child's slave keeps normal tty semantics.
    fn makeNonBlocking(fd: c_int) !void {
        const flags = std.c.fcntl(fd, std.c.F.GETFL, @as(c_int, 0));
        if (flags < 0) return error.OpenPtyFailed;
        const nonblock: c_int = @bitCast(std.c.O{ .NONBLOCK = true });
        if (flags & nonblock == 0 and std.c.fcntl(fd, std.c.F.SETFL, flags | nonblock) < 0)
            return error.OpenPtyFailed;
    }

    // Keep both ends until the last session reference is dropped. A concurrent
    // stop can then never write to a recycled descriptor or a closed reader.
    fn wakePipe() ![2]c_int {
        var fds: [2]c_int = undefined;
        if (std.c.pipe(&fds) != 0) return error.PipeFailed;
        errdefer closePipe(fds);
        for (fds) |fd| {
            if (std.c.fcntl(fd, std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC)) < 0) return error.PipeFailed;
        }
        return fds;
    }

    fn closePipe(fds: [2]c_int) void {
        for (fds) |fd| if (fd >= 0) {
            _ = std.c.close(fd);
        };
    }
} else struct {};

const win_pty = if (is_windows) struct {
    pub const HANDLE = *anyopaque;
    pub const HPCON = HANDLE;
    pub const BOOL = i32;
    pub const DWORD = u32;

    pub const COORD = extern struct {
        X: i16,
        Y: i16,
    };

    pub const SECURITY_ATTRIBUTES = extern struct {
        nLength: DWORD = @sizeOf(SECURITY_ATTRIBUTES),
        lpSecurityDescriptor: ?*anyopaque = null,
        bInheritHandle: BOOL = 0,
    };

    pub const STARTUPINFOW = extern struct {
        cb: DWORD = @sizeOf(STARTUPINFOW),
        lpReserved: ?[*:0]u16 = null,
        lpDesktop: ?[*:0]u16 = null,
        lpTitle: ?[*:0]u16 = null,
        dwX: DWORD = 0,
        dwY: DWORD = 0,
        dwXSize: DWORD = 0,
        dwYSize: DWORD = 0,
        dwXCountChars: DWORD = 0,
        dwYCountChars: DWORD = 0,
        dwFillAttribute: DWORD = 0,
        dwFlags: DWORD = 0,
        wShowWindow: u16 = 0,
        cbReserved2: u16 = 0,
        lpReserved2: ?[*]u8 = null,
        hStdInput: ?HANDLE = null,
        hStdOutput: ?HANDLE = null,
        hStdError: ?HANDLE = null,
    };

    pub const STARTUPINFOEXW = extern struct {
        StartupInfo: STARTUPINFOW = .{ .cb = @sizeOf(STARTUPINFOEXW) },
        lpAttributeList: ?*anyopaque = null,
    };

    pub const PROCESS_INFORMATION = extern struct {
        hProcess: ?HANDLE = null,
        hThread: ?HANDLE = null,
        dwProcessId: DWORD = 0,
        dwThreadId: DWORD = 0,
    };

    pub const PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE: usize = 0x00020016;
    pub const EXTENDED_STARTUPINFO_PRESENT: DWORD = 0x00080000;
    pub const STARTF_USESHOWWINDOW: DWORD = 0x00000001;
    pub const SW_HIDE: u16 = 0;
    pub const STARTF_USESTDHANDLES: DWORD = 0x00000100;
    pub const CREATE_UNICODE_ENVIRONMENT: DWORD = 0x00000400;
    pub extern "kernel32" fn GetEnvironmentStringsW() callconv(.winapi) ?[*]u16;
    pub extern "kernel32" fn FreeEnvironmentStringsW(penv: [*]u16) callconv(.winapi) BOOL;
    pub const INFINITE: DWORD = 0xFFFFFFFF;

    pub extern "kernel32" fn CreatePipe(hReadPipe: *?HANDLE, hWritePipe: *?HANDLE, lpPipeAttributes: ?*const SECURITY_ATTRIBUTES, nSize: DWORD) callconv(.winapi) BOOL;
    pub extern "kernel32" fn CreatePseudoConsole(size: COORD, hInput: HANDLE, hOutput: HANDLE, dwFlags: DWORD, phPC: *?HPCON) callconv(.winapi) i32;
    pub extern "kernel32" fn ResizePseudoConsole(hPC: HPCON, size: COORD) callconv(.winapi) i32;
    pub extern "kernel32" fn ClosePseudoConsole(hPC: HPCON) callconv(.winapi) void;
    pub extern "kernel32" fn InitializeProcThreadAttributeList(lpAttributeList: ?*anyopaque, dwAttributeCount: DWORD, dwFlags: DWORD, lpSize: *usize) callconv(.winapi) BOOL;
    pub extern "kernel32" fn UpdateProcThreadAttribute(lpAttributeList: *anyopaque, dwFlags: DWORD, Attribute: usize, lpValue: ?*anyopaque, cbSize: usize, lpPreviousValue: ?*anyopaque, lpReturnSize: ?*usize) callconv(.winapi) BOOL;
    pub extern "kernel32" fn DeleteProcThreadAttributeList(lpAttributeList: *anyopaque) callconv(.winapi) void;
    pub extern "kernel32" fn CreateProcessW(lpApplicationName: ?[*:0]const u16, lpCommandLine: ?[*:0]u16, lpProcessAttributes: ?*const SECURITY_ATTRIBUTES, lpThreadAttributes: ?*const SECURITY_ATTRIBUTES, bInheritHandles: BOOL, dwCreationFlags: DWORD, lpEnvironment: ?*anyopaque, lpCurrentDirectory: ?[*:0]const u16, lpStartupInfo: *const STARTUPINFOW, lpProcessInformation: *PROCESS_INFORMATION) callconv(.winapi) BOOL;
    pub extern "kernel32" fn ReadFile(hFile: HANDLE, lpBuffer: [*]u8, nNumberOfBytesToRead: DWORD, lpNumberOfBytesRead: *DWORD, lpOverlapped: ?*anyopaque) callconv(.winapi) BOOL;
    pub extern "kernel32" fn WriteFile(hFile: HANDLE, lpBuffer: [*]const u8, nNumberOfBytesToWrite: DWORD, lpNumberOfBytesWritten: *DWORD, lpOverlapped: ?*anyopaque) callconv(.winapi) BOOL;
    pub extern "kernel32" fn CancelIoEx(hFile: HANDLE, lpOverlapped: ?*anyopaque) callconv(.winapi) BOOL;
    pub extern "kernel32" fn WaitForSingleObject(hHandle: HANDLE, dwMilliseconds: DWORD) callconv(.winapi) DWORD;
    pub extern "kernel32" fn GetExitCodeProcess(hProcess: HANDLE, lpExitCode: *DWORD) callconv(.winapi) BOOL;
    pub extern "kernel32" fn TerminateProcess(hProcess: HANDLE, uExitCode: u32) callconv(.winapi) BOOL;
    pub extern "kernel32" fn CloseHandle(hObject: HANDLE) callconv(.winapi) BOOL;
    pub extern "kernel32" fn SearchPathW(lpPath: ?[*:0]const u16, lpFileName: [*:0]const u16, lpExtension: ?[*:0]const u16, nBufferLength: DWORD, lpBuffer: [*]u16, lpFilePart: ?*?[*:0]u16) callconv(.winapi) DWORD;
} else struct {};

pub const OutputCallback = *const fn (ctx: *anyopaque, session_id: []const u8, chunk: []const u8) void;
pub const ExitCallback = *const fn (ctx: *anyopaque, session_id: []const u8, exit_code: i32) void;
pub const SessionExitCallback = *const fn (ctx: *anyopaque, sess: *PtySession, exit_code: i32) void;

/// Detached workers can still be in callbacks or releasing the last reference
/// after a tab disappears. Their lifetime is independent of the session maps.
const PtyWorkers = struct {
    mu: std.Io.Mutex = .init,
    drained: std.Io.Condition = .init,
    active: usize = 0,

    fn start(self: *PtyWorkers) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        self.active += 1;
    }

    fn finish(self: *PtyWorkers) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        self.active -= 1;
        if (self.active == 0) self.drained.signal(io);
    }

    fn wait(self: *PtyWorkers) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        while (self.active != 0) self.drained.waitUncancelable(io, &self.mu);
    }
};

pub const SpawnOptions = struct {
    pub const EnvOverride = struct { key: [:0]const u8, value: [:0]const u8 };

    shell_path: []const u8 = "",
    cwd: []const u8 = "",
    agent_kind: []const u8 = "shell",
    data_dir: []const u8 = "",
    initial_prompt: []const u8 = "",
    custom_args: []const u8 = "",
    /// Already separated arguments, including labels that contain spaces.
    args: []const []const u8 = &.{},
    env_overrides: []const EnvOverride = &.{},
    title: []const u8 = "",
    cols: u16 = 80,
    rows: u16 = 24,
    login_shell: bool = true,
    on_output: ?OutputCallback = null,
    on_output_ctx: ?*anyopaque = null,
    on_exit: ?SessionExitCallback = null,
    on_exit_ctx: ?*anyopaque = null,
    /// Split-pane ID inside the terminal (docs/terminal-panes.md). Pane 1 is the first pane.
    pane_id: u32 = 1,
    /// Terminal key for KEPHAL_PANE_ID=<pane_scope>:<pane_key>:<pane_id>. Empty sets no variable.
    pane_key: []const u8 = "",
    /// "thread" for session terminals, "cli" for CLI tabs (Go prefix, contract amendment 1).
    pane_scope: []const u8 = "thread",
    workers: ?*PtyWorkers = null,
    /// Unix: run the program under a keeper process (`kephal pty-keeper`) so it
    /// survives a daemon restart. Both must be set: the Kephal executable and the
    /// socket path of the keeper.
    keeper_exe: []const u8 = "",
    keeper_sock: []const u8 = "",

    fn isShell(self: *const SpawnOptions) bool {
        return self.agent_kind.len == 0 or std.ascii.eqlIgnoreCase(self.agent_kind, "shell");
    }
};

pub const StreamDelta = struct {
    bytes: []u8,
    next_cursor: u64,
    seq: i64,
    reset: bool,
    has_more: bool = false,
    exited: bool,
    exit_code: i32,
    cols: u16 = 0,
    rows: u16 = 0,
};

const ResizeMark = struct {
    offset: u64,
    cols: u16,
    rows: u16,
};

/// Bracketed paste mode from the program output (Go terminal
/// screen.bracketedPaste). It finds the plain "ESC [ ? 2004 h" and "l" forms,
/// also when a read boundary splits them.
pub const PasteMode = struct {
    on: bool = false,
    tail: [7]u8 = undefined,
    tail_len: usize = 0,

    const seq = "\x1b[?2004";

    pub fn feed(self: *PasteMode, chunk: []const u8) void {
        // A sequence that starts in the tail ends in the first 8 bytes of chunk.
        var join: [7 + 8]u8 = undefined;
        const head = chunk[0..@min(chunk.len, 8)];
        @memcpy(join[0..self.tail_len], self.tail[0..self.tail_len]);
        @memcpy(join[self.tail_len..][0..head.len], head);
        self.scan(join[0 .. self.tail_len + head.len]);
        self.scan(chunk);
        // Keep the last 7 bytes of tail ++ chunk.
        var all: [7 + 7]u8 = undefined;
        const last = chunk[chunk.len - @min(chunk.len, 7) ..];
        @memcpy(all[0..self.tail_len], self.tail[0..self.tail_len]);
        @memcpy(all[self.tail_len..][0..last.len], last);
        const n = self.tail_len + last.len;
        const keep = @min(n, 7);
        @memcpy(self.tail[0..keep], all[n - keep .. n]);
        self.tail_len = keep;
    }

    fn scan(self: *PasteMode, buf: []const u8) void {
        var pos: usize = 0;
        while (std.mem.indexOfPos(u8, buf, pos, seq)) |i| {
            const end = i + seq.len;
            if (end >= buf.len) return;
            switch (buf[end]) {
                'h' => self.on = true,
                'l' => self.on = false,
                else => {},
            }
            pos = end;
        }
    }
};

/// The bytes that cli.send writes to a terminal (Go cliTerminals.sendInput).
/// kind "text": the value with LF as CR. "paste": CRLF and LF as CR, ESC
/// removed, in 200~/201~ markers when `bracketed`. "keys": space-separated
/// key names (ctrl+c, ctrl+d, ctrl+z, enter, escape or esc); other names are
/// skipped. Another kind gives null (Go sends nothing). Caller frees.
pub fn sendInputAlloc(a: Allocator, kind: []const u8, value: []const u8, bracketed: bool) !?[]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    const k = std.mem.trim(u8, kind, " \t\r\n");
    if (std.ascii.eqlIgnoreCase(k, "text")) {
        for (value) |c| try out.append(a, if (c == '\n') '\r' else c);
    } else if (std.ascii.eqlIgnoreCase(k, "paste")) {
        if (bracketed) try out.appendSlice(a, "\x1b[200~");
        var i: usize = 0;
        while (i < value.len) : (i += 1) {
            const c = value[i];
            if (c == 0x1b) continue;
            if (c == '\r' and i + 1 < value.len and value[i + 1] == '\n') {
                try out.append(a, '\r');
                i += 1;
            } else try out.append(a, if (c == '\n') '\r' else c);
        }
        if (bracketed) try out.appendSlice(a, "\x1b[201~");
    } else if (std.ascii.eqlIgnoreCase(k, "keys")) {
        var it = std.mem.tokenizeAny(u8, value, " \t\r\n");
        while (it.next()) |name| {
            const byte: ?u8 = if (std.ascii.eqlIgnoreCase(name, "ctrl+c"))
                0x03
            else if (std.ascii.eqlIgnoreCase(name, "ctrl+d"))
                0x04
            else if (std.ascii.eqlIgnoreCase(name, "ctrl+z"))
                0x1a
            else if (std.ascii.eqlIgnoreCase(name, "enter"))
                '\r'
            else if (std.ascii.eqlIgnoreCase(name, "escape") or std.ascii.eqlIgnoreCase(name, "esc"))
                0x1b
            else
                null;
            if (byte) |b| try out.append(a, b);
        }
    } else return null;
    return try out.toOwnedSlice(a);
}

test "PasteMode follows DECSET 2004 also across read boundaries" {
    var m: PasteMode = .{};
    m.feed("hello \x1b[?2004h prompt");
    try std.testing.expect(m.on);
    m.feed("out\x1b[?20");
    try std.testing.expect(m.on);
    m.feed("04l more");
    try std.testing.expect(!m.on);
    m.feed("\x1b");
    m.feed("[?2004");
    m.feed("h");
    try std.testing.expect(m.on);
    m.feed("\x1b[?2004l\x1b[?2004h");
    try std.testing.expect(m.on);
}

test "sendInputAlloc encodes text, paste and named keys like Go" {
    const a = std.testing.allocator;
    const t = (try sendInputAlloc(a, "text", "y\n", false)).?;
    defer a.free(t);
    try std.testing.expectEqualStrings("y\r", t);
    const p = (try sendInputAlloc(a, "paste", "a\r\nb\x1bc\n", true)).?;
    defer a.free(p);
    try std.testing.expectEqualStrings("\x1b[200~a\rbc\r\x1b[201~", p);
    const raw = (try sendInputAlloc(a, "paste", "a\nb", false)).?;
    defer a.free(raw);
    try std.testing.expectEqualStrings("a\rb", raw);
    const k = (try sendInputAlloc(a, "keys", "Ctrl+C enter ctrl+d ctrl+z esc escape f13", false)).?;
    defer a.free(k);
    try std.testing.expectEqualStrings("\x03\r\x04\x1a\x1b\x1b", k);
    try std.testing.expectEqual(@as(?[]u8, null), try sendInputAlloc(a, "mouse", "x", false));
}

pub const PtySession = struct {
    allocator: Allocator,
    id: []u8,
    // Managed terminal IDs change across workspace switches. The owner
    // follows the primary pane and is only accessed under PtyManager.mu.
    thread_owner: ?[64]u8 = null,
    cwd: []u8,
    title: []u8,
    master_fd: if (is_windows) ?*anyopaque else std.c.fd_t,
    child_pid: if (is_windows) u32 else std.c.pid_t,
    win_mu: std.Io.Mutex = .init,
    win_started: std.Io.Event = .unset,
    win_status_ready: std.Io.Event = .unset,
    callback_mu: std.Io.Mutex = .init,
    // A single input or VT reply may take several writes. Shutdown must
    // remain able to wake a blocked writer without acquiring this lock.
    write_mu: std.Io.Mutex = .init,
    writer: InputWriter = .{},
    win_hpc: if (is_windows) ?win_pty.HPCON else void = if (is_windows) null else {},
    win_in_write: if (is_windows) ?win_pty.HANDLE else void = if (is_windows) null else {},
    win_out_read: if (is_windows) ?win_pty.HANDLE else void = if (is_windows) null else {},
    win_proc: if (is_windows) ?win_pty.HANDLE else void = if (is_windows) null else {},
    cols: u16,
    rows: u16,
    resize_marks: [32]ResizeMark = undefined,
    resize_mark_len: usize = 0,
    ring: RingBuffer,
    loc: location.LocationTracker,
    total_bytes: u64 = 0,
    seq: i64 = 1,
    mu: std.Io.Mutex = .init,
    cv: std.Io.Condition = .init,
    ref_count: std.atomic.Value(usize) = .init(1),
    closed: std.atomic.Value(bool) = .init(false),
    wake_pipe: [2]c_int = .{ -1, -1 },
    force_stop: std.atomic.Value(bool) = .init(false),
    exited: std.atomic.Value(bool) = .init(false),
    exit_code: std.atomic.Value(i32) = .init(0),
    on_output: ?OutputCallback = null,
    on_output_ctx: ?*anyopaque = null,
    on_exit: ?SessionExitCallback = null,
    on_exit_ctx: ?*anyopaque = null,
    /// Split-pane state. The PtyManager writes it under its mutex through noteLayout;
    /// the stream reads it lock-free and sends a heartbeat when layout_rev changes.
    pane_id: u32 = 1,
    pane_active: std.atomic.Value(u32) = .init(1),
    pane_layout_rev: std.atomic.Value(u64) = .init(1),
    /// True after the pane left the layout (closePane or exit removal).
    /// The pane stream sends a last update with ended=true and ends.
    pane_removed: std.atomic.Value(bool) = .init(false),
    /// Bracketed paste mode of the program (DECSET 2004). Guarded by mu.
    paste_mode: PasteMode = .{},
    /// The keeper process when this daemon forked it. It is the parent of the
    /// program and exits with the exit code of the program.
    keeper_pid: if (is_windows) u32 else std.c.pid_t = 0,
    /// The socket to a keeper that this daemon took over after a restart. The
    /// keeper writes the exit code of the program to it.
    keeper_sock: c_int = -1,
    /// True after a daemon shutdown left the program running in its keeper.
    /// stop() then changes nothing.
    detached: std.atomic.Value(bool) = .init(false),

    pub fn hasKeeper(self: *const PtySession) bool {
        return self.keeper_pid > 0 or self.keeper_sock >= 0;
    }

    pub fn retain(self: *PtySession) void {
        _ = self.ref_count.fetchAdd(1, .acq_rel);
    }

    pub fn release(self: *PtySession) void {
        if (self.ref_count.fetchSub(1, .acq_rel) == 1) {
            if (is_windows) {
                if (self.win_hpc) |h| win_pty.ClosePseudoConsole(h);
                if (self.win_in_write) |h| _ = win_pty.CloseHandle(h);
                if (self.win_out_read) |h| _ = win_pty.CloseHandle(h);
                if (self.win_proc) |h| _ = win_pty.CloseHandle(h);
            }
            if (!is_windows) {
                unix_pty.closePipe(self.wake_pipe);
                keeper.closeFd(self.keeper_sock);
            }
            self.ring.deinit(self.allocator);
            self.allocator.free(self.writer.initial);
            self.allocator.free(self.id);
            self.allocator.free(self.cwd);
            self.allocator.free(self.title);
            self.allocator.destroy(self);
        }
    }

    fn closeWinHpc(self: *PtySession) void {
        if (!is_windows) return;
        const io = std.Io.Threaded.global_single_threaded.io();
        self.win_mu.lockUncancelable(io);
        const hpc = self.win_hpc;
        self.win_hpc = null;
        self.win_mu.unlock(io);
        if (hpc) |h| win_pty.ClosePseudoConsole(h);
    }

    fn spawnWorker(self: *PtySession, workers: ?*PtyWorkers, comptime run: fn (*PtySession) void) !std.Thread {
        const Worker = struct {
            session: *PtySession,
            group: ?*PtyWorkers,

            fn main(worker: @This()) void {
                defer worker.finish();
                run(worker.session);
            }

            fn finish(worker: @This()) void {
                // The final release can destroy the session using the manager's allocator.
                worker.session.release();
                if (worker.group) |group| group.finish();
            }
        };
        const worker: Worker = .{ .session = self, .group = workers };
        self.retain();
        if (workers) |group| group.start();
        errdefer worker.finish();
        return std.Thread.spawn(shared.worker_thread, Worker.main, .{worker});
    }

    fn winWaitLoop(self: *PtySession) void {
        if (!is_windows) return;
        if (self.win_proc) |proc| {
            _ = win_pty.WaitForSingleObject(proc, win_pty.INFINITE);
            var code: win_pty.DWORD = 0;
            if (win_pty.GetExitCodeProcess(proc, &code) != 0) {
                self.exit_code.store(@bitCast(code), .release);
            }
        }
        self.win_status_ready.set(std.Io.Threaded.global_single_threaded.io());
        self.closeWinHpc();
    }

    /// Backwards-compatible simple spawn signature used by existing tests.
    pub fn spawn(a: Allocator, id: []const u8, shell: []const u8, cwd: []const u8, cols: u16, rows: u16, cb: ?OutputCallback, cb_ctx: ?*anyopaque) !*PtySession {
        return spawnEx(a, id, .{
            .shell_path = shell,
            .cwd = cwd,
            .agent_kind = "shell",
            .cols = cols,
            .rows = rows,
            .login_shell = false,
            .on_output = cb,
            .on_output_ctx = cb_ctx,
        });
    }

    // Prepare every allocation before a child is launched or a keeper hands
    // over its descriptors. A prepared session can already be released.
    fn prepare(a: Allocator, id: []const u8, opts: SpawnOptions, cwd: []const u8, default_title: []const u8, cols: u16, rows: u16) !*PtySession {
        const self = try a.create(PtySession);
        errdefer a.destroy(self);
        const id_copy = try a.dupe(u8, id);
        errdefer a.free(id_copy);
        const cwd_copy = try a.dupe(u8, cwd);
        errdefer a.free(cwd_copy);
        const title = try a.dupe(u8, if (opts.title.len > 0) opts.title else default_title);
        errdefer a.free(title);
        self.* = .{
            .allocator = a,
            .id = id_copy,
            .cwd = cwd_copy,
            .title = title,
            .master_fd = if (is_windows) null else -1,
            .child_pid = 0,
            .cols = cols,
            .rows = rows,
            .ring = try RingBuffer.init(a, default_ring_bytes),
            .loc = location.LocationTracker.init(title, cwd_copy),
            .on_output = opts.on_output,
            .on_output_ctx = opts.on_output_ctx,
            .on_exit = opts.on_exit,
            .on_exit_ctx = opts.on_exit_ctx,
            .pane_id = opts.pane_id,
        };
        self.recordResizeMarkLocked(0, cols, rows);
        return self;
    }

    // A shell gets its command as terminal input. Agent commands already
    // include their prompt on the command line, and adoption must not replay it.
    fn prepareInitialInput(self: *PtySession, opts: *const SpawnOptions) !void {
        if (opts.isShell() and opts.initial_prompt.len > 0)
            self.writer.initial = try std.mem.concat(self.allocator, u8, &.{ opts.initial_prompt, "\r" });
    }

    fn spawnReader(self: *PtySession, workers: ?*PtyWorkers) !std.Thread {
        // Reserve the writer before reporting success. It waits for the
        // reader to start, so a failed launch cannot run the initial command.
        if (self.writer.initial.len > 0) try InputWriter.start(self);
        errdefer InputWriter.finish(self);
        return self.spawnWorker(workers, readLoop);
    }

    pub fn spawnEx(a: Allocator, id: []const u8, opts: SpawnOptions) !*PtySession {
        if (is_windows) return spawnExWindows(a, id, opts);
        var master: c_int = -1;
        var slave: c_int = -1;
        var ws: WinSize = .{
            .ws_row = if (opts.rows > 0) opts.rows else 24,
            .ws_col = if (opts.cols > 0) opts.cols else 80,
        };
        if (unix_pty.openpty(&master, &slave, null, null, &ws) != 0) return error.OpenPtyFailed;
        errdefer {
            if (master >= 0) _ = std.c.close(master);
            if (slave >= 0) _ = std.c.close(slave);
        }
        try unix_pty.makeNonBlocking(master);

        const shell_str = if (opts.shell_path.len > 0) opts.shell_path else defaultUnixShell();
        const shell_z = try a.dupeSentinel(u8, shell_str, 0);
        defer a.free(shell_z);

        const resolved_cwd = if (opts.cwd.len > 0) opts.cwd else homeDir();
        const cwd_z: ?[:0]u8 = if (resolved_cwd.len > 0) try a.dupeSentinel(u8, resolved_cwd, 0) else null;
        defer if (cwd_z) |c| a.free(c);

        // Build PATH augmentation before fork so child does zero allocations.
        const augmented_path = try buildAugmentedPathZ(a);
        defer if (augmented_path) |p| a.free(p);
        const pane_env_z: ?[:0]u8 = if (opts.pane_key.len > 0)
            try std.fmt.allocPrintSentinel(a, "{s}:{s}:{d}", .{ opts.pane_scope, opts.pane_key, opts.pane_id }, 0)
        else
            null;
        defer if (pane_env_z) |p| a.free(p);

        const is_shell = opts.isShell();
        const login_argv0: ?[:0]u8 = if (is_shell and opts.login_shell)
            try std.fmt.allocPrintSentinel(a, "-{s}", .{std.fs.path.basename(shell_str)}, 0)
        else
            null;
        defer if (login_argv0) |s| a.free(s);

        const agent_is_nu = isNushell(shell_str);
        const agent_cmd_z: ?[:0]u8 = if (!is_shell) blk: {
            const resolved_bin = try resolveAgentBinaryAlloc(a, opts.data_dir, opts.agent_kind);
            defer a.free(resolved_bin);
            break :blk if (agent_is_nu)
                try buildNushellAgentCommandZ(a, resolved_bin, opts.initial_prompt)
            else
                try buildPosixAgentCommandZ(a, resolved_bin, opts.initial_prompt);
        } else null;
        defer if (agent_cmd_z) |s| a.free(s);

        // Optional custom shell args split on whitespace (max 16 args).
        var custom_arg_buf: [16][:0]u8 = undefined;
        var custom_arg_count: usize = 0;
        defer for (custom_arg_buf[0..custom_arg_count]) |arg| a.free(arg);
        if (is_shell and opts.args.len > 0) {
            if (opts.args.len > custom_arg_buf.len) return error.TooManyArguments;
            for (opts.args) |arg| {
                custom_arg_buf[custom_arg_count] = try a.dupeSentinel(u8, arg, 0);
                custom_arg_count += 1;
            }
        } else if (is_shell and opts.custom_args.len > 0) {
            var it = std.mem.tokenizeAny(u8, opts.custom_args, " \t");
            while (it.next()) |tok| {
                if (custom_arg_count >= custom_arg_buf.len) break;
                custom_arg_buf[custom_arg_count] = try a.dupeSentinel(u8, tok, 0);
                custom_arg_count += 1;
            }
        }

        // A keeper (CLI tab primary pane): the daemon forks the keeper, the keeper
        // forks the program and then becomes `kephal pty-keeper`. The program pid
        // comes back through a pipe. The strings are made before the fork.
        const keeper_exe_z: ?[:0]u8 = if (opts.keeper_exe.len > 0 and opts.keeper_sock.len > 0) try a.dupeSentinel(u8, opts.keeper_exe, 0) else null;
        defer if (keeper_exe_z) |k| a.free(k);
        const keeper_sock_z: ?[:0]u8 = if (keeper_exe_z != null) try a.dupeSentinel(u8, opts.keeper_sock, 0) else null;
        defer if (keeper_sock_z) |k| a.free(k);
        const self = try prepare(a, id, opts, resolved_cwd, std.fs.path.basename(shell_str), ws.ws_col, ws.ws_row);
        errdefer self.release();
        try self.prepareInitialInput(&opts);
        self.wake_pipe = try unix_pty.wakePipe();

        var keeper_pid: std.c.pid_t = 0;
        const pid: std.c.pid_t = pid: {
            const kz = keeper_exe_z orelse break :pid std.c.fork();
            var pp: [2]std.c.fd_t = .{ -1, -1 };
            if (std.c.pipe(&pp) != 0) return error.ForkFailed;
            const k = std.c.fork();
            if (k < 0) {
                _ = std.c.close(pp[0]);
                _ = std.c.close(pp[1]);
                return error.ForkFailed;
            }
            if (k == 0) {
                // The keeper: its own session, so a signal to the daemon group
                // never reaches it.
                _ = std.c.close(pp[0]);
                _ = unix_pty.setsid();
                const g = std.c.fork();
                if (g == 0) {
                    _ = std.c.close(pp[1]);
                    break :pid 0; // the program: the child code below
                }
                keeper.blockStopRequests();
                while (g > 0 and std.c.write(pp[1], @ptrCast(&g), @sizeOf(std.c.pid_t)) < 0) {
                    if (std.c.errno(-1) != .INTR) break;
                }
                _ = std.c.close(pp[1]);
                if (g < 0) std.c._exit(127);
                _ = std.c.close(slave);
                var kfd: c_int = 3;
                while (kfd < 1024) : (kfd += 1) {
                    if (kfd != master) _ = std.c.close(kfd);
                }
                var pid_buf: [24]u8 = undefined;
                var fd_buf: [24]u8 = undefined;
                const pid_z = std.fmt.bufPrintSentinel(&pid_buf, "{d}", .{g}, 0) catch std.c._exit(127);
                const fd_z = std.fmt.bufPrintSentinel(&fd_buf, "{d}", .{master}, 0) catch std.c._exit(127);
                const kargv = [_:null]?[*:0]const u8{ kz.ptr, "pty-keeper", "--sock", keeper_sock_z.?.ptr, "--pid", pid_z.ptr, "--master-fd", fd_z.ptr, null };
                _ = unix_pty.execvp(kz.ptr, &kargv);
                std.c._exit(127);
            }
            keeper_pid = k;
            _ = std.c.close(pp[1]);
            var g: std.c.pid_t = -1;
            const got = std.posix.read(pp[0], std.mem.asBytes(&g)) catch 0;
            _ = std.c.close(pp[0]);
            if (got != @sizeOf(std.c.pid_t) or g <= 0) {
                var st: c_int = 0;
                _ = unix_pty.waitpid(k, &st, 0);
                return error.ForkFailed;
            }
            break :pid g;
        };
        if (pid < 0) return error.ForkFailed;
        if (pid == 0) {
            _ = std.c.close(master);
            _ = unix_pty.setsid();
            _ = unix_pty.ioctl(slave, unix_pty.TIOCSCTTY, @as(c_int, 0));
            _ = unix_pty.dup2(slave, 0);
            _ = unix_pty.dup2(slave, 1);
            _ = unix_pty.dup2(slave, 2);
            if (slave > 2) _ = std.c.close(slave);
            // Close any inherited daemon sockets/SQLite/PTY fds so child doesn't pin them open.
            var fd: c_int = 3;
            while (fd < 1024) : (fd += 1) {
                _ = std.c.close(fd);
            }
            if (cwd_z) |c| _ = unix_pty.chdir(c.ptr);

            _ = unix_pty.setenv("TERM", "xterm-256color", 1);
            _ = unix_pty.setenv("COLORTERM", "truecolor", 1);
            _ = unix_pty.setenv("TERM_PROGRAM", "Kephal", 1);
            if (std.c.getenv("LANG") == null) _ = unix_pty.setenv("LANG", "en_US.UTF-8", 0);
            if (augmented_path) |p| _ = unix_pty.setenv("PATH", p.ptr, 1);
            if (pane_env_z) |p| _ = unix_pty.setenv("KEPHAL_PANE_ID", p.ptr, 1);
            for (opts.env_overrides) |pair| {
                if (unix_pty.setenv(pair.key.ptr, pair.value.ptr, 1) != 0) std.c._exit(127);
            }
            if (std.ascii.eqlIgnoreCase(opts.agent_kind, "codex")) {
                if (unix_pty.unsetenv("CODEX_THREAD_ID") != 0 or unix_pty.unsetenv("CODEX_SESSION_ID") != 0) std.c._exit(127);
            }

            if (agent_cmd_z) |cmd| {
                if (agent_is_nu) {
                    const dash_l = "-l";
                    const dash_c = "-c";
                    const argv = [_:null]?[*:0]const u8{ shell_z.ptr, dash_l.ptr, dash_c.ptr, cmd.ptr, null };
                    _ = unix_pty.execvp(shell_z.ptr, &argv);
                } else {
                    const dash_lc = "-lc";
                    const argv = [_:null]?[*:0]const u8{ shell_z.ptr, dash_lc.ptr, cmd.ptr, null };
                    _ = unix_pty.execvp(shell_z.ptr, &argv);
                }
            } else if (custom_arg_count > 0) {
                var argv: [18]?[*:0]const u8 = @splat(null);
                argv[0] = if (login_argv0) |la| la.ptr else shell_z.ptr;
                for (custom_arg_buf[0..custom_arg_count], 0..) |arg, idx| {
                    argv[idx + 1] = arg.ptr;
                }
                _ = unix_pty.execvp(shell_z.ptr, @ptrCast(&argv));
            } else {
                const argv0 = if (login_argv0) |la| la.ptr else shell_z.ptr;
                const argv = [_:null]?[*:0]const u8{ argv0, null };
                _ = unix_pty.execvp(shell_z.ptr, &argv);
            }
            std.c._exit(127);
        }
        _ = std.c.close(slave);
        slave = -1;

        self.master_fd = master;
        self.child_pid = pid;
        self.keeper_pid = keeper_pid;
        const t = self.spawnReader(opts.workers) catch |err| {
            // No reader took ownership of waitpid or the master.
            self.stop(true);
            self.finishUnix();
            master = -1;
            return err;
        };
        t.detach();
        return self;
    }

    /// Takes over a program that runs under a keeper (after a daemon restart):
    /// the PTY master and the pid come from keeper.claim, nothing is forked.
    pub fn adopt(a: Allocator, id: []const u8, claimed: keeper.Claimed, opts: SpawnOptions) !*PtySession {
        if (is_windows) return error.Unsupported;
        const self = try prepare(a, id, opts, opts.cwd, "Terminal", opts.cols, opts.rows);
        errdefer self.release();
        self.wake_pipe = try unix_pty.wakePipe();
        // Older keepers may hand us a blocking master.
        try unix_pty.makeNonBlocking(claimed.master);
        self.master_fd = claimed.master;
        self.child_pid = claimed.pid;
        self.keeper_sock = claimed.sock;
        // On failure the caller still owns both descriptors from claim().
        errdefer self.keeper_sock = -1;
        const t = try self.spawnReader(opts.workers);
        t.detach();
        return self;
    }

    fn spawnExWindows(a: Allocator, id: []const u8, opts: SpawnOptions) !*PtySession {
        if (!is_windows) return error.UnsupportedPlatform;
        const cols: u16 = @max(@as(u16, 2), if (opts.cols > 0) opts.cols else 80);
        const rows: u16 = @max(@as(u16, 2), if (opts.rows > 0) opts.rows else 24);

        const owned_def_shell: ?[]u8 = if (opts.shell_path.len == 0) try defaultShellAlloc(a) else null;
        defer if (owned_def_shell) |s| a.free(s);
        const shell_str = if (opts.shell_path.len > 0) opts.shell_path else owned_def_shell.?;

        const resolved_cwd = if (opts.cwd.len > 0) opts.cwd else homeDir();
        var args: std.ArrayList(u8) = .empty;
        defer args.deinit(a);
        for (opts.args, 0..) |arg, i| {
            if (i != 0) try args.append(a, ' ');
            try appendWinDoubleQuoted(a, &args, arg);
        }
        const cmdline_utf8 = try buildWindowsCommandLineAlloc(a, opts.data_dir, shell_str, opts.agent_kind, opts.initial_prompt, if (opts.args.len > 0) args.items else opts.custom_args);
        defer a.free(cmdline_utf8);
        const cmdline_w = try std.unicode.wtf8ToWtf16LeAllocZ(a, cmdline_utf8);
        defer a.free(cmdline_w);

        const cwd_w: ?[:0]u16 = if (resolved_cwd.len > 0) try std.unicode.wtf8ToWtf16LeAllocZ(a, resolved_cwd) else null;
        defer if (cwd_w) |c| a.free(c);

        const self = try prepare(a, id, opts, resolved_cwd, std.fs.path.basename(shell_str), cols, rows);
        errdefer self.release();
        try self.prepareInitialInput(&opts);
        var pty_in_read: ?win_pty.HANDLE = null;
        var pty_in_write: ?win_pty.HANDLE = null;
        var pty_out_read: ?win_pty.HANDLE = null;
        var pty_out_write: ?win_pty.HANDLE = null;

        if (win_pty.CreatePipe(&pty_in_read, &pty_in_write, null, 0) == 0) return error.OpenPtyFailed;
        errdefer {
            if (pty_in_read) |h| _ = win_pty.CloseHandle(h);
            if (pty_in_write) |h| _ = win_pty.CloseHandle(h);
        }
        if (win_pty.CreatePipe(&pty_out_read, &pty_out_write, null, 0) == 0) return error.OpenPtyFailed;
        errdefer {
            if (pty_out_read) |h| _ = win_pty.CloseHandle(h);
            if (pty_out_write) |h| _ = win_pty.CloseHandle(h);
        }

        var hpc: ?win_pty.HPCON = null;
        const hr = win_pty.CreatePseudoConsole(
            .{ .X = @intCast(cols), .Y = @intCast(rows) },
            pty_in_read.?,
            pty_out_write.?,
            0,
            &hpc,
        );
        if (hr < 0 or hpc == null) return error.OpenPtyFailed;
        errdefer if (hpc) |h| win_pty.ClosePseudoConsole(h);

        // ConPTY duplicated its pipe ends; close ours immediately so ReadFile observes EOF on close.
        _ = win_pty.CloseHandle(pty_in_read.?);
        pty_in_read = null;
        _ = win_pty.CloseHandle(pty_out_write.?);
        pty_out_write = null;

        var attr_size: usize = 0;
        _ = win_pty.InitializeProcThreadAttributeList(null, 1, 0, &attr_size);
        if (attr_size == 0) return error.OpenPtyFailed;
        const attr_buf = try a.alignedAlloc(u8, .@"8", attr_size);
        defer a.free(attr_buf);
        if (win_pty.InitializeProcThreadAttributeList(attr_buf.ptr, 1, 0, &attr_size) == 0) return error.OpenPtyFailed;
        defer win_pty.DeleteProcThreadAttributeList(attr_buf.ptr);

        if (win_pty.UpdateProcThreadAttribute(
            attr_buf.ptr,
            0,
            win_pty.PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE,
            hpc.?,
            @sizeOf(win_pty.HPCON),
            null,
            null,
        ) == 0) return error.OpenPtyFailed;

        var si_ex: win_pty.STARTUPINFOEXW = .{
            .StartupInfo = .{
                .cb = @sizeOf(win_pty.STARTUPINFOEXW),
                // The shell must stay connected to ConPTY for in-app terminal I/O.
                .dwFlags = win_pty.STARTF_USESTDHANDLES | win_pty.STARTF_USESHOWWINDOW,
                .wShowWindow = win_pty.SW_HIDE,
                .hStdInput = null,
                .hStdOutput = null,
                .hStdError = null,
            },
            .lpAttributeList = attr_buf.ptr,
        };
        var pi: win_pty.PROCESS_INFORMATION = .{};
        const env_block = if (opts.env_overrides.len > 0 or opts.pane_key.len > 0) blk: {
            var env = try (std.process.Environ{ .block = .global }).createMap(a);
            defer env.deinit();
            for (opts.env_overrides) |pair| try env.put(pair.key, pair.value);
            if (std.ascii.eqlIgnoreCase(opts.agent_kind, "codex")) {
                _ = env.swapRemove("CODEX_THREAD_ID");
                _ = env.swapRemove("CODEX_SESSION_ID");
            }
            if (opts.pane_key.len > 0) {
                const pane_value = try std.fmt.allocPrint(a, "{s}:{s}:{d}", .{ opts.pane_scope, opts.pane_key, opts.pane_id });
                defer a.free(pane_value);
                try env.put("KEPHAL_PANE_ID", pane_value);
            }
            break :blk try env.createWindowsBlock(a, .{});
        } else null;
        defer if (env_block) |block| block.deinit(a);
        const create_unicode_environment = 0x00000400;
        if (win_pty.CreateProcessW(
            null,
            cmdline_w.ptr,
            null,
            null,
            0,
            win_pty.EXTENDED_STARTUPINFO_PRESENT | @as(u32, if (env_block != null) create_unicode_environment else 0),
            if (env_block) |block| @ptrCast(@constCast(block.slice.ptr)) else null,
            if (cwd_w) |c| c.ptr else null,
            &si_ex.StartupInfo,
            &pi,
        ) == 0) return error.ForkFailed;
        if (pi.hThread) |th| _ = win_pty.CloseHandle(th);

        self.child_pid = pi.dwProcessId;
        self.win_proc = pi.hProcess;
        self.win_hpc = hpc;
        self.win_in_write = pty_in_write;
        self.win_out_read = pty_out_read;
        hpc = null;
        pty_in_write = null;
        pty_out_read = null;

        // No callback may run until both workers own their references. If
        // watcher startup fails, release the reader only to drain and join it
        // before returning the callback context to the caller.
        const io = std.Io.Threaded.global_single_threaded.io();
        const reader = self.spawnReader(opts.workers) catch |err| {
            if (self.win_out_read) |handle| _ = win_pty.CloseHandle(handle);
            self.win_out_read = null;
            self.stop(true);
            return err;
        };

        const watcher = self.spawnWorker(opts.workers, winWaitLoop) catch |err| {
            self.closed.store(true, .release);
            self.win_started.set(io);
            self.stop(true);
            reader.join();
            return err;
        };
        self.win_started.set(io);
        reader.detach();
        watcher.detach();
        return self;
    }

    /// Minimal ECMA-48 / VT500 stream scanner that answers stateless terminal
    /// capability queries (DA1, DA2, DSR-5, XTVERSION) directly on the PTY.
    /// Read queries in stream order even before a GUI attaches (e.g. the
    /// fish startup DA1 probe). Sending replies must not stall the reader.
    pub const VtQueryResponder = struct {
        // Queue a whole answer in a single byte, with no references into
        // the reader's reusable output buffer.
        pub const Reply = enum(u8) {
            da1,
            da2,
            status,
            xtversion,

            pub fn bytes(self: Reply) []const u8 {
                return switch (self) {
                    .da1 => "\x1b[?62;22c",
                    .da2 => "\x1b[>1;0;0c",
                    .status => "\x1b[0n",
                    .xtversion => "\x1bP>|Kephal\x1b\\",
                };
            }
        };

        state: State = .ground,
        prefix: u8 = 0,
        params: [24]u8 = undefined,
        param_len: usize = 0,
        has_inter: bool = false,
        overflow: bool = false,

        const State = enum { ground, esc, esc_inter, csi, str_body, str_esc };

        fn resetCsi(self: *VtQueryResponder) void {
            self.prefix = 0;
            self.param_len = 0;
            self.has_inter = false;
            self.overflow = false;
        }

        pub fn feed(self: *VtQueryResponder, bytes: []const u8, ctx: anytype, comptime emit: fn (@TypeOf(ctx), Reply) void) void {
            for (bytes) |b| {
                if (b == 0x18 or b == 0x1a) {
                    self.state = .ground;
                    continue;
                }
                if (b == 0x1b) {
                    if (self.state == .str_body) {
                        self.state = .str_esc;
                    } else {
                        self.resetCsi();
                        self.state = .esc;
                    }
                    continue;
                }
                switch (self.state) {
                    .ground => {},
                    .esc => switch (b) {
                        '[' => {
                            self.resetCsi();
                            self.state = .csi;
                        },
                        ']', 'P', 'X', '^', '_' => self.state = .str_body,
                        0x20...0x2f => self.state = .esc_inter,
                        else => self.state = .ground,
                    },
                    .esc_inter => switch (b) {
                        0x20...0x2f => {},
                        else => self.state = .ground,
                    },
                    .str_body => {
                        if (b == 0x07) self.state = .ground;
                    },
                    .str_esc => switch (b) {
                        '\\' => self.state = .ground,
                        0x07 => self.state = .ground,
                        else => self.state = .str_body,
                    },
                    .csi => {
                        if (b < 0x20) continue; // C0 controls execute within CSI without aborting it.
                        if (b >= 0x40 and b <= 0x7e) {
                            const params = self.params[0..self.param_len];
                            const reply: ?Reply = if (!self.overflow and !self.has_inter) blk: {
                                if (b == 'c' and self.prefix == 0 and (params.len == 0 or std.mem.eql(u8, params, "0")))
                                    break :blk .da1;
                                if (b == 'c' and self.prefix == '>' and (params.len == 0 or std.mem.eql(u8, params, "0")))
                                    break :blk .da2;
                                if (b == 'n' and self.prefix == 0 and std.mem.eql(u8, params, "5"))
                                    break :blk .status;
                                if (b == 'q' and self.prefix == '>' and (params.len == 0 or std.mem.eql(u8, params, "0")))
                                    break :blk .xtversion;
                                break :blk null;
                            } else null;
                            self.state = .ground;
                            if (reply) |r| emit(ctx, r);
                        } else if (b >= 0x20 and b <= 0x2f) {
                            self.has_inter = true;
                        } else if (b >= 0x3c and b <= 0x3f and self.param_len == 0 and !self.has_inter and self.prefix == 0) {
                            self.prefix = b;
                        } else if ((b >= '0' and b <= '9') or b == ';' or b == ':') {
                            if (self.has_inter) {
                                self.overflow = true;
                            } else if (self.param_len < self.params.len) {
                                self.params[self.param_len] = b;
                                self.param_len += 1;
                            } else {
                                self.overflow = true;
                            }
                        } else {
                            self.state = .ground;
                        }
                    },
                }
            }
        }
    };

    /// Streaming zero-allocation filter that strips `OSC 133;A` (`\x1b]133;A[;...](BEL|ST)`)
    /// from Windows ConPTY output.
    ///
    /// Windows ConPTY (`OpenConsole.exe`) does not model FinalTerm `OSC 133;A` `fresh-line`
    /// cursor movement: during Reedline/Nushell prompt redraws it positions the cursor at
    /// column `cols - 1` on the bottom row (`CSI <cols>C` / `CUP <rows>;<2*cols+1>`) and
    /// flushes `OSC 133;A` right before repositioning back to the prompt row. Strict VT
    /// emulators such as `libghostty-vt` execute `fresh-line` (`\r\n`) on `OSC 133;A` when
    /// `cursor.x > 0`, scrolling the entire screen up by one line on every keystroke.
    /// Other `OSC 133` marks (`P`/`B`/`C`/`D`) and all other OSC sequences pass untouched.
    pub const ConPtyOsc133AFilter = struct {
        state: State = .ground,
        pending: [target.len]u8 = undefined,
        pending_len: usize = 0,

        const target = "\x1b]133;A";
        const State = enum { ground, match_prefix, after_a, after_a_esc, drop_osc, drop_osc_esc };

        fn emitByte(out: []u8, n: *usize, b: u8) void {
            out[n.*] = b;
            n.* += 1;
        }

        fn flushPending(self: *ConPtyOsc133AFilter, out: []u8, n: *usize) void {
            if (self.pending_len > 0) {
                @memcpy(out[n.* .. n.* + self.pending_len], self.pending[0..self.pending_len]);
                n.* += self.pending_len;
                self.pending_len = 0;
            }
        }

        /// Filter `in` into `out` (`out.len` must be at least `in.len + target.len + 1`).
        pub fn filterBuf(self: *ConPtyOsc133AFilter, in: []const u8, out: []u8) []const u8 {
            var n: usize = 0;
            for (in) |b| {
                switch (self.state) {
                    .ground => {
                        if (b == 0x1b) {
                            self.pending[0] = 0x1b;
                            self.pending_len = 1;
                            self.state = .match_prefix;
                        } else {
                            emitByte(out, &n, b);
                        }
                    },
                    .match_prefix => {
                        if (b == target[self.pending_len]) {
                            self.pending[self.pending_len] = b;
                            self.pending_len += 1;
                            if (self.pending_len == target.len) self.state = .after_a;
                        } else if (b == 0x1b) {
                            self.flushPending(out, &n);
                            self.pending[0] = 0x1b;
                            self.pending_len = 1;
                        } else {
                            self.flushPending(out, &n);
                            emitByte(out, &n, b);
                            self.state = .ground;
                        }
                    },
                    .after_a => {
                        if (b == 0x07) {
                            self.pending_len = 0;
                            self.state = .ground;
                        } else if (b == ';') {
                            self.pending_len = 0;
                            self.state = .drop_osc;
                        } else if (b == 0x1b) {
                            self.state = .after_a_esc;
                        } else {
                            self.flushPending(out, &n);
                            emitByte(out, &n, b);
                            self.state = .ground;
                        }
                    },
                    .after_a_esc => {
                        if (b == '\\') {
                            self.pending_len = 0;
                            self.state = .ground;
                        } else {
                            self.flushPending(out, &n);
                            if (b == ']') {
                                self.pending[0] = 0x1b;
                                self.pending[1] = ']';
                                self.pending_len = 2;
                                self.state = .match_prefix;
                            } else if (b == 0x1b) {
                                emitByte(out, &n, 0x1b);
                                self.pending[0] = 0x1b;
                                self.pending_len = 1;
                                self.state = .match_prefix;
                            } else {
                                emitByte(out, &n, 0x1b);
                                emitByte(out, &n, b);
                                self.state = .ground;
                            }
                        }
                    },
                    .drop_osc => {
                        if (b == 0x07) {
                            self.state = .ground;
                        } else if (b == 0x1b) {
                            self.state = .drop_osc_esc;
                        }
                    },
                    .drop_osc_esc => {
                        if (b == '\\' or b == 0x07) {
                            self.state = .ground;
                        } else if (b == 0x1b) {
                            // stay in drop_osc_esc
                        } else if (b == ']') {
                            self.pending[0] = 0x1b;
                            self.pending[1] = ']';
                            self.pending_len = 2;
                            self.state = .match_prefix;
                        } else {
                            // ECMA-48: unexpected ESC aborts the OSC string and starts a new sequence.
                            emitByte(out, &n, 0x1b);
                            emitByte(out, &n, b);
                            self.state = .ground;
                        }
                    },
                }
            }
            return out[0..n];
        }
    };

    fn wakeIo(self: *PtySession) void {
        // Leave the byte in the pipe so readers and writers all see shutdown.
        while (std.c.write(self.wake_pipe[1], "x", 1) < 0) {
            if (std.c.errno(-1) != .INTR) return;
        }
    }

    const UnixReady = enum { ready, hangup, stopped };

    fn waitUnix(self: *PtySession, fd: c_int, events: i16) UnixReady {
        var fds = [_]std.posix.pollfd{
            .{ .fd = fd, .events = events, .revents = 0 },
            .{ .fd = self.wake_pipe[0], .events = std.posix.POLL.IN, .revents = 0 },
        };
        _ = std.posix.poll(&fds, -1) catch return .stopped;
        if (fds[1].revents != 0) return .stopped;
        if (fds[0].revents & (std.posix.POLL.HUP | std.posix.POLL.ERR) != 0) return .hangup;
        return if (fds[0].revents & events != 0) .ready else .stopped;
    }

    fn readUnix(self: *PtySession, buf: []u8) usize {
        while (true) {
            const state = self.waitUnix(self.master_fd, std.posix.POLL.IN);
            if (state == .stopped) return 0;
            // A hangup can arrive with unread bytes and no POLLIN. Drain
            // those bytes, but never spin on a persistent, empty hangup.
            const n = std.c.read(self.master_fd, buf.ptr, buf.len);
            if (n >= 0) return @intCast(n);
            switch (std.c.errno(n)) {
                .INTR => continue,
                .AGAIN => if (state == .hangup) return 0,
                else => return 0,
            }
        }
    }

    fn writeUnix(self: *PtySession, data: []const u8) !void {
        const io = std.Io.Threaded.global_single_threaded.io();
        var pos: usize = 0;
        while (pos < data.len) {
            // Serialize only the nonblocking syscall with closing the master.
            // A wakeup can race a second writer or the descriptor being reused.
            self.mu.lockUncancelable(io);
            const fd = self.master_fd;
            if (fd < 0 or self.closed.load(.acquire) or self.detached.load(.acquire)) {
                self.mu.unlock(io);
                return error.Closed;
            }
            const n = std.c.write(fd, data[pos..].ptr, data.len - pos);
            const err = std.c.errno(n);
            self.mu.unlock(io);
            if (n > 0) {
                pos += @intCast(n);
                continue;
            }
            switch (err) {
                .INTR => continue,
                .AGAIN => if (self.waitUnix(fd, std.posix.POLL.OUT) != .ready) return error.Closed,
                else => return error.IoWriteFailed,
            }
        }
    }

    const UnixStop = struct {
        stage: enum { running, stopping, forcing, reaping } = .running,
        deadline: i64 = 0,

        // Only called after waitpid returned zero for our direct child, or
        // while an adopted keeper's connection is still open.
        fn advance(self: *UnixStop, session: *PtySession, now: i64) void {
            switch (self.stage) {
                .running => {},
                .stopping => if (now < self.deadline and !session.force_stop.load(.acquire)) return,
                .forcing => {
                    if (now < self.deadline) return;
                    // A stalled keeper must not pin a removed tab forever.
                    if (session.keeper_pid > 0) _ = std.c.kill(session.keeper_pid, .KILL);
                    self.stage = .reaping;
                    return;
                },
                .reaping => return,
            }
            const force = self.stage == .stopping or session.force_stop.load(.acquire);
            if (session.keeper_pid > 0) {
                keeper.requestStop(session.keeper_pid, force);
            } else if (session.keeper_sock >= 0) {
                // We cannot waitpid either process after a daemon restart.
                // Only target a program still associated with our terminal.
                if (unix_pty.tcgetsid(session.master_fd) != session.child_pid) return;
                _ = std.c.kill(-session.child_pid, if (force) .KILL else .HUP);
                if (!force) _ = std.c.kill(session.child_pid, .TERM);
            } else {
                keeper.stopChild(session.child_pid, force);
            }
            if (!force) {
                self.stage = .stopping;
                self.deadline = now + 500;
            } else if (session.keeper_pid > 0) {
                self.stage = .forcing;
                self.deadline = now + 3000;
            } else self.stage = .reaping;
        }
    };

    // The reader is the sole owner of both signaling and waitpid. A child
    // cannot have its PID recycled between our nonblocking wait and kill.
    fn finishUnix(self: *PtySession) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        defer {
            self.mu.lockUncancelable(io);
            defer self.mu.unlock(io);
            self.wakeIo();
            _ = std.c.close(self.master_fd);
            self.master_fd = -1;
        }
        const waited = if (self.keeper_pid > 0) self.keeper_pid else self.child_pid;
        const keeper_deadline = std.Io.Clock.awake.now(io).toMilliseconds() + 3000;
        var shutdown: UnixStop = .{};
        while (!self.detached.load(.acquire)) {
            if (self.keeper_sock >= 0) {
                // A reclaimed keeper reports the exit code over its socket.
                // Bound that wait even if the keeper stops answering.
                const left = keeper_deadline - std.Io.Clock.awake.now(io).toMilliseconds();
                if (left <= 0) return;
                var fds = [_]std.posix.pollfd{.{ .fd = self.keeper_sock, .events = std.posix.POLL.IN, .revents = 0 }};
                if ((std.posix.poll(&fds, @intCast(@min(10, left))) catch return) != 0) {
                    if (keeper.readExit(self.keeper_sock, @intCast(left))) |code| self.exit_code.store(code, .release);
                    return;
                }
            } else {
                var status: c_int = 0;
                const pid = unix_pty.waitpid(waited, &status, std.c.W.NOHANG);
                if (pid > 0) {
                    const code: i32 = if ((status & 0x7f) == 0) @intCast((status >> 8) & 0xff) else 128 + @as(i32, @intCast(status & 0x7f));
                    self.exit_code.store(code, .release);
                    return;
                }
                if (pid < 0) {
                    if (std.c.errno(pid) == .INTR) continue;
                    return;
                }
            }

            // EOF may precede process exit. A later stop must still be able
            // to interrupt the wait, including when a descendant holds the tty.
            if (self.closed.load(.acquire) and self.child_pid > 0)
                shutdown.advance(self, std.Io.Clock.awake.now(io).toMilliseconds());
            if (self.keeper_sock < 0) io.sleep(.fromMilliseconds(10), .awake) catch {};
        }
    }

    /// Call outside the owner's lock. Wait out an in-flight callback before
    /// freeing its context, even if the PTY itself is still draining output.
    pub fn detachCallbacks(self: *PtySession) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.callback_mu.lockUncancelable(io);
        defer self.callback_mu.unlock(io);
        self.on_output_ctx = null;
        self.on_exit_ctx = null;
    }

    fn readLoop(self: *PtySession) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        var buf: [8192]u8 = undefined;
        var win_filtered: [8192 + 16]u8 = undefined;
        var vt_responder: VtQueryResponder = .{};
        var conpty_osc_filter: ConPtyOsc133AFilter = .{};
        if (is_windows) self.win_started.waitUncancelable(io);
        if (self.writer.thread != null) {
            self.mu.lockUncancelable(io);
            self.writer.scheduleLocked();
            self.mu.unlock(io);
        }
        while (if (is_windows) true else !self.closed.load(.acquire)) {
            const n_bytes: usize = if (is_windows) blk: {
                const h = self.win_out_read orelse break;
                var n_read: win_pty.DWORD = 0;
                const ok = win_pty.ReadFile(h, &buf, @intCast(buf.len), &n_read, null);
                if (ok == 0 or n_read == 0) break;
                break :blk @intCast(n_read);
            } else self.readUnix(&buf);
            if (n_bytes == 0) break;
            // On Windows, keep draining ConPTY pipe until EOF even after stop() so ClosePseudoConsole never blocks.
            if (self.closed.load(.acquire)) continue;
            const raw_chunk = buf[0..n_bytes];
            const chunk = if (is_windows) conpty_osc_filter.filterBuf(raw_chunk, &win_filtered) else raw_chunk;
            if (chunk.len == 0) continue;
            self.mu.lockUncancelable(io);
            self.ring.append(chunk);
            self.loc.feedOutput(chunk);
            self.paste_mode.feed(chunk);
            vt_responder.feed(chunk, self, InputWriter.enqueueLocked);
            self.total_bytes += chunk.len;
            self.seq += 1;
            self.cv.broadcast(io);
            self.mu.unlock(io);
            if (self.on_output) |cb| {
                self.callback_mu.lockUncancelable(io);
                defer self.callback_mu.unlock(io);
                if (self.on_output_ctx) |ctx| cb(ctx, self.id, chunk);
            }
        }
        if (!is_windows) {
            self.finishUnix();
        } else if (!self.closed.load(.acquire)) {
            // Pipe EOF can race GetExitCodeProcess. Never report the default
            // success code before the process watcher publishes its result.
            self.win_status_ready.waitUncancelable(io);
        }
        // The master has been retired or the ConPTY output pipe reached
        // EOF. Join the writer before notifying anyone that the reader exited.
        InputWriter.finish(self);
        self.mu.lockUncancelable(io);
        self.exited.store(true, .release);
        self.seq += 1;
        self.cv.broadcast(io);
        self.mu.unlock(io);
        if (!self.closed.load(.acquire) and !self.detached.load(.acquire)) {
            if (self.on_exit) |cb| {
                self.callback_mu.lockUncancelable(io);
                defer self.callback_mu.unlock(io);
                if (self.on_exit_ctx) |ctx| cb(ctx, self, self.exit_code.load(.acquire));
            }
        }
    }

    /// True when the program turned on bracketed paste (DECSET 2004).
    pub fn bracketedPaste(self: *PtySession) bool {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        return self.paste_mode.on;
    }

    // The reader queues complete replies before publishing output. Both the
    // helper and a new input writer take the pending batch under write_mu,
    // so later keystrokes cannot pass replies and replies cannot split a paste.
    const InputWriter = struct {
        const Reply = VtQueryResponder.Reply;
        const Batch = [16 * 1024]Reply;

        // Guard the batch and wakeups with the same mutex as the output ring.
        pending: Batch = undefined,
        len: usize = 0,
        initial: []u8 = &.{},
        scheduled: bool = false,
        ready: std.Io.Condition = .init,
        stopping: bool = false,
        thread: ?std.Thread = null,

        fn start(session: *PtySession) !void {
            session.writer.thread = try std.Thread.spawn(shared.worker_thread, run, .{session});
        }

        fn scheduleLocked(self: *InputWriter) void {
            if (self.scheduled) return;
            self.scheduled = true;
            self.ready.signal(std.Io.Threaded.global_single_threaded.io());
        }

        fn enqueueLocked(session: *PtySession, reply: Reply) void {
            const self = &session.writer;
            if (self.thread == null) start(session) catch return;
            // A non-reading child can send queries indefinitely. Drop whole
            // excess replies and keep draining its output.
            if (self.len == self.pending.len) return;
            self.pending[self.len] = reply;
            self.len += 1;
            self.scheduleLocked();
        }

        fn takeLocked(self: *InputWriter, batch: *Batch) struct { replies: []const Reply, initial: []u8 } {
            const result = batch[0..self.len];
            @memcpy(result, self.pending[0..self.len]);
            const initial = self.initial;
            self.initial = &.{};
            self.len = 0;
            self.scheduled = false;
            return .{ .replies = result, .initial = initial };
        }

        fn run(session: *PtySession) void {
            const io = std.Io.Threaded.global_single_threaded.io();
            const self = &session.writer;
            while (true) {
                session.mu.lockUncancelable(io);
                while (!self.scheduled and !self.stopping) self.ready.waitUncancelable(io, &session.mu);
                const stopping = self.stopping;
                session.mu.unlock(io);
                if (stopping) return;
                session.flushAndWrite(null) catch |err| if (err == error.Closed) return;
            }
        }

        fn finish(session: *PtySession) void {
            const self = &session.writer;
            const thread = self.thread orelse return;
            const io = std.Io.Threaded.global_single_threaded.io();
            session.mu.lockUncancelable(io);
            self.stopping = true;
            self.ready.signal(io);
            session.mu.unlock(io);
            thread.join();
        }
    };

    pub fn write(self: *PtySession, data: []const u8) !void {
        return self.flushAndWrite(data);
    }

    fn flushAndWrite(self: *PtySession, input: ?[]const u8) !void {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.write_mu.lockUncancelable(io);
        defer self.write_mu.unlock(io);
        if (self.closed.load(.acquire) or self.exited.load(.acquire) or self.detached.load(.acquire)) return error.Closed;
        // Take a single snapshot. Queries that arrive while we write belong
        // after this input and must not starve it or block the reader.
        var batch: InputWriter.Batch = undefined;
        self.mu.lockUncancelable(io);
        const pending = self.writer.takeLocked(&batch);
        self.mu.unlock(io);
        defer self.allocator.free(pending.initial);
        for (pending.replies) |reply| try self.writeRaw(reply.bytes());
        if (pending.initial.len > 0) try self.writeInput(pending.initial);
        if (input) |data| try self.writeInput(data);
    }

    fn writeInput(self: *PtySession, data: []const u8) !void {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        self.loc.noteInput(data);
        self.mu.unlock(io);
        try self.writeRaw(data);
    }

    fn writeRaw(self: *PtySession, data: []const u8) !void {
        if (!is_windows) return self.writeUnix(data);
        const h = self.win_in_write orelse return error.Closed;
        var pos: usize = 0;
        while (pos < data.len) {
            if (self.closed.load(.acquire)) return error.Closed;
            const chunk_len: win_pty.DWORD = @intCast(@min(data.len - pos, 65536));
            var written: win_pty.DWORD = 0;
            if (win_pty.WriteFile(h, data[pos..].ptr, chunk_len, &written, null) == 0 or written == 0) {
                if (self.closed.load(.acquire)) return error.Closed;
                return error.IoWriteFailed;
            }
            pos += @intCast(written);
        }
    }

    pub fn probeAndSnapshotMetaAlloc(self: *PtySession, a: Allocator, force_probe: bool) !location.MetaSnapshot {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        if (!self.closed.load(.acquire) and !self.exited.load(.acquire)) {
            if (is_windows) {
                self.loc.probeWindowsForeground(self.child_pid, force_probe);
            } else if (self.master_fd >= 0) {
                self.loc.probeOsForeground(self.master_fd, @intCast(self.child_pid), force_probe);
            }
        }
        return self.loc.snapshotAlloc(a);
    }

    fn recordResizeMarkLocked(self: *PtySession, offset: u64, cols: u16, rows: u16) void {
        if (self.resize_mark_len > 0) {
            const last = &self.resize_marks[self.resize_mark_len - 1];
            if (last.offset == offset) {
                last.cols = cols;
                last.rows = rows;
                return;
            }
            if (last.cols == cols and last.rows == rows) return;
        }
        if (self.resize_mark_len < self.resize_marks.len) {
            self.resize_marks[self.resize_mark_len] = .{ .offset = offset, .cols = cols, .rows = rows };
            self.resize_mark_len += 1;
        } else {
            std.mem.copyForwards(ResizeMark, self.resize_marks[0 .. self.resize_marks.len - 1], self.resize_marks[1..]);
            self.resize_marks[self.resize_marks.len - 1] = .{ .offset = offset, .cols = cols, .rows = rows };
        }
    }

    fn sizeAtOffsetLocked(self: *const PtySession, offset: u64) struct { cols: u16, rows: u16, next_boundary: ?u64 } {
        var cols: u16 = self.cols;
        var rows: u16 = self.rows;
        var next_boundary: ?u64 = null;
        for (self.resize_marks[0..self.resize_mark_len]) |mark| {
            if (mark.offset <= offset) {
                cols = mark.cols;
                rows = mark.rows;
            } else {
                next_boundary = mark.offset;
                break;
            }
        }
        return .{ .cols = cols, .rows = rows, .next_boundary = next_boundary };
    }

    pub fn resize(self: *PtySession, cols: u16, rows: u16) !void {
        if (self.closed.load(.acquire) or self.exited.load(.acquire)) return;
        if (cols == 0 or rows == 0) return;
        const c_clamped: u16 = @max(@as(u16, 2), cols);
        const r_clamped: u16 = @max(@as(u16, 2), rows);
        const io = std.Io.Threaded.global_single_threaded.io();
        {
            self.mu.lockUncancelable(io);
            defer self.mu.unlock(io);
            if (self.cols == c_clamped and self.rows == r_clamped) return;
            self.cols = c_clamped;
            self.rows = r_clamped;
            self.recordResizeMarkLocked(self.total_bytes, c_clamped, r_clamped);
            if (!is_windows) {
                if (self.master_fd < 0) return;
                var ws: WinSize = .{ .ws_row = r_clamped, .ws_col = c_clamped };
                _ = unix_pty.ioctl(self.master_fd, unix_pty.TIOCSWINSZ, &ws);
                return;
            }
        }
        self.win_mu.lockUncancelable(io);
        defer self.win_mu.unlock(io);
        if (self.win_hpc) |h| {
            _ = win_pty.ResizePseudoConsole(h, .{ .X = @intCast(c_clamped), .Y = @intCast(r_clamped) });
        }
    }

    pub fn replayAlloc(self: *PtySession, a: Allocator) ![]u8 {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        return self.ring.snapshotAlloc(a);
    }

    /// Wait up to `wait_ms` for new PTY output beyond `cursor_bytes`, returning either
    /// a width-segmented ring replay (`reset=true` / `replay=true`) or the exact incremental tail delta.
    pub fn readDeltaAlloc(self: *PtySession, a: Allocator, cursor_bytes: u64, wait_ms: u64) !StreamDelta {
        return self.readDeltaPaneAlloc(a, cursor_bytes, wait_ms, null);
    }

    /// Records a layout change of the terminal and wakes the waiting stream of this pane.
    /// The PtyManager calls it with its mutex held.
    pub fn noteLayout(self: *PtySession, layout_rev: u64, active: u32) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        self.pane_layout_rev.store(layout_rev, .release);
        self.pane_active.store(active, .release);
        self.cv.broadcast(io);
    }

    /// readDeltaAlloc for a pane stream: the wait also ends when layout_rev differs
    /// from `seen_layout_rev`, so the stream can send a heartbeat update.
    pub fn readDeltaPaneAlloc(self: *PtySession, a: Allocator, cursor_bytes: u64, wait_ms: u64, seen_layout_rev: ?u64) !StreamDelta {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);

        const layout_same = if (seen_layout_rev) |r| self.pane_layout_rev.load(.acquire) == r else true;
        if (self.total_bytes == cursor_bytes and !self.exited.load(.acquire) and !self.closed.load(.acquire) and wait_ms > 0 and layout_same) {
            self.cv.waitTimeout(io, &self.mu, .{ .duration = .{ .raw = .fromMilliseconds(@intCast(wait_ms)), .clock = .awake } }) catch {};
        }

        const total = self.total_bytes;
        const ring_start = total -| self.ring.len;
        const diff = total -| cursor_bytes;
        const reset = (cursor_bytes == 0 and self.ring.len > 0) or (diff > self.ring.len);
        const seg_start: u64 = if (reset) ring_start else cursor_bytes;
        const sz_info = self.sizeAtOffsetLocked(seg_start);
        var seg_end: u64 = total;
        if (sz_info.next_boundary) |nb| {
            if (nb > seg_start and nb < seg_end) {
                seg_end = nb;
            }
        }

        const seg_len: usize = @intCast(seg_end -| seg_start);
        var bytes = if (seg_len > 0)
            try self.ring.sliceFromTailAlloc(a, @intCast(total -| seg_start), seg_len)
        else
            try a.alloc(u8, 0);

        // If the 256 KiB ring buffer has wrapped around, advance the reset replay start to the
        // first newline boundary within the leading 512 bytes so we don't begin mid-escape/PROMPT_SP.
        if (reset and total > self.ring.buf.len and bytes.len > 0) {
            const scan_len = @min(bytes.len, 512);
            if (std.mem.indexOfScalar(u8, bytes[0..scan_len], '\n')) |nl| {
                const rest = bytes[nl + 1 ..];
                const trimmed = try a.dupe(u8, rest);
                a.free(bytes);
                bytes = trimmed;
            }
        }

        return .{
            .bytes = bytes,
            .next_cursor = seg_end,
            .seq = self.seq,
            .reset = reset,
            .has_more = seg_end < total,
            .exited = self.exited.load(.acquire),
            .exit_code = self.exit_code.load(.acquire),
            .cols = sz_info.cols,
            .rows = sz_info.rows,
        };
    }

    pub fn stop(self: *PtySession, force_kill: bool) void {
        if (self.detached.load(.acquire)) return;
        const io = std.Io.Threaded.global_single_threaded.io();
        if (!is_windows and force_kill) self.force_stop.store(true, .release);
        const was_closed = self.closed.swap(true, .acq_rel);
        if (is_windows) {
            // Interrupt an in-flight paste or reply without waiting for
            // write_mu. The last session reference still owns the handle.
            if (self.win_in_write) |h| _ = win_pty.CancelIoEx(h, null);
            const hpc = blk: {
                self.win_mu.lockUncancelable(io);
                defer self.win_mu.unlock(io);
                if (self.win_proc) |proc| {
                    _ = win_pty.TerminateProcess(proc, if (force_kill) 1 else 0);
                }
                const h = self.win_hpc;
                self.win_hpc = null;
                break :blk h;
            };
            if (hpc) |h| win_pty.ClosePseudoConsole(h);
        } else if (!was_closed and !self.exited.load(.acquire)) {
            self.wakeIo();
        }
        self.mu.lockUncancelable(io);
        self.cv.broadcast(io);
        self.mu.unlock(io);
    }

    /// Legacy convenience close: stop child and release caller's ref.
    pub fn close(self: *PtySession) void {
        self.stop(false);
        self.release();
    }
};

fn defaultUnixShell() []const u8 {
    if (is_windows) return "cmd.exe";
    if (std.c.getenv("SHELL")) |sh| {
        const s = std.mem.span(sh);
        if (s.len > 0) return s;
    }
    if (pathExists("/bin/zsh")) return "/bin/zsh";
    if (pathExists("/bin/bash")) return "/bin/bash";
    return "/bin/sh";
}

fn searchWindowsPathAlloc(a: Allocator, exe_name: []const u8) ?[]u8 {
    if (!is_windows or exe_name.len == 0) return null;
    const name_w = std.unicode.wtf8ToWtf16LeAllocZ(a, exe_name) catch return null;
    defer a.free(name_w);
    var out_w: [512]u16 = undefined;
    const len = win_pty.SearchPathW(null, name_w.ptr, null, out_w.len, &out_w, null);
    if (len == 0 or len >= out_w.len) return null;
    return std.unicode.wtf16LeToWtf8Alloc(a, out_w[0..len]) catch null;
}

/// Resolve a bare executable name through PATH. Hosts such as NixOS keep shells
/// Search PATH plus augmented Homebrew / user-local / Nix / Guix profile directories.
/// Needed on macOS (Homebrew) and NixOS/Guix where shells and CLI tools live outside /bin and /usr/bin.
fn searchPathAlloc(a: Allocator, exe_name: []const u8) !?[]u8 {
    if (is_windows) return searchWindowsPathAlloc(a, exe_name);
    const path_env = if (std.c.getenv("PATH")) |p| std.mem.span(p) else "";
    const dirs = try buildUnixPathEntriesAlloc(a, path_env, homeDir(), unixUserName());
    defer {
        for (dirs) |d| a.free(d);
        a.free(dirs);
    }
    return discover.resolveInDirsAlloc(a, exe_name, dirs, null);
}

fn unixUserName() []const u8 {
    if (is_windows) return "";
    if (std.c.getenv("USER")) |u| {
        const s = std.mem.span(u);
        if (s.len > 0) return s;
    }
    if (std.c.getenv("LOGNAME")) |u| {
        const s = std.mem.span(u);
        if (s.len > 0) return s;
    }
    return "";
}

fn appendUniqueUnixDir(a: Allocator, list: *std.ArrayList([]u8), dir: []const u8) !void {
    const trimmed = std.mem.trimEnd(u8, dir, "/");
    const norm = if (trimmed.len == 0 and dir.len > 0) "/" else trimmed;
    if (norm.len == 0) return;
    for (list.items) |existing| {
        if (std.mem.eql(u8, existing, norm)) return;
    }
    try list.ensureUnusedCapacity(a, 1);
    list.appendAssumeCapacity(try a.dupe(u8, norm));
}

fn buildUnixPathEntriesAlloc(a: Allocator, existing: []const u8, home: []const u8, user: []const u8) ![][]u8 {
    var list: std.ArrayList([]u8) = .empty;
    errdefer {
        for (list.items) |d| a.free(d);
        list.deinit(a);
    }
    var it = std.mem.tokenizeScalar(u8, existing, ':');
    while (it.next()) |dir| try appendUniqueUnixDir(a, &list, dir);

    const extras_static = [_][]const u8{
        "/opt/homebrew/bin",
        "/opt/homebrew/sbin",
        "/usr/local/bin",
    };
    for (extras_static) |dir| try appendUniqueUnixDir(a, &list, dir);

    const clean_home = std.mem.trimEnd(u8, home, "/");
    if (clean_home.len > 0) {
        const home_suffixes = [_][]const u8{
            "/.local/bin",
            "/.cargo/bin",
            "/.bun/bin",
            "/.npm-global/bin",
        };
        for (home_suffixes) |suf| {
            const full = try std.fmt.allocPrint(a, "{s}{s}", .{ clean_home, suf });
            defer a.free(full);
            try appendUniqueUnixDir(a, &list, full);
        }
    }

    // Nix & Guix system and per-user profile directories (Issue #52).
    for ([_][]const u8{
        "/run/current-system/sw/bin",
        "/nix/var/nix/profiles/default/bin",
    }) |dir| try appendUniqueUnixDir(a, &list, dir);
    if (clean_home.len > 0) {
        const nix_user = try std.fmt.allocPrint(a, "{s}/.nix-profile/bin", .{clean_home});
        defer a.free(nix_user);
        try appendUniqueUnixDir(a, &list, nix_user);
    }
    if (user.len > 0 and std.mem.indexOfScalar(u8, user, '/') == null and !std.mem.eql(u8, user, ".") and !std.mem.eql(u8, user, "..")) {
        const per_user = try std.fmt.allocPrint(a, "/etc/profiles/per-user/{s}/bin", .{user});
        defer a.free(per_user);
        try appendUniqueUnixDir(a, &list, per_user);
    }
    try appendUniqueUnixDir(a, &list, "/run/current-system/profile/bin");
    if (clean_home.len > 0) {
        const guix_user = try std.fmt.allocPrint(a, "{s}/.guix-profile/bin", .{clean_home});
        defer a.free(guix_user);
        try appendUniqueUnixDir(a, &list, guix_user);
    }

    return list.toOwnedSlice(a);
}

fn defaultShellAlloc(a: Allocator) ![]u8 {
    if (!is_windows) return try a.dupe(u8, defaultUnixShell());
    for ([_][]const u8{ "pwsh.exe", "powershell.exe" }) |exe| {
        if (searchWindowsPathAlloc(a, exe)) |p| return p;
    }
    for ([_][]const u8{
        "C:\\Program Files\\PowerShell\\7\\pwsh.exe",
        "C:\\Windows\\System32\\WindowsPowerShell\\v1.0\\powershell.exe",
        "C:\\Windows\\System32\\cmd.exe",
    }) |p| {
        if (pathExists(p)) return try a.dupe(u8, p);
    }
    if (std.c.getenv("COMSPEC")) |c| {
        const s = std.mem.span(c);
        if (s.len > 0) return try a.dupe(u8, s);
    }
    return try a.dupe(u8, "cmd.exe");
}

fn homeDir() []const u8 {
    if (is_windows) {
        if (std.c.getenv("USERPROFILE")) |h| {
            const s = std.mem.span(h);
            if (s.len > 0) return s;
        }
        if (std.c.getenv("TEMP")) |t| {
            const s = std.mem.span(t);
            if (s.len > 0) return s;
        }
        if (std.c.getenv("TMP")) |t| {
            const s = std.mem.span(t);
            if (s.len > 0) return s;
        }
        return "C:\\";
    }
    if (std.c.getenv("HOME")) |h| {
        const s = std.mem.span(h);
        if (s.len > 0) return s;
    }
    return "/tmp";
}

fn pathExists(path: []const u8) bool {
    if (path.len == 0) return false;
    const io = std.Io.Threaded.global_single_threaded.io();
    _ = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return true;
}

fn buildAugmentedPathZ(a: Allocator) !?[:0]u8 {
    if (is_windows) return null;
    const existing = if (std.c.getenv("PATH")) |p| std.mem.span(p) else "/usr/bin:/bin:/usr/sbin:/sbin";
    const dirs = try buildUnixPathEntriesAlloc(a, existing, homeDir(), unixUserName());
    defer {
        for (dirs) |d| a.free(d);
        a.free(dirs);
    }
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    for (dirs, 0..) |dir, i| {
        if (i > 0) try out.append(a, ':');
        try out.appendSlice(a, dir);
    }
    return try a.dupeSentinel(u8, out.items, 0);
}

fn appendShellSingleQuoted(a: Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    try out.append(a, '\'');
    for (s) |ch| {
        if (ch == '\'') {
            try out.appendSlice(a, "'\\''");
        } else {
            try out.append(a, ch);
        }
    }
    try out.append(a, '\'');
}

fn shellBasename(path: []const u8) []const u8 {
    const trimmed = std.mem.trimEnd(u8, path, "/\\");
    if (std.mem.lastIndexOfAny(u8, trimmed, "/\\")) |idx| return trimmed[idx + 1 ..];
    return trimmed;
}

fn isNushell(shell_str: []const u8) bool {
    const base = shellBasename(shell_str);
    return std.ascii.eqlIgnoreCase(base, "nu.exe") or std.ascii.eqlIgnoreCase(base, "nu");
}

fn isPowerShell(shell_str: []const u8) bool {
    const base = shellBasename(shell_str);
    return std.ascii.eqlIgnoreCase(base, "pwsh.exe") or std.ascii.eqlIgnoreCase(base, "pwsh") or
        std.ascii.eqlIgnoreCase(base, "powershell.exe") or std.ascii.eqlIgnoreCase(base, "powershell");
}

fn isPosixShell(shell_str: []const u8) bool {
    const base = shellBasename(shell_str);
    for ([_][]const u8{ "bash.exe", "bash", "zsh.exe", "zsh", "sh.exe", "sh", "fish.exe", "fish", "dash.exe", "dash", "ash.exe", "ash" }) |name| {
        if (std.ascii.eqlIgnoreCase(base, name)) return true;
    }
    return false;
}

fn isSimpleBareCommand(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and ch != '-' and ch != '_' and ch != '.') return false;
    }
    return true;
}

fn resolveAgentBinary(agent_kind: []const u8) []const u8 {
    if (std.ascii.eqlIgnoreCase(agent_kind, "antigravity") or std.ascii.eqlIgnoreCase(agent_kind, "agy")) return "agy";
    if (std.ascii.eqlIgnoreCase(agent_kind, "claude")) return "claude";
    if (std.ascii.eqlIgnoreCase(agent_kind, "codex")) return "codex";
    if (std.ascii.eqlIgnoreCase(agent_kind, "pi")) return "pi";
    if (std.ascii.eqlIgnoreCase(agent_kind, "dim") or std.ascii.eqlIgnoreCase(agent_kind, "dimagent")) return "dim";
    if (std.ascii.eqlIgnoreCase(agent_kind, "opencode") or std.ascii.eqlIgnoreCase(agent_kind, "opencode2")) return "opencode";
    return agent_kind;
}

fn resolveAgentBinaryAlloc(a: Allocator, data_dir: []const u8, agent_kind: []const u8) ![]u8 {
    const canon = resolveAgentBinary(agent_kind);
    if (discover.findSpec(canon)) |spec| {
        if (discover.findRuntimeExecutableAlloc(a, data_dir, spec) catch null) |found| return found;
    }
    return try a.dupe(u8, canon);
}

fn appendNushellDoubleQuoted(a: Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    try out.append(a, '"');
    for (s) |ch| {
        switch (ch) {
            '\\' => try out.appendSlice(a, "\\\\"),
            '"' => try out.appendSlice(a, "\\\""),
            '\n' => try out.appendSlice(a, "\\n"),
            '\r' => try out.appendSlice(a, "\\r"),
            '\t' => try out.appendSlice(a, "\\t"),
            else => try out.append(a, ch),
        }
    }
    try out.append(a, '"');
}

fn buildNushellAgentCommandZ(a: Allocator, bin: []const u8, initial_prompt: []const u8) ![:0]u8 {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);
    try buf.append(a, '^');
    if (isSimpleBareCommand(bin)) {
        try buf.appendSlice(a, bin);
    } else {
        try appendNushellDoubleQuoted(a, &buf, bin);
    }
    const trimmed = std.mem.trim(u8, initial_prompt, " \t\r\n");
    if (trimmed.len > 0) {
        try buf.append(a, ' ');
        try appendNushellDoubleQuoted(a, &buf, trimmed);
    }
    return try a.dupeSentinel(u8, buf.items, 0);
}

fn isWindowsBatchShim(path: []const u8) bool {
    const ext = std.fs.path.extension(path);
    return std.ascii.eqlIgnoreCase(ext, ".cmd") or std.ascii.eqlIgnoreCase(ext, ".bat");
}

fn regularFileExists(path: []const u8) bool {
    const io = std.Io.Threaded.global_single_threaded.io();
    const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return st.kind == .file;
}

fn buildPosixAgentCommandZ(a: Allocator, bin: []const u8, initial_prompt: []const u8) ![:0]u8 {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);
    try buf.appendSlice(a, "exec ");
    if (isSimpleBareCommand(bin)) {
        try buf.appendSlice(a, bin);
    } else {
        try appendShellSingleQuoted(a, &buf, bin);
    }
    const trimmed = std.mem.trim(u8, initial_prompt, " \t\r\n");
    if (trimmed.len > 0) {
        try buf.append(a, ' ');
        try appendShellSingleQuoted(a, &buf, trimmed);
    }
    return try a.dupeSentinel(u8, buf.items, 0);
}

/// Quote an argument for a Windows `.cmd`/`.bat` shim invoked via `cmd.exe /d /v:on /c`
/// from a delayed-expanded environment variable (`!KEPHAL_SHIM_ARG!`).
///
/// Inside `"..."`, `cmd.exe` keeps spaces and `& | < > ( )` literal, and because delayed
/// expansion runs *after* `%VAR%` substitution, `%PATH%` stays literal too.
/// Escaping embedded `"` as `""` (after doubling any preceding backslashes) keeps `cmd.exe`
/// in quoted mode through both `cmd /c` and batch `%*` expansion while MSVC/UCRT
/// `CommandLineToArgvW` decodes `""` back to a single literal `"`. Escaping `^` -> `^^`
/// and `!` -> `^!` preserves literal carets and exclamation marks under `/v:on`.
fn appendCmdDelayedQuoted(a: Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    try out.append(a, '"');
    var backslashes: usize = 0;
    for (s) |ch| {
        if (ch == '\\') {
            backslashes += 1;
            try out.append(a, '\\');
        } else if (ch == '"') {
            for (0..backslashes) |_| try out.append(a, '\\');
            backslashes = 0;
            try out.appendSlice(a, "\"\"");
        } else if (ch == '^') {
            backslashes = 0;
            try out.appendSlice(a, "^^");
        } else if (ch == '!') {
            backslashes = 0;
            try out.appendSlice(a, "^!");
        } else if (ch == '\r' or ch == '\n') {
            backslashes = 0;
            try out.append(a, ' ');
        } else {
            backslashes = 0;
            try out.append(a, ch);
        }
    }
    for (0..backslashes) |_| try out.append(a, '\\');
    try out.append(a, '"');
}

/// On Windows, POSIX shells (Git Bash / MSYS2 / zsh / fish) cannot directly `exec` a
/// `.cmd` or `.bat` batch shim. Prefer an extensionless sibling POSIX wrapper (standard
/// for npm installs). Otherwise pass the shim path and optional prompt via environment
/// variables into `cmd.exe /d /v:on /c '!KEPHAL_SHIM_BIN!' ['!KEPHAL_SHIM_ARG!']` with
/// `MSYS_NO_PATHCONV=1` so neither MSYS2 nor `cmd.exe` reparses spaces, quotes, `%VAR%`,
/// or shell metacharacters.
fn buildWindowsPosixAgentCommandZ(a: Allocator, bin: []const u8, initial_prompt: []const u8) ![:0]u8 {
    if (!isWindowsBatchShim(bin)) return buildPosixAgentCommandZ(a, bin, initial_prompt);
    const stem_path = bin[0 .. bin.len - 4];
    if (stem_path.len > 0 and regularFileExists(stem_path)) {
        return buildPosixAgentCommandZ(a, stem_path, initial_prompt);
    }
    var bin_val: std.ArrayList(u8) = .empty;
    defer bin_val.deinit(a);
    try bin_val.append(a, '"');
    try bin_val.appendSlice(a, bin);
    try bin_val.append(a, '"');

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);
    try buf.appendSlice(a, "exec env MSYS_NO_PATHCONV=1 KEPHAL_SHIM_BIN=");
    try appendShellSingleQuoted(a, &buf, bin_val.items);

    const trimmed = std.mem.trim(u8, initial_prompt, " \t\r\n");
    if (trimmed.len > 0) {
        var arg_val: std.ArrayList(u8) = .empty;
        defer arg_val.deinit(a);
        try appendCmdDelayedQuoted(a, &arg_val, trimmed);
        try buf.appendSlice(a, " KEPHAL_SHIM_ARG=");
        try appendShellSingleQuoted(a, &buf, arg_val.items);
        try buf.appendSlice(a, " cmd.exe /d /v:on /c '!KEPHAL_SHIM_BIN!' '!KEPHAL_SHIM_ARG!'");
    } else {
        try buf.appendSlice(a, " cmd.exe /d /v:on /c '!KEPHAL_SHIM_BIN!'");
    }
    return try a.dupeSentinel(u8, buf.items, 0);
}

fn appendWinDoubleQuoted(a: Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    const needs_quotes = s.len == 0 or std.mem.indexOfAny(u8, s, " \t\"") != null;
    if (!needs_quotes) {
        try out.appendSlice(a, s);
        return;
    }
    try out.append(a, '"');
    var backslashes: usize = 0;
    for (s) |ch| {
        if (ch == '\\') {
            backslashes += 1;
            try out.append(a, '\\');
        } else if (ch == '"') {
            for (0..backslashes) |_| try out.append(a, '\\');
            backslashes = 0;
            try out.appendSlice(a, "\\\"");
        } else {
            backslashes = 0;
            try out.append(a, ch);
        }
    }
    for (0..backslashes) |_| try out.append(a, '\\');
    try out.append(a, '"');
}

fn appendPowerShellSingleQuoted(a: Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    try out.append(a, '\'');
    for (s) |ch| {
        if (ch == '\'') {
            try out.appendSlice(a, "''");
        } else {
            try out.append(a, ch);
        }
    }
    try out.append(a, '\'');
}

fn buildWindowsCommandLineAlloc(
    a: Allocator,
    data_dir: []const u8,
    shell_str: []const u8,
    agent_kind: []const u8,
    initial_prompt: []const u8,
    custom_args: []const u8,
) ![]u8 {
    const is_shell = agent_kind.len == 0 or std.ascii.eqlIgnoreCase(agent_kind, "shell");
    if (is_shell) {
        return buildWindowsCommandLineForBinAlloc(a, shell_str, "", initial_prompt, custom_args);
    }
    const bin = try resolveAgentBinaryAlloc(a, data_dir, agent_kind);
    defer a.free(bin);
    return buildWindowsCommandLineForBinAlloc(a, shell_str, bin, initial_prompt, custom_args);
}

fn buildWindowsCommandLineForBinAlloc(
    a: Allocator,
    shell_str: []const u8,
    bin: []const u8,
    initial_prompt: []const u8,
    custom_args: []const u8,
) ![]u8 {
    const is_pwsh = isPowerShell(shell_str);
    const is_nu = isNushell(shell_str);
    const is_posix = isPosixShell(shell_str);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    try appendWinDoubleQuoted(a, &out, shell_str);

    if (bin.len == 0) {
        const trimmed_args = std.mem.trim(u8, custom_args, " \t");
        if (trimmed_args.len > 0) {
            try out.append(a, ' ');
            try out.appendSlice(a, trimmed_args);
        } else if (is_pwsh) {
            try out.appendSlice(a, " -NoLogo");
        }
        return try out.toOwnedSlice(a);
    }

    const trimmed_prompt = std.mem.trim(u8, initial_prompt, " \t\r\n");
    if (is_nu) {
        const cmd_z = try buildNushellAgentCommandZ(a, bin, trimmed_prompt);
        defer a.free(cmd_z);
        try out.appendSlice(a, " -l -c ");
        try appendWinDoubleQuoted(a, &out, cmd_z);
        return try out.toOwnedSlice(a);
    }
    if (is_posix) {
        const cmd_z = try buildWindowsPosixAgentCommandZ(a, bin, trimmed_prompt);
        defer a.free(cmd_z);
        try out.appendSlice(a, " -lc ");
        try appendWinDoubleQuoted(a, &out, cmd_z);
        return try out.toOwnedSlice(a);
    }
    if (is_pwsh) {
        var ps_cmd: std.ArrayList(u8) = .empty;
        defer ps_cmd.deinit(a);
        try ps_cmd.appendSlice(a, "& ");
        if (isSimpleBareCommand(bin)) {
            try ps_cmd.appendSlice(a, bin);
        } else {
            try appendPowerShellSingleQuoted(a, &ps_cmd, bin);
        }
        if (trimmed_prompt.len > 0) {
            try ps_cmd.append(a, ' ');
            try appendPowerShellSingleQuoted(a, &ps_cmd, trimmed_prompt);
        }
        try out.appendSlice(a, " -NoLogo -Command ");
        try appendWinDoubleQuoted(a, &out, ps_cmd.items);
        return try out.toOwnedSlice(a);
    }
    // cmd.exe fallback: `/s /c "..."` preserves inner quotes when bin or prompt contain spaces.
    const needs_inner_quotes = !isSimpleBareCommand(bin) or trimmed_prompt.len > 0;
    if (needs_inner_quotes) {
        try out.appendSlice(a, " /s /c \"");
        try appendWinDoubleQuoted(a, &out, bin);
        if (trimmed_prompt.len > 0) {
            try out.append(a, ' ');
            try appendWinDoubleQuoted(a, &out, trimmed_prompt);
        }
        try out.append(a, '"');
    } else {
        try out.appendSlice(a, " /c ");
        try out.appendSlice(a, bin);
    }
    return try out.toOwnedSlice(a);
}

pub const CliConfig = struct {
    host: []u8,
    shell: []u8,
    custom_host_path: []u8,
    custom_host_args: []u8,
    custom_shell_path: []u8,
    custom_shell_args: []u8,
    /// Resume the last agent program in a new tab. Null means the GUI default.
    program_resume: ?bool = null,

    pub fn initDefault(a: Allocator) !CliConfig {
        const host = try a.dupe(u8, "builtin");
        errdefer a.free(host);
        return .{
            .host = host,
            .shell = try a.dupe(u8, "auto"),
            .custom_host_path = &.{},
            .custom_host_args = &.{},
            .custom_shell_path = &.{},
            .custom_shell_args = &.{},
        };
    }

    pub fn deinit(self: *CliConfig, a: Allocator) void {
        a.free(self.host);
        a.free(self.shell);
        a.free(self.custom_host_path);
        a.free(self.custom_host_args);
        a.free(self.custom_shell_path);
        a.free(self.custom_shell_args);
    }
};

pub const CliTab = struct {
    const Fields = struct {
        block_id: []const u8,
        parent_id: []const u8,
        project_id: []const u8,
        agent_kind: []const u8,
        title: []const u8,
        shell_label: []const u8,
        shell_path: []const u8,
        cwd: []const u8,
    };

    block_id: []u8 = &.{},
    parent_id: []u8 = &.{},
    project_id: []u8 = &.{},
    agent_kind: []u8 = &.{},
    title: []u8 = &.{},
    host_kind: []const u8 = "builtin",
    host_label: []const u8 = "Built-in",
    shell_label: []u8 = &.{},
    shell_path: []u8 = &.{},
    cwd: []u8 = &.{},
    focused: bool = false,
    session: ?*PtySession = null,
    /// Split panes of this tab. Null until the first pane RPC.
    panes: ?*PaneGroup = null,

    pub fn deinit(self: *CliTab, a: Allocator, force_kill: bool) void {
        if (self.panes) |g| g.destroy(a, force_kill);
        if (self.session) |s| {
            s.stop(force_kill);
            s.release();
        }
        inline for (@typeInfo(Fields).@"struct".field_names) |name| a.free(@field(self, name));
        a.destroy(self);
    }
};

const ShellCandidate = struct {
    id: []const u8,
    name: []const u8,
    name_zh: []const u8,
    exe: []const u8 = "",
    paths: []const []const u8,
};

const unix_shell_candidates = [_]ShellCandidate{
    .{ .id = "zsh", .name = "Zsh", .name_zh = "Zsh", .exe = "zsh", .paths = &.{ "/bin/zsh", "/usr/bin/zsh", "/opt/homebrew/bin/zsh" } },
    .{ .id = "bash", .name = "Bash", .name_zh = "Bash", .exe = "bash", .paths = &.{ "/bin/bash", "/usr/bin/bash", "/opt/homebrew/bin/bash" } },
    .{ .id = "fish", .name = "Fish", .name_zh = "Fish", .exe = "fish", .paths = &.{ "/opt/homebrew/bin/fish", "/usr/local/bin/fish", "/usr/bin/fish" } },
    .{ .id = "nu", .name = "Nushell (nu)", .name_zh = "Nushell (nu)", .exe = "nu", .paths = &.{ "/opt/homebrew/bin/nu", "/usr/local/bin/nu", "/usr/bin/nu" } },
    .{ .id = "sh", .name = "POSIX sh", .name_zh = "POSIX sh", .paths = &.{"/bin/sh"} },
};

const win_shell_candidates = [_]ShellCandidate{
    .{ .id = "pwsh", .name = "PowerShell 7 (pwsh)", .name_zh = "PowerShell 7 (pwsh)", .exe = "pwsh.exe", .paths = &.{"C:\\Program Files\\PowerShell\\7\\pwsh.exe"} },
    .{ .id = "powershell", .name = "Windows PowerShell", .name_zh = "Windows PowerShell", .exe = "powershell.exe", .paths = &.{"C:\\Windows\\System32\\WindowsPowerShell\\v1.0\\powershell.exe"} },
    .{ .id = "nu", .name = "Nushell (nu)", .name_zh = "Nushell (nu)", .exe = "nu.exe", .paths = &.{} },
    .{ .id = "git-bash", .name = "Git Bash", .name_zh = "Git Bash", .paths = &.{ "C:\\Program Files\\Git\\bin\\bash.exe", "C:\\Program Files (x86)\\Git\\bin\\bash.exe" } },
    .{ .id = "cmd", .name = "Command Prompt (cmd)", .name_zh = "命令提示符 (cmd)", .exe = "cmd.exe", .paths = &.{"C:\\Windows\\System32\\cmd.exe"} },
};

const platform_shell_candidates: []const ShellCandidate = if (is_windows) &win_shell_candidates else &unix_shell_candidates;

fn findCandidatePathAlloc(a: Allocator, cand: ShellCandidate) ![]u8 {
    if (cand.exe.len > 0) {
        if (try searchPathAlloc(a, cand.exe)) |p| return p;
    }
    for (cand.paths) |p| if (pathExists(p)) return try a.dupe(u8, p);
    return try a.dupe(u8, "");
}

const ResolvedShell = struct {
    path: []u8,
    label: []const u8,
    // Borrowed from the configuration while the manager lock is held.
    custom_args: []const u8,

    fn init(path: []u8, args: []const u8) ResolvedShell {
        return .{ .path = path, .label = std.fs.path.basename(path), .custom_args = args };
    }

    fn deinit(self: ResolvedShell, a: Allocator) void {
        a.free(self.path);
    }
};

fn defaultTitleForKind(agent_kind: []const u8, shell_label: []const u8) []const u8 {
    if (agent_kind.len == 0 or std.ascii.eqlIgnoreCase(agent_kind, "shell")) {
        return if (shell_label.len > 0) shell_label else "shell";
    }
    if (std.ascii.eqlIgnoreCase(agent_kind, "claude")) return "Claude Code";
    if (std.ascii.eqlIgnoreCase(agent_kind, "codex")) return "OpenAI Codex";
    if (std.ascii.eqlIgnoreCase(agent_kind, "agy") or std.ascii.eqlIgnoreCase(agent_kind, "antigravity")) return "Antigravity (AGY)";
    if (std.ascii.eqlIgnoreCase(agent_kind, "pi")) return "Pi";
    if (std.ascii.eqlIgnoreCase(agent_kind, "dim")) return "DimAgent";
    return agent_kind;
}

pub const PtyManager = struct {
    allocator: Allocator,
    data_dir: []const u8 = "",
    mu: std.Io.Mutex = .init,
    sessions: std.StringHashMapUnmanaged(*PtySession) = .empty,
    bindings: @import("bindings.zig") = .{},
    // Short-lived exclusions for directory replacement or sealing. Protected
    // by the very same mutex as spawn/reopen/split, including CLI keepers.
    reserved_dirs: std.ArrayListUnmanaged([]const u8) = .empty,
    /// Split panes of session terminals, by ThreadID. The entry exists after
    /// the first pane RPC. The primary pane is also in `sessions`.
    thread_groups: std.StringHashMapUnmanaged(*PaneGroup) = .empty,
    cli_tabs: std.ArrayListUnmanaged(*CliTab) = .empty,
    last_spawned_block_id: []u8 = &.{},
    next_block_seq: u64 = 1,
    config: ?CliConfig = null,
    shutting_down: std.Io.Event = .unset,
    workers: PtyWorkers = .{},
    on_cli_exit: ?ExitCallback = null,
    on_cli_exit_ctx: ?*anyopaque = null,
    /// <data_dir>/pty-keepers when keepers are on (the Unix daemon), else empty.
    keeper_dir: []u8 = &.{},
    /// The Kephal executable that runs `kephal pty-keeper`.
    keeper_exe: []u8 = &.{},
    keeper_seq: u32 = 0,

    // ── Keepers: CLI tabs that outlive a daemon restart (pty/keeper.zig) ──

    /// A CLI tab as its keeper record keeps it, so the next daemon can show the
    /// tab again. File: <data_dir>/pty-keepers/<block_id>.json.
    const KeeperRecord = struct {
        block_id: []const u8 = "",
        sock: []const u8 = "",
        parent_id: []const u8 = "",
        project_id: []const u8 = "",
        agent_kind: []const u8 = "shell",
        title: []const u8 = "",
        shell_label: []const u8 = "",
        shell_path: []const u8 = "",
        cwd: []const u8 = "",
        cols: u16 = 80,
        rows: u16 = 24,
    };

    /// Turns keepers on (Unix only). The daemon calls it once at start, before
    /// reclaimKeepers. Without it (tests) a tab program is a child of the daemon.
    pub fn enableKeepers(self: *PtyManager, data_dir: []const u8, self_exe: []const u8) void {
        if (!keeper.supported or self.keeper_dir.len > 0) return;
        const a = self.allocator;
        const io = std.Io.Threaded.global_single_threaded.io();
        const dir = std.fs.path.join(a, &.{ data_dir, keeper.dir_name }) catch return;
        std.Io.Dir.cwd().createDirPath(io, dir) catch |err| {
            std.log.warn("pty keeper: cannot create {s}: {t}; terminal programs stop with the daemon", .{ dir, err });
            a.free(dir);
            return;
        };
        const exe = a.dupe(u8, self_exe) catch {
            a.free(dir);
            return;
        };
        self.keeper_dir = dir;
        self.keeper_exe = exe;
    }

    fn keeperSockAllocLocked(self: *PtyManager, a: Allocator, block_id: []const u8) !?[]u8 {
        if (!keeper.supported) return null;
        if (self.keeper_dir.len == 0) return null;
        self.keeper_seq += 1;
        // The daemon pid and a counter keep the name unique: an old keeper of a
        // reopened tab removes only its own socket when it exits.
        const p = try std.fmt.allocPrint(a, "{s}/{s}-{d}-{d}.sock", .{ self.keeper_dir, block_id, std.c.getpid(), self.keeper_seq });
        // A Unix socket path is short (104 bytes on macOS).
        if (p.len >= 100) {
            std.log.warn("pty keeper: socket path too long ({d} bytes); {s} stops with the daemon", .{ p.len, block_id });
            a.free(p);
            return null;
        }
        return p;
    }

    fn saveKeeperRecord(self: *PtyManager, tab: *const CliTab, sock: []const u8) void {
        if (self.keeper_dir.len == 0) return;
        const a = self.allocator;
        const io = std.Io.Threaded.global_single_threaded.io();
        const s = tab.session orelse return;
        const rec: KeeperRecord = .{
            .block_id = tab.block_id,
            .sock = sock,
            .parent_id = tab.parent_id,
            .project_id = tab.project_id,
            .agent_kind = tab.agent_kind,
            .title = tab.title,
            .shell_label = tab.shell_label,
            .shell_path = tab.shell_path,
            .cwd = tab.cwd,
            .cols = s.cols,
            .rows = s.rows,
        };
        const json = std.json.Stringify.valueAlloc(a, rec, .{}) catch return;
        defer a.free(json);
        const path = std.fmt.allocPrint(a, "{s}/{s}.json", .{ self.keeper_dir, tab.block_id }) catch return;
        defer a.free(path);
        std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = json }) catch |err|
            std.log.warn("pty keeper: cannot write {s}: {t}", .{ path, err });
    }

    fn dropKeeperRecord(self: *PtyManager, block_id: []const u8) void {
        if (self.keeper_dir.len == 0) return;
        const a = self.allocator;
        const io = std.Io.Threaded.global_single_threaded.io();
        const path = std.fmt.allocPrint(a, "{s}/{s}.json", .{ self.keeper_dir, block_id }) catch return;
        defer a.free(path);
        std.Io.Dir.cwd().deleteFile(io, path) catch {};
    }

    fn blockSeq(block_id: []const u8) u64 {
        if (!std.mem.startsWith(u8, block_id, "vpty-")) return 0;
        return std.fmt.parseInt(u64, block_id["vpty-".len..], 10) catch 0;
    }

    fn recordNameLess(_: void, x: []u8, y: []u8) bool {
        return blockSeq(std.mem.trimEnd(u8, x, ".json")) < blockSeq(std.mem.trimEnd(u8, y, ".json"));
    }

    /// Takes back the CLI tabs whose programs still run under a keeper (after a
    /// daemon restart). A record without a live keeper is removed.
    pub fn reclaimKeepers(self: *PtyManager) void {
        if (self.keeper_dir.len == 0) return;
        const a = self.allocator;
        const io = std.Io.Threaded.global_single_threaded.io();
        var dir = std.Io.Dir.cwd().openDir(io, self.keeper_dir, .{ .iterate = true }) catch return;
        defer dir.close(io);
        var names: std.ArrayList([]u8) = .empty;
        defer {
            for (names.items) |n| a.free(n);
            names.deinit(a);
        }
        var it = dir.iterate();
        while (it.next(io) catch null) |ent| {
            if (ent.kind != .file or !std.mem.endsWith(u8, ent.name, ".json")) continue;
            const n = a.dupe(u8, ent.name) catch continue;
            names.append(a, n) catch a.free(n);
        }
        std.mem.sort([]u8, names.items, {}, recordNameLess);
        for (names.items) |name| self.reclaimOne(dir, name);
    }

    fn reclaimOne(self: *PtyManager, dir: std.Io.Dir, name: []const u8) void {
        const a = self.allocator;
        const io = std.Io.Threaded.global_single_threaded.io();
        const raw = dir.readFileAlloc(io, name, a, .limited(64 * 1024)) catch return;
        defer a.free(raw);
        const parsed = std.json.parseFromSlice(KeeperRecord, a, raw, .{ .ignore_unknown_fields = true }) catch {
            std.log.warn("pty keeper: bad record {s}; removed", .{name});
            dir.deleteFile(io, name) catch {};
            return;
        };
        defer parsed.deinit();
        const rec = parsed.value;
        const claimed = keeper.claim(rec.sock) catch |err| {
            std.log.info("pty keeper: {s} has no live keeper ({t}); its tab is removed", .{ rec.block_id, err });
            dir.deleteFile(io, name) catch {};
            return;
        };
        self.adoptCliTab(rec, claimed) catch |err| {
            std.log.warn("pty keeper: cannot take back {s}: {t}", .{ rec.block_id, err });
            keeper.closeFd(claimed.master);
            keeper.closeFd(claimed.sock);
            return;
        };
        std.log.info("pty keeper: took back {s} ({s}, pid {d})", .{ rec.block_id, rec.agent_kind, claimed.pid });
    }

    /// Reserve the slot and own every string before starting a reader. Once
    /// the session takes the descriptors, publishing the tab cannot fail.
    fn prepareCliTabLocked(self: *PtyManager, fields: CliTab.Fields) !*CliTab {
        const a = self.allocator;
        try self.cli_tabs.ensureUnusedCapacity(a, 1);
        const tab = try a.create(CliTab);
        tab.* = .{};
        errdefer tab.deinit(a, false);
        inline for (@typeInfo(CliTab.Fields).@"struct".field_names) |name| {
            @field(tab, name) = try a.dupe(u8, @field(fields, name));
        }
        return tab;
    }

    fn adoptCliTab(self: *PtyManager, rec: KeeperRecord, claimed: keeper.Claimed) !void {
        const io = std.Io.Threaded.global_single_threaded.io();
        try self.lockForSpawn(io);
        defer self.mu.unlock(io);
        const a = self.allocator;
        const cols: u16 = if (rec.cols > 0) rec.cols else 80;
        const rows: u16 = if (rec.rows > 0) rec.rows else 24;
        const tab = try self.prepareCliTabLocked(.{
            .block_id = rec.block_id,
            .parent_id = rec.parent_id,
            .project_id = rec.project_id,
            .agent_kind = rec.agent_kind,
            .title = rec.title,
            .shell_label = rec.shell_label,
            .shell_path = rec.shell_path,
            .cwd = rec.cwd,
        });
        errdefer tab.deinit(a, false);
        const sess = try PtySession.adopt(a, tab.block_id, claimed, .{
            .cwd = tab.cwd,
            .agent_kind = tab.agent_kind,
            .title = tab.title,
            .cols = cols,
            .rows = rows,
            .on_exit = onCliSessionExit,
            .on_exit_ctx = self,
            .pane_key = tab.block_id,
            .pane_scope = "cli",
            .workers = &self.workers,
        });
        tab.session = sess;
        self.cli_tabs.appendAssumeCapacity(tab);
        const seq = blockSeq(rec.block_id);
        if (seq >= self.next_block_seq) self.next_block_seq = seq + 1;
        // The new daemon has an empty screen: a size change makes the program
        // draw its screen again (SIGWINCH).
        if (rows > 1) {
            sess.resize(cols, rows - 1) catch {};
            sess.resize(cols, rows) catch {};
        }
    }

    pub fn setExitCallback(self: *PtyManager, ctx: *anyopaque, cb: ExitCallback) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        self.on_cli_exit_ctx = ctx;
        self.on_cli_exit = cb;
    }

    fn onCliSessionExit(ctx: *anyopaque, sess: *PtySession, exit_code: i32) void {
        const self: *PtyManager = @ptrCast(@alignCast(ctx));
        if (self.shutting_down.isSet()) return;
        const io = std.Io.Threaded.global_single_threaded.io();
        var removed_tab: ?*CliTab = null;
        var cb: ?ExitCallback = null;
        var cb_ctx: ?*anyopaque = null;
        {
            self.mu.lockUncancelable(io);
            defer self.mu.unlock(io);
            if (self.shutting_down.isSet()) return;
            for (self.cli_tabs.items, 0..) |tab, i| {
                // An exited pane stays in the layout with ended=true. The tab
                // ends only when every pane has ended (contract amendment 1).
                const in_group = if (tab.panes) |g| g.indexOfSession(sess) != null else false;
                if (in_group) {
                    if (tab.panes.?.paneExited(sess)) break;
                }
                if (in_group or tab.session == sess) {
                    const was_focused = tab.focused;
                    removed_tab = self.cli_tabs.orderedRemove(i);
                    if (was_focused and self.cli_tabs.items.len > 0) {
                        const next_idx = @min(i, self.cli_tabs.items.len - 1);
                        self.cli_tabs.items[next_idx].focused = true;
                    }
                    if (self.last_spawned_block_id.len > 0 and std.mem.eql(u8, self.last_spawned_block_id, tab.block_id)) {
                        self.allocator.free(self.last_spawned_block_id);
                        self.last_spawned_block_id = &.{};
                    }
                    cb = self.on_cli_exit;
                    cb_ctx = self.on_cli_exit_ctx;
                    break;
                }
            }
        }
        if (removed_tab) |tab| {
            self.dropKeeperRecord(tab.block_id);
            tab.deinit(self.allocator, false);
            if (cb) |notify| if (cb_ctx) |nctx| notify(nctx, sess.id, exit_code);
        }
    }

    fn onThreadSessionExit(ctx: *anyopaque, sess: *PtySession, _: i32) void {
        const self: *PtyManager = @ptrCast(@alignCast(ctx));
        if (self.shutting_down.isSet()) return;
        const io = std.Io.Threaded.global_single_threaded.io();
        var removed: ?*PtySession = null;
        var group: ?*PaneGroup = null;
        {
            self.mu.lockUncancelable(io);
            defer self.mu.unlock(io);
            if (self.shutting_down.isSet()) return;
            // An exited pane stays in the layout with ended=true. The terminal
            // ends only when every pane has ended (contract amendment 1).
            const g_opt = self.thread_groups.get(sess.id);
            const in_group = if (g_opt) |g| g.indexOfSession(sess) != null else false;
            if (in_group and g_opt.?.paneExited(sess)) return;
            if (self.sessions.get(sess.id)) |cur| {
                if (cur == sess or in_group) {
                    _ = self.sessions.remove(sess.id);
                    removed = cur;
                    if (self.thread_groups.fetchRemove(sess.id)) |kv| group = kv.value;
                }
            }
        }
        if (group) |g| g.destroy(self.allocator, false);
        if (removed) |s| {
            s.stop(false);
            s.release();
        }
    }

    pub fn deinit(self: *PtyManager) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.shutting_down.set(io);
        self.mu.lockUncancelable(io);

        // Signal every child before waiting for readers and process watchers.
        var it = self.sessions.valueIterator();
        while (it.next()) |s| s.*.stop(true);
        // Release our reader and master, leaving the keeper's copy and the
        // program intact for reclaimKeepers in the next daemon.
        if (!is_windows) for (self.cli_tabs.items) |tab| {
            if (tab.session) |s| if (s.hasKeeper() and !s.exited.load(.acquire) and !s.closed.load(.acquire)) {
                s.detached.store(true, .release);
                s.wakeIo();
            };
        };
        for (self.cli_tabs.items) |tab| {
            if (tab.session) |s| s.stop(true);
            if (tab.panes) |g| stopGroupPanes(g);
        }
        var git = self.thread_groups.valueIterator();
        while (git.next()) |g| stopGroupPanes(g.*);

        // Exit callbacks can need mu. Keep their context, keeper paths and
        // allocator alive until even workers from already removed tabs finish.
        self.mu.unlock(io);
        self.workers.wait();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);

        git = self.thread_groups.valueIterator();
        while (git.next()) |g| g.*.destroy(self.allocator, true);
        self.thread_groups.deinit(self.allocator);

        it = self.sessions.valueIterator();
        while (it.next()) |s| s.*.release();
        self.sessions.deinit(self.allocator);
        self.bindings.deinit(self.allocator);
        for (self.reserved_dirs.items) |dir| self.allocator.free(dir);
        self.reserved_dirs.deinit(self.allocator);

        for (self.cli_tabs.items) |tab| tab.deinit(self.allocator, true);
        self.cli_tabs.deinit(self.allocator);

        if (self.last_spawned_block_id.len > 0) self.allocator.free(self.last_spawned_block_id);
        if (self.config) |*cfg| cfg.deinit(self.allocator);
        if (self.keeper_dir.len > 0) self.allocator.free(self.keeper_dir);
        if (self.keeper_exe.len > 0) self.allocator.free(self.keeper_exe);
    }

    fn stopGroupPanes(g: *PaneGroup) void {
        for (g.panes[0..g.len]) |p| p.sess.stop(true);
    }

    /// No worker can start after deinit has signaled the last session.
    fn lockForSpawn(self: *PtyManager, io: std.Io) !void {
        self.mu.lockUncancelable(io);
        errdefer self.mu.unlock(io);
        if (self.shutting_down.isSet()) return error.DaemonStopping;
    }

    fn ensureConfigLocked(self: *PtyManager) !*CliConfig {
        if (self.config == null) {
            self.config = try CliConfig.initDefault(self.allocator);
        }
        return &self.config.?;
    }

    fn resolvedShellLocked(self: *PtyManager, a: Allocator) !ResolvedShell {
        const cfg = try self.ensureConfigLocked();
        if (std.ascii.eqlIgnoreCase(cfg.shell, "custom") and cfg.custom_shell_path.len > 0) {
            return ResolvedShell.init(try a.dupe(u8, cfg.custom_shell_path), cfg.custom_shell_args);
        }
        if (!std.ascii.eqlIgnoreCase(cfg.shell, "auto") and cfg.shell.len > 0) {
            for (platform_shell_candidates) |cand| {
                if (!std.ascii.eqlIgnoreCase(cand.id, cfg.shell)) continue;
                const path = try findCandidatePathAlloc(a, cand);
                if (path.len > 0) return ResolvedShell.init(path, "");
                a.free(path);
            }
        }
        return ResolvedShell.init(try defaultShellAlloc(a), "");
    }

    // ── Legacy / Direct Session API ─────────────────────────────────────────

    pub fn spawn(self: *PtyManager, id: []const u8, shell: []const u8, cwd: []const u8, cols: u16, rows: u16, cb: ?OutputCallback, cb_ctx: ?*anyopaque) !*PtySession {
        const io = std.Io.Threaded.global_single_threaded.io();
        try self.lockForSpawn(io);
        defer self.mu.unlock(io);
        try self.requireDirectoryLocked(cwd);
        if (self.sessions.get(id)) |existing| return existing;
        const sess = try PtySession.spawnEx(self.allocator, id, .{
            .shell_path = shell,
            .cwd = cwd,
            .agent_kind = "shell",
            .cols = cols,
            .rows = rows,
            .login_shell = false,
            .on_output = cb,
            .on_output_ctx = cb_ctx,
            .workers = &self.workers,
        });
        errdefer sess.close();
        try self.sessions.put(self.allocator, sess.id, sess);
        return sess;
    }

    pub fn get(self: *PtyManager, id: []const u8) ?*PtySession {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        return self.sessions.get(id);
    }

    pub fn closeSession(self: *PtyManager, id: []const u8) bool {
        return self.closeOne(id, null);
    }

    /// Thread deletion also retires inactive workspaces and their split panes.
    pub fn closeThreadTerminals(self: *PtyManager, thread_id: []const u8) void {
        self.bindings.forget(thread_id);
        _ = self.closeSession(thread_id);
        const owner = @import("../agenticfs/path.zig").hash(thread_id);
        while (self.closeOne("", owner)) {}
    }

    fn closeOne(self: *PtyManager, id: []const u8, owner: ?[64]u8) bool {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        const key = if (owner) |wanted| blk: {
            var it = self.sessions.valueIterator();
            while (it.next()) |item| {
                const actual = item.*.thread_owner orelse continue;
                if (std.mem.eql(u8, &actual, &wanted)) break :blk item.*.id;
            }
            self.mu.unlock(io);
            return false;
        } else id;
        const removed = self.sessions.fetchRemove(key);
        const group = self.thread_groups.fetchRemove(key);
        self.mu.unlock(io);
        // terminal.stop stops all panes (docs/terminal-panes.md rule 10).
        if (group) |kv| kv.value.destroy(self.allocator, false);
        if (removed) |kv| {
            kv.value.stop(false);
            kv.value.release();
            return true;
        }
        return false;
    }

    /// Include inactive split panes and CLI keeper tabs when deciding whether
    /// a workspace can be sealed. A hidden terminal can still own a writer.
    pub const Reservation = struct {
        manager: *PtyManager,
        path: []const u8,
        pub fn release(r: Reservation) void {
            if (r.path.len == 0) return;
            const io = std.Io.Threaded.global_single_threaded.io();
            const manager = r.manager;
            manager.mu.lockUncancelable(io);
            defer manager.mu.unlock(io);
            for (manager.reserved_dirs.items, 0..) |item, i| {
                if (item.ptr != r.path.ptr) continue;
                manager.allocator.free(manager.reserved_dirs.swapRemove(i));
                return;
            }
        }
    };

    pub fn reserveDirectory(self: *PtyManager, root: []const u8) !Reservation {
        if (root.len == 0) return .{ .manager = self, .path = "" };
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        try self.requireDirectoryLocked(root);
        for (self.reserved_dirs.items) |dir| {
            if (@import("../agenticfs/path.zig").usesDirectory(root, dir)) return error.WorkspaceBusy;
        }
        if (self.usesWorkspaceLocked(root)) return error.WorkspaceBusy;
        const path = try self.allocator.dupe(u8, root);
        errdefer self.allocator.free(path);
        try self.reserved_dirs.append(self.allocator, path);
        return .{ .manager = self, .path = path };
    }

    pub fn requireDirectory(self: *PtyManager, path: []const u8) !void {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        try self.requireDirectoryLocked(path);
    }

    fn requireDirectoryLocked(self: *PtyManager, path: []const u8) !void {
        for (self.reserved_dirs.items) |dir| {
            if (@import("../agenticfs/path.zig").usesDirectory(dir, path)) return error.WorkspaceBusy;
        }
    }

    pub fn usesWorkspace(self: *PtyManager, root: []const u8) bool {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        return self.usesWorkspaceLocked(root);
    }

    fn usesWorkspaceLocked(self: *PtyManager, root: []const u8) bool {
        const within = @import("../agenticfs/path.zig").usesDirectory;
        var sessions = self.sessions.valueIterator();
        while (sessions.next()) |s| if (within(root, s.*.cwd) and !s.*.exited.load(.acquire)) return true;
        var groups = self.thread_groups.valueIterator();
        while (groups.next()) |g| {
            if (!within(root, g.*.cwd)) continue;
            for (g.*.panes[0..g.*.len]) |pane| if (!pane.sess.exited.load(.acquire)) return true;
        }
        for (self.cli_tabs.items) |tab| {
            if (!within(root, tab.cwd)) continue;
            if (tab.session) |s| if (!s.exited.load(.acquire)) return true;
            if (tab.panes) |g| {
                for (g.panes[0..g.len]) |pane| if (!pane.sess.exited.load(.acquire)) return true;
            }
        }
        return false;
    }

    pub fn activeCount(self: *PtyManager) usize {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        var n: usize = 0;
        var it = self.sessions.valueIterator();
        while (it.next()) |s| {
            if (!s.*.exited.load(.acquire) and !s.*.closed.load(.acquire)) n += 1;
        }
        for (self.cli_tabs.items) |tab| {
            if (tab.session) |s| {
                if (!s.exited.load(.acquire) and !s.closed.load(.acquire)) n += 1;
            }
        }
        return n;
    }

    // ── Workspace / Drawer Thread Terminal API (`terminal.*`) ───────────────

    /// Route by terminal identity but keep DAG attribution tied to the conversation.
    /// KEPHAL_PANE_ID is a display origin and never authorizes terminal I/O.
    pub fn attachThreadTerminal(self: *PtyManager, thread_id: []const u8, caller_thread: []const u8, cwd: []const u8, cols: u16, rows: u16, reopen: bool) !void {
        const io = std.Io.Threaded.global_single_threaded.io();
        try self.lockForSpawn(io);
        defer self.mu.unlock(io);

        const resolved_cwd = if (cwd.len > 0) cwd else homeDir();
        try self.requireDirectoryLocked(resolved_cwd);
        if (self.sessions.get(thread_id)) |existing| {
            if (!existing.exited.load(.acquire) and !existing.closed.load(.acquire)) {
                // A live shell cannot be moved by passing a different cwd to attach.
                if (!std.mem.eql(u8, existing.cwd, resolved_cwd)) return error.TerminalWorkspaceChanged;
                if (cols > 0 and rows > 0) existing.resize(cols, rows) catch {};
                return;
            }
            if (!reopen) return;
            // A terminal restart stops all panes (docs/terminal-panes.md rule 10).
            if (self.thread_groups.fetchRemove(thread_id)) |kv| kv.value.destroy(self.allocator, false);
            _ = self.sessions.remove(thread_id);
            existing.stop(false);
            existing.release();
        }

        const sh = try self.resolvedShellLocked(self.allocator);
        defer sh.deinit(self.allocator);
        const sess = try PtySession.spawnEx(self.allocator, thread_id, .{
            .shell_path = sh.path,
            .cwd = resolved_cwd,
            .agent_kind = "shell",
            .custom_args = sh.custom_args,
            .title = sh.label,
            .cols = if (cols > 0) cols else 80,
            .rows = if (rows > 0) rows else 24,
            .login_shell = true,
            .on_exit = onThreadSessionExit,
            .on_exit_ctx = self,
            .pane_key = caller_thread,
            .workers = &self.workers,
        });
        sess.thread_owner = @import("../agenticfs/path.zig").hash(caller_thread);
        errdefer {
            sess.stop(true);
            sess.release();
        }
        try self.sessions.put(self.allocator, sess.id, sess);
    }

    pub fn retainThreadSession(self: *PtyManager, thread_id: []const u8) ?*PtySession {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        const sess = self.sessions.get(thread_id) orelse return null;
        sess.retain();
        return sess;
    }

    // ── CLI Terminal Mode API (`cli.*` / `cli.pty.*`) ───────────────────────

    pub fn spawnCliTab(
        self: *PtyManager,
        project_id: []const u8,
        cwd: []const u8,
        agent_kind_in: []const u8,
        initial_prompt: []const u8,
        parent_id: []const u8,
    ) ![]u8 {
        return self.spawnCliTabSized(project_id, cwd, agent_kind_in, initial_prompt, parent_id, 80, 24);
    }

    // A reopen or an attach without a live session starts a new CLI process too.
    fn spawnCliPtyLocked(self: *PtyManager, block_id: []const u8, options: SpawnOptions) !*PtySession {
        const a = self.allocator;
        try self.requireDirectoryLocked(options.cwd);
        var opts = options;
        opts.data_dir = self.data_dir;
        opts.workers = &self.workers;
        if (!std.ascii.eqlIgnoreCase(opts.agent_kind, "codex")) return PtySession.spawnEx(a, block_id, opts);

        var host = try discover.Env.initProcess(a);
        defer host.deinit();
        const io = std.Io.Threaded.global_single_threaded.io();
        const home = try @import("../runtime/codex_profile.zig").prepare(a, io, self.data_dir, .cli, &host.map);
        defer a.free(home);
        opts.env_overrides = &.{
            .{ .key = "CODEX_HOME", .value = home },
            .{ .key = "CODEX_SQLITE_HOME", .value = home },
        };
        return PtySession.spawnEx(a, block_id, opts);
    }

    pub fn spawnCliTabSized(
        self: *PtyManager,
        project_id: []const u8,
        cwd: []const u8,
        agent_kind_in: []const u8,
        initial_prompt: []const u8,
        parent_id: []const u8,
        cols: u16,
        rows: u16,
    ) ![]u8 {
        const io = std.Io.Threaded.global_single_threaded.io();
        try self.lockForSpawn(io);
        defer self.mu.unlock(io);

        const a = self.allocator;
        const sh = try self.resolvedShellLocked(a);
        defer sh.deinit(a);
        const agent_kind = if (agent_kind_in.len > 0) agent_kind_in else "shell";
        const block_id = try std.fmt.allocPrint(a, "vpty-{d}", .{self.next_block_seq});
        self.next_block_seq += 1;
        errdefer a.free(block_id);

        const title = defaultTitleForKind(agent_kind, sh.label);
        const resolved_cwd = if (cwd.len > 0) cwd else homeDir();
        const ksock = try self.keeperSockAllocLocked(a, block_id);
        defer if (ksock) |k| a.free(k);
        const last_copy = try a.dupe(u8, block_id);
        errdefer a.free(last_copy);
        const tab = try self.prepareCliTabLocked(.{
            .block_id = block_id,
            .parent_id = parent_id,
            .project_id = project_id,
            .agent_kind = agent_kind,
            .title = title,
            .shell_label = sh.label,
            .shell_path = sh.path,
            .cwd = resolved_cwd,
        });
        errdefer tab.deinit(a, false);
        tab.session = try self.spawnCliPtyLocked(block_id, .{
            .shell_path = sh.path,
            .cwd = resolved_cwd,
            .agent_kind = agent_kind,
            .initial_prompt = initial_prompt,
            .custom_args = sh.custom_args,
            .title = title,
            .cols = if (cols > 0) cols else 80,
            .rows = if (rows > 0) rows else 24,
            .login_shell = true,
            .on_exit = onCliSessionExit,
            .on_exit_ctx = self,
            .pane_key = block_id,
            .pane_scope = "cli",
            .keeper_exe = if (ksock != null) self.keeper_exe else "",
            .keeper_sock = ksock orelse "",
        });

        for (self.cli_tabs.items) |other| other.focused = false;
        tab.focused = true;
        self.cli_tabs.appendAssumeCapacity(tab);
        if (ksock) |k| self.saveKeeperRecord(tab, k);

        if (self.last_spawned_block_id.len > 0) a.free(self.last_spawned_block_id);
        self.last_spawned_block_id = last_copy;
        return block_id;
    }

    /// Replace the display title of a CLI tab. Returns false when the tab is gone.
    pub fn setCliTabTitle(self: *PtyManager, block_id: []const u8, title: []const u8) !bool {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        for (self.cli_tabs.items) |tab| {
            if (!std.mem.eql(u8, tab.block_id, block_id)) continue;
            const copy = try self.allocator.dupe(u8, title);
            self.allocator.free(tab.title);
            tab.title = copy;
            return true;
        }
        return false;
    }

    pub fn focusCliTab(self: *PtyManager, block_id: []const u8) bool {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        var found = false;
        for (self.cli_tabs.items) |tab| {
            const match = std.mem.eql(u8, tab.block_id, block_id);
            tab.focused = match;
            if (match) found = true;
        }
        return found;
    }

    pub fn closeCliTab(self: *PtyManager, block_id: []const u8) bool {
        const io = std.Io.Threaded.global_single_threaded.io();
        var removed: ?*CliTab = null;
        {
            self.mu.lockUncancelable(io);
            defer self.mu.unlock(io);
            for (self.cli_tabs.items, 0..) |tab, i| {
                if (std.mem.eql(u8, tab.block_id, block_id)) {
                    const was_focused = tab.focused;
                    removed = self.cli_tabs.orderedRemove(i);
                    if (was_focused and self.cli_tabs.items.len > 0) {
                        const next_idx = @min(i, self.cli_tabs.items.len - 1);
                        self.cli_tabs.items[next_idx].focused = true;
                    }
                    break;
                }
            }
        }
        if (removed) |tab| {
            self.dropKeeperRecord(tab.block_id);
            tab.deinit(self.allocator, false);
            return true;
        }
        return false;
    }

    pub fn reopenCliTab(self: *PtyManager, block_id: []const u8, cols: u16, rows: u16) !bool {
        const io = std.Io.Threaded.global_single_threaded.io();
        try self.lockForSpawn(io);
        defer self.mu.unlock(io);
        for (self.cli_tabs.items) |tab| {
            if (!std.mem.eql(u8, tab.block_id, block_id)) continue;
            var init_cols = cols;
            var init_rows = rows;
            // cli.reopen stops all panes; the new start has one pane (docs/terminal-panes.md rule 10).
            if (tab.panes) |g| {
                tab.panes = null;
                g.destroy(self.allocator, false);
            }
            if (tab.session) |old| {
                if (init_cols == 0) init_cols = old.cols;
                if (init_rows == 0) init_rows = old.rows;
                old.stop(false);
                old.release();
                tab.session = null;
            }
            const sh = try self.resolvedShellLocked(self.allocator);
            defer sh.deinit(self.allocator);
            const ksock = try self.keeperSockAllocLocked(self.allocator, tab.block_id);
            defer if (ksock) |k| self.allocator.free(k);
            tab.session = try self.spawnCliPtyLocked(tab.block_id, .{
                .shell_path = sh.path,
                .cwd = tab.cwd,
                .agent_kind = tab.agent_kind,
                .custom_args = sh.custom_args,
                .title = tab.title,
                .cols = if (init_cols > 0) init_cols else 80,
                .rows = if (init_rows > 0) init_rows else 24,
                .login_shell = true,
                .on_exit = onCliSessionExit,
                .on_exit_ctx = self,
                .pane_key = tab.block_id,
                .pane_scope = "cli",
                .keeper_exe = if (ksock != null) self.keeper_exe else "",
                .keeper_sock = ksock orelse "",
            });
            if (ksock) |k| self.saveKeeperRecord(tab, k) else self.dropKeeperRecord(tab.block_id);
            return true;
        }
        return false;
    }

    pub fn attachCliPty(self: *PtyManager, block_id: []const u8, cols: u16, rows: u16) !bool {
        const io = std.Io.Threaded.global_single_threaded.io();
        try self.lockForSpawn(io);
        defer self.mu.unlock(io);
        for (self.cli_tabs.items) |tab| {
            if (!std.mem.eql(u8, tab.block_id, block_id)) continue;
            if (tab.session) |s| {
                if (cols > 0 and rows > 0) s.resize(cols, rows) catch {};
                return true;
            }
            const sh = try self.resolvedShellLocked(self.allocator);
            defer sh.deinit(self.allocator);
            tab.session = try self.spawnCliPtyLocked(tab.block_id, .{
                .shell_path = sh.path,
                .cwd = tab.cwd,
                .agent_kind = tab.agent_kind,
                .custom_args = sh.custom_args,
                .title = tab.title,
                .cols = if (cols > 0) cols else 80,
                .rows = if (rows > 0) rows else 24,
                .login_shell = true,
                .on_exit = onCliSessionExit,
                .on_exit_ctx = self,
                .pane_key = tab.block_id,
                .pane_scope = "cli",
            });
            return true;
        }
        return false;
    }

    pub fn retainCliSession(self: *PtyManager, block_id: []const u8) ?*PtySession {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        for (self.cli_tabs.items) |tab| {
            if (std.mem.eql(u8, tab.block_id, block_id)) {
                const s = tab.session orelse return null;
                s.retain();
                return s;
            }
        }
        return null;
    }

    // -- Split panes (docs/terminal-panes.md) ----------------------------------

    /// The two kinds of terminal. A session terminal (`terminal.*`) has the
    /// key ThreadID. A CLI tab (`cli.pty.*`) has the key block_id.
    pub const TerminalKind = enum { thread, cli };

    /// How a pane param of 0 resolves.
    pub const PaneTarget = enum {
        /// 0 means the active pane (input, resize).
        active,
        /// 0 means the first pane that exists in tree order (stream).
        stream,
    };

    fn findCliTabLocked(self: *PtyManager, block_id: []const u8) ?*CliTab {
        for (self.cli_tabs.items) |tab| {
            if (std.mem.eql(u8, tab.block_id, block_id)) return tab;
        }
        return null;
    }

    fn groupLocked(self: *PtyManager, kind: TerminalKind, key: []const u8) ?*PaneGroup {
        return switch (kind) {
            .thread => self.thread_groups.get(key),
            .cli => if (self.findCliTabLocked(key)) |tab| tab.panes else null,
        };
    }

    /// The terminal session: the first pane in tree order.
    fn primaryLocked(self: *PtyManager, kind: TerminalKind, key: []const u8) ?*PtySession {
        return switch (kind) {
            .thread => self.sessions.get(key),
            .cli => if (self.findCliTabLocked(key)) |tab| tab.session else null,
        };
    }

    /// Returns the PaneGroup of the terminal. The first pane RPC creates it
    /// with the terminal session as pane 1. Unknown terminal: NotFound.
    fn ensureGroupLocked(self: *PtyManager, kind: TerminalKind, key: []const u8) !*PaneGroup {
        if (self.groupLocked(kind, key)) |g| return g;
        const first = self.primaryLocked(kind, key) orelse return error.NotFound;
        if (kind == .thread) try self.thread_groups.ensureUnusedCapacity(self.allocator, 1);
        first.retain();
        const g = PaneGroup.create(self.allocator, key, first.cwd, first) catch |err| {
            first.release();
            return err;
        };
        switch (kind) {
            .thread => self.thread_groups.putAssumeCapacity(g.key, g),
            .cli => self.findCliTabLocked(key).?.panes = g,
        }
        return g;
    }

    /// Keeps the terminal session equal to the first pane in tree order.
    /// Status, capture, stop and the exit callbacks use the terminal session.
    fn syncPrimaryLocked(self: *PtyManager, kind: TerminalKind, key: []const u8, g: *PaneGroup) void {
        const want = g.primary();
        switch (kind) {
            .thread => {
                const entry = self.sessions.getEntry(key) orelse return;
                const old = entry.value_ptr.*;
                if (old == want) return;
                want.retain();
                want.thread_owner = old.thread_owner;
                entry.key_ptr.* = want.id;
                entry.value_ptr.* = want;
                old.release();
            },
            .cli => {
                const tab = self.findCliTabLocked(key) orelse return;
                const old = tab.session orelse return;
                if (old == want) return;
                want.retain();
                tab.session = want;
                old.release();
            },
        }
    }

    /// Removes a pane from the layout. The caller gets the group's reference
    /// and must release it. The pane stream ends after its last update.
    fn removePaneLocked(self: *PtyManager, kind: TerminalKind, key: []const u8, g: *PaneGroup, id: u32) !*PtySession {
        const sess = try g.removePane(self.allocator, id);
        sess.pane_removed.store(true, .release);
        self.syncPrimaryLocked(kind, key, g);
        return sess;
    }

    /// Layout state JSON of a terminal.
    pub fn paneLayoutJsonAlloc(self: *PtyManager, a: Allocator, kind: TerminalKind, key: []const u8) ![]u8 {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        const g = try self.ensureGroupLocked(kind, key);
        return g.stateJsonAlloc(a);
    }

    /// Splits a pane (0 = active). The new pane runs the user's shell in the
    /// terminal cwd, starts with the size of the split pane and becomes active.
    pub fn splitPane(self: *PtyManager, a: Allocator, kind: TerminalKind, key: []const u8, caller_thread: []const u8, pane: u32, vertical: bool) ![]u8 {
        const io = std.Io.Threaded.global_single_threaded.io();
        try self.lockForSpawn(io);
        defer self.mu.unlock(io);
        const g = try self.ensureGroupLocked(kind, key);
        try self.requireDirectoryLocked(g.cwd);
        const target_id = try g.checkSplit(pane);
        const target = g.get(target_id) orelse return error.PaneNotFound;
        target.mu.lockUncancelable(io);
        const cols = target.cols;
        const rows = target.rows;
        target.mu.unlock(io);

        const sh = try self.resolvedShellLocked(self.allocator);
        defer sh.deinit(self.allocator);
        const new_id = g.next_pane;
        const sess = try PtySession.spawnEx(self.allocator, g.key, .{
            .shell_path = sh.path,
            .cwd = g.cwd,
            .agent_kind = "shell",
            .custom_args = sh.custom_args,
            .title = sh.label,
            .cols = if (cols > 0) cols else 80,
            .rows = if (rows > 0) rows else 24,
            .login_shell = true,
            .on_exit = switch (kind) {
                .thread => onThreadSessionExit,
                .cli => onCliSessionExit,
            },
            .on_exit_ctx = self,
            .pane_key = if (kind == .thread) caller_thread else g.key,
            .pane_scope = switch (kind) {
                .thread => "thread",
                .cli => "cli",
            },
            .pane_id = new_id,
            .workers = &self.workers,
        });
        g.addSplit(self.allocator, target_id, vertical, new_id, sess) catch |err| {
            sess.stop(true);
            sess.release();
            return err;
        };
        return g.stateJsonAlloc(a);
    }

    /// Kills a pane (0 = active) and removes it from the layout.
    pub fn closePane(self: *PtyManager, a: Allocator, kind: TerminalKind, key: []const u8, pane: u32) ![]u8 {
        const io = std.Io.Threaded.global_single_threaded.io();
        var removed: ?*PtySession = null;
        // Runs after the unlock below: stop can wait on ConPTY.
        defer if (removed) |s| {
            s.stop(true);
            s.release();
        };
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        const g = try self.ensureGroupLocked(kind, key);
        const id = if (pane == 0) g.active else pane;
        removed = try self.removePaneLocked(kind, key, g, id);
        return g.stateJsonAlloc(a);
    }

    /// Makes a pane (0 = active) the active pane.
    pub fn focusPane(self: *PtyManager, a: Allocator, kind: TerminalKind, key: []const u8, pane: u32) ![]u8 {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        const g = try self.ensureGroupLocked(kind, key);
        try g.focus(pane);
        return g.stateJsonAlloc(a);
    }

    /// Sets the ratio of a split node. The value is clamped to 0.15..0.85.
    pub fn setPaneRatio(self: *PtyManager, a: Allocator, kind: TerminalKind, key: []const u8, split_id: u32, ratio: f64) ![]u8 {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        const g = try self.ensureGroupLocked(kind, key);
        try g.setRatio(split_id, ratio);
        return g.stateJsonAlloc(a);
    }

    /// Retains one pane of a terminal. Null when the terminal or the pane
    /// does not exist. Without a PaneGroup the terminal session is pane 1.
    pub fn retainPane(self: *PtyManager, kind: TerminalKind, key: []const u8, pane: u32, target: PaneTarget) ?*PtySession {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        const sess = if (self.groupLocked(kind, key)) |g| switch (target) {
            .active => g.resolve(pane),
            .stream => g.resolveStream(pane),
        } else blk: {
            const p = self.primaryLocked(kind, key) orelse return null;
            break :blk if (pane == 0 or pane == p.pane_id) p else null;
        };
        const s = sess orelse return null;
        s.retain();
        return s;
    }

    /// retainPane for input and resize: an unknown terminal is NotFound, an
    /// unknown pane of a known terminal is PaneNotFound.
    pub fn retainPaneChecked(self: *PtyManager, kind: TerminalKind, key: []const u8, pane: u32) error{ NotFound, PaneNotFound }!*PtySession {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        const sess = if (self.groupLocked(kind, key)) |g| g.resolve(pane) else blk: {
            const p = self.primaryLocked(kind, key) orelse return error.NotFound;
            break :blk if (pane == 0 or pane == p.pane_id) p else null;
        };
        const s = sess orelse return error.PaneNotFound;
        s.retain();
        return s;
    }

    pub fn captureCliTabAlloc(self: *PtyManager, a: Allocator, block_id: []const u8) ![]u8 {
        const sess = self.retainCliSession(block_id) orelse return try a.dupe(u8, "");
        defer sess.release();
        return try sess.replayAlloc(a);
    }

    fn writeCapabilitiesLocked(self: *PtyManager, a: Allocator, rb: *shared.json_raw.RawBuilder) !void {
        const cfg = try self.ensureConfigLocked();
        const sh = try self.resolvedShellLocked(a);
        defer sh.deinit(a);
        const def_shell = try defaultShellAlloc(a);
        defer a.free(def_shell);

        var f = true;
        try rb.beginObject(a);

        // config
        try rb.fieldKey(a, &f, "config");
        try writeConfigObject(cfg, a, rb);

        // hosts
        try rb.fieldKey(a, &f, "hosts");
        try rb.beginArray(a);
        {
            var af = true;
            try rb.appendArrayRawItem(a, &af, "");
            var hf = true;
            try rb.beginObject(a);
            try rb.fieldString(a, &hf, "id", "builtin");
            try rb.fieldString(a, &hf, "name", "Built-in terminal");
            try rb.fieldString(a, &hf, "name_zh", "内置终端");
            try rb.fieldString(a, &hf, "desc", "GPU-accelerated tabs inside Kephal.");
            try rb.fieldString(a, &hf, "desc_zh", "Kephal 内置 GPU 多标签终端，开箱即用。");
            try rb.fieldBool(a, &hf, "available", true);
            try rb.endObject(a);
        }
        try rb.endArray(a);

        // shells
        try rb.fieldKey(a, &f, "shells");
        try rb.beginArray(a);
        {
            var af = true;
            // auto
            try rb.appendArrayRawItem(a, &af, "");
            {
                var sf = true;
                try rb.beginObject(a);
                try rb.fieldString(a, &sf, "id", "auto");
                try rb.fieldString(a, &sf, "name", "System default");
                try rb.fieldString(a, &sf, "name_zh", "系统默认");
                try rb.fieldString(a, &sf, "path", def_shell);
                try rb.fieldBool(a, &sf, "available", true);
                try rb.endObject(a);
            }
            for (platform_shell_candidates) |cand| {
                const found_path = try findCandidatePathAlloc(a, cand);
                defer a.free(found_path);
                try rb.appendArrayRawItem(a, &af, "");
                var sf = true;
                try rb.beginObject(a);
                try rb.fieldString(a, &sf, "id", cand.id);
                try rb.fieldString(a, &sf, "name", cand.name);
                try rb.fieldString(a, &sf, "name_zh", cand.name_zh);
                try rb.fieldString(a, &sf, "path", found_path);
                try rb.fieldBool(a, &sf, "available", found_path.len > 0);
                try rb.endObject(a);
            }
            // custom
            try rb.appendArrayRawItem(a, &af, "");
            {
                var sf = true;
                try rb.beginObject(a);
                try rb.fieldString(a, &sf, "id", "custom");
                try rb.fieldString(a, &sf, "name", "Custom shell");
                try rb.fieldString(a, &sf, "name_zh", "自定义 Shell");
                try rb.fieldString(a, &sf, "path", cfg.custom_shell_path);
                try rb.fieldBool(a, &sf, "available", true);
                try rb.endObject(a);
            }
        }
        try rb.endArray(a);

        try rb.fieldString(a, &f, "host_label", "Built-in");
        try rb.fieldString(a, &f, "shell_label", sh.label);
        try rb.fieldString(a, &f, "default_host", "builtin");
        try rb.fieldString(a, &f, "default_shell", "auto");
        const preview = try std.fmt.allocPrint(a, "[Built-in] {s} ({s})", .{ sh.label, sh.path });
        defer a.free(preview);
        try rb.fieldString(a, &f, "launch_preview", preview);

        try rb.endObject(a);
    }

    pub fn configJsonAlloc(self: *PtyManager, a: Allocator) ![]u8 {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        var rb: shared.json_raw.RawBuilder = .{};
        errdefer rb.deinit(a);
        try self.writeCapabilitiesLocked(a, &rb);
        return rb.buf.toOwnedSlice(a);
    }

    fn writeConfigObject(cfg: *const CliConfig, a: Allocator, rb: *shared.json_raw.RawBuilder) !void {
        var cf = true;
        try rb.beginObject(a);
        try rb.fieldString(a, &cf, "host", cfg.host);
        try rb.fieldString(a, &cf, "shell", cfg.shell);
        try rb.fieldString(a, &cf, "custom_host_path", cfg.custom_host_path);
        try rb.fieldString(a, &cf, "custom_host_args", cfg.custom_host_args);
        try rb.fieldString(a, &cf, "custom_shell_path", cfg.custom_shell_path);
        try rb.fieldString(a, &cf, "custom_shell_args", cfg.custom_shell_args);
        if (cfg.program_resume) |v| try rb.fieldBool(a, &cf, "program_resume", v);
        try rb.endObject(a);
    }

    /// The CLI terminal config as the settings.cli_terminal object.
    pub fn configObjectJsonAlloc(self: *PtyManager, a: Allocator) ![]u8 {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        var rb: shared.json_raw.RawBuilder = .{};
        errdefer rb.deinit(a);
        try writeConfigObject(try self.ensureConfigLocked(), a, &rb);
        return rb.buf.toOwnedSlice(a);
    }

    /// Apply settings.cli_terminal from a settings.get wrapper or a bare settings
    /// object. The daemon calls this at start and after settings.save.
    pub fn applySettingsJson(self: *PtyManager, a: Allocator, settings_json: []const u8) !void {
        const parsed = std.json.parseFromSlice(std.json.Value, a, settings_json, .{}) catch return;
        defer parsed.deinit();
        if (parsed.value != .object) return;
        const root = if (parsed.value.object.get("settings")) |s| (if (s == .object) s.object else return) else parsed.value.object;
        const cli = root.get("cli_terminal") orelse return;
        if (cli != .object) return;
        const raw = try std.json.Stringify.valueAlloc(a, cli, .{});
        defer a.free(raw);
        a.free(try self.saveConfigJsonAlloc(a, raw));
    }

    const ConfigInput = struct {
        host: []const u8 = "",
        shell: []const u8 = "",
        custom_host_path: ?[]const u8 = null,
        custom_host_args: ?[]const u8 = null,
        custom_shell_path: ?[]const u8 = null,
        custom_shell_args: ?[]const u8 = null,
        program_resume: ?bool = null,
    };

    /// Resolve omitted settings before publishing anything to the live PTY.
    pub fn previewConfigJsonAlloc(self: *PtyManager, a: Allocator, params_json: []const u8) ![]u8 {
        if (params_json.len == 0 or std.mem.eql(u8, params_json, "null")) return self.configObjectJsonAlloc(a);
        const parsed = try shared.protocol.parse(ConfigInput, a, params_json);
        defer parsed.deinit();
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        const cfg = try self.ensureConfigLocked();
        var next = parsed.value;
        if (next.host.len == 0) next.host = cfg.host;
        if (next.shell.len == 0) next.shell = cfg.shell;
        inline for (.{ "custom_host_path", "custom_host_args", "custom_shell_path", "custom_shell_args" }) |name| {
            if (@field(next, name) == null) @field(next, name) = @field(cfg, name);
        }
        if (next.program_resume == null) next.program_resume = cfg.program_resume;
        return std.json.Stringify.valueAlloc(a, next, .{ .emit_null_optional_fields = false });
    }

    pub fn saveConfigJsonAlloc(self: *PtyManager, a: Allocator, params_json: []const u8) ![]u8 {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);

        if (params_json.len > 0 and !std.mem.eql(u8, params_json, "null")) {
            const parsed = try shared.protocol.parse(ConfigInput, a, params_json);
            defer parsed.deinit();
            const cfg = try self.ensureConfigLocked();
            if (parsed.value.host.len > 0) {
                const v = try self.allocator.dupe(u8, parsed.value.host);
                self.allocator.free(cfg.host);
                cfg.host = v;
            }
            if (parsed.value.shell.len > 0) {
                const v = try self.allocator.dupe(u8, parsed.value.shell);
                self.allocator.free(cfg.shell);
                cfg.shell = v;
            }
            inline for (.{ "custom_host_path", "custom_host_args", "custom_shell_path", "custom_shell_args" }) |fname| {
                if (@field(parsed.value, fname)) |value| {
                    const v = try self.allocator.dupe(u8, value);
                    self.allocator.free(@field(cfg, fname));
                    @field(cfg, fname) = v;
                }
            }
            if (parsed.value.program_resume) |v| cfg.program_resume = v;
        }
        var rb: shared.json_raw.RawBuilder = .{};
        errdefer rb.deinit(a);
        try self.writeCapabilitiesLocked(a, &rb);
        return rb.buf.toOwnedSlice(a);
    }

    pub fn statusJsonAlloc(self: *PtyManager, a: Allocator) ![]u8 {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);

        var rb: shared.json_raw.RawBuilder = .{};
        errdefer rb.deinit(a);
        var f = true;
        try rb.beginObject(a);
        try rb.fieldKey(a, &f, "tabs");
        try rb.beginArray(a);
        var af = true;
        for (self.cli_tabs.items) |tab| {
            try rb.appendArrayRawItem(a, &af, "");
            var tf = true;
            const live = if (tab.session) |s| (!s.exited.load(.acquire) and !s.closed.load(.acquire)) else false;
            const exited = if (tab.session) |s| s.exited.load(.acquire) else true;
            const meta: ?location.MetaSnapshot = if (tab.session) |s| s.probeAndSnapshotMetaAlloc(a, live) catch null else null;
            defer if (meta) |m| m.deinit(a);
            const live_title = if (meta) |m| (if (m.title.len > 0) m.title else tab.title) else tab.title;
            const live_cwd = if (meta) |m| (if (m.cwd.len > 0) m.cwd else tab.cwd) else tab.cwd;
            const live_loc = if (meta) |m| m.location else "";
            const live_rt = if (meta) |m| m.remote_target else "";
            const live_agent = if (meta) |m| m.agent else "";
            try rb.beginObject(a);
            try rb.fieldString(a, &tf, "block_id", tab.block_id);
            try rb.fieldString(a, &tf, "parent_id", tab.parent_id);
            try rb.fieldString(a, &tf, "title", tab.title);
            try rb.fieldString(a, &tf, "live_title", live_title);
            try rb.fieldString(a, &tf, "live_location", live_loc);
            try rb.fieldString(a, &tf, "live_remote_target", live_rt);
            try rb.fieldString(a, &tf, "live_agent", live_agent);
            try rb.fieldString(a, &tf, "agent_kind", tab.agent_kind);
            try rb.fieldString(a, &tf, "host_kind", tab.host_kind);
            try rb.fieldString(a, &tf, "host_id", tab.host_kind);
            try rb.fieldString(a, &tf, "host_label", tab.host_label);
            try rb.fieldString(a, &tf, "shell_label", tab.shell_label);
            try rb.fieldString(a, &tf, "cwd", tab.cwd);
            try rb.fieldString(a, &tf, "live_cwd", live_cwd);
            try rb.fieldString(a, &tf, "project_id", tab.project_id);
            try rb.fieldBool(a, &tf, "live", live);
            try rb.fieldBool(a, &tf, "shown", true);
            try rb.fieldBool(a, &tf, "focused", tab.focused);
            if (exited) {
                const code = if (tab.session) |s| s.exit_code.load(.acquire) else 0;
                try rb.fieldInt(a, &tf, "exited", code);
            }
            try rb.endObject(a);
        }
        try rb.endArray(a);

        try rb.fieldString(a, &f, "last_spawned_block_id", self.last_spawned_block_id);
        try rb.fieldKey(a, &f, "capabilities");
        try self.writeCapabilitiesLocked(a, &rb);
        try rb.endObject(a);
        return rb.buf.toOwnedSlice(a);
    }
};

/// Wait until the caller holds the last reference to `sess`. After stop, the
/// reader thread still owns one reference until it finishes cleanup. On a
/// loaded host that can take seconds. A silent timeout would end the test while
/// the reader still runs: its allocations show as leaks and its exit callback
/// reaches a manager that is out of scope.
fn expectSoleOwner(io: std.Io, sess: *PtySession, need_exit: bool) !void {
    for (0..1000) |_| {
        if ((!need_exit or sess.exited.load(.acquire)) and sess.ref_count.load(.acquire) == 1) return;
        io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
    return error.SessionStillReferenced;
}

fn expectPtyOutput(sess: *PtySession, marker: []const u8) !void {
    const a = std.testing.allocator;
    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(a);
    var cursor: u64 = 0;
    const end = std.Io.Clock.awake.now(std.testing.io).toMilliseconds() + 6000;
    while (std.Io.Clock.awake.now(std.testing.io).toMilliseconds() < end) {
        const delta = try sess.readDeltaAlloc(a, cursor, 50);
        defer a.free(delta.bytes);
        cursor = delta.next_cursor;
        // A single line can span several PTY reads.
        try output.appendSlice(a, delta.bytes);
        if (std.mem.indexOf(u8, output.items, marker) != null) return;
        if (delta.exited) break;
    }
    return error.MissingPtyOutput;
}

test {
    _ = panes;
}

test "RingBuffer wrap-around, live cross-platform PTY echo roundtrip, and no-project CLI tab lifecycle" {
    _ = location;
    const a = std.testing.allocator;
    var rb = try RingBuffer.init(a, 8);
    defer rb.deinit(a);
    rb.append("abcdef");
    rb.append("12345");
    const snap = try rb.snapshotAlloc(a);
    defer a.free(snap);
    try std.testing.expectEqualStrings("def12345", snap);
    const tail = try rb.tailAlloc(a, 3);
    defer a.free(tail);
    try std.testing.expectEqualStrings("345", tail);

    var mgr: PtyManager = .{ .allocator = a };
    defer mgr.deinit();
    const io = std.Io.Threaded.global_single_threaded.io();

    const direct_shell = if (is_windows) "cmd.exe" else "/bin/sh";
    const direct_cwd = if (is_windows) "" else "/tmp";
    const sess = try mgr.spawn("pty-test-1", direct_shell, direct_cwd, 80, 24, null, null);
    try sess.resize(100, 30);
    // The input echo must not contain the expected output. Otherwise the
    // test can close a login shell before it even begins reading commands.
    try sess.write(if (is_windows) "echo KEPHAL_PTY_^OK\r\nexit\r\n" else "printf 'KEPHAL_PTY_%s\\n' OK\nexit\n");
    var waits: usize = 0;
    while (waits < 120 and !sess.exited.load(.acquire)) : (waits += 1) {
        io.sleep(.fromMilliseconds(25), .awake) catch break;
    }
    const out = try sess.replayAlloc(a);
    defer a.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "KEPHAL_PTY_OK") != null);

    // Verify CLI tab spawn with NO project_id and NO cwd (defaults to user home dir),
    // plus delta read, input, resize, status JSON, and clean close.
    a.free(try mgr.saveConfigJsonAlloc(a, if (is_windows) "{\"shell\":\"cmd\"}" else "{\"shell\":\"sh\"}"));
    const command = if (is_windows) "echo KEPHAL_NO_PROJECT_CLI_^OK" else "printf 'KEPHAL_NO_PROJECT_CLI_%s\\n' OK";
    const bid = try mgr.spawnCliTab("", "", "shell", command, "");
    defer a.free(bid);
    try std.testing.expect(std.mem.startsWith(u8, bid, "vpty-"));
    const tab_sess = mgr.retainCliSession(bid).?;
    defer tab_sess.release();
    try expectPtyOutput(tab_sess, "KEPHAL_NO_PROJECT_CLI_OK");
    const status_json = try mgr.statusJsonAlloc(a);
    defer a.free(status_json);
    try std.testing.expect(std.mem.indexOf(u8, status_json, bid) != null);
    try std.testing.expect(mgr.closeCliTab(bid));
    try expectSoleOwner(io, tab_sess, true);

    // Verify global (no-project / no-thread) session terminal attach in home directory.
    try mgr.attachThreadTerminal("__global__", "__global__", "", 80, 24, true);
    const global_sess = mgr.retainThreadSession("__global__").?;
    defer global_sess.release();
    try std.testing.expect(global_sess.cwd.len > 0);
    try mgr.attachThreadTerminal("__global__", "__global__", "", 90, 26, true);
    const reattached = mgr.retainThreadSession("__global__").?;
    try std.testing.expect(reattached == global_sess);
    reattached.release();
    try std.testing.expectError(error.TerminalWorkspaceChanged, mgr.attachThreadTerminal("__global__", "__global__", "/other", 90, 26, true));
    try std.testing.expect(mgr.closeSession("__global__"));
    try expectSoleOwner(io, global_sess, true);
}

test "PTY hangup preserves the entire last burst across reader buffers" {
    if (is_windows) return error.SkipZigTest;
    const t = std.testing;
    var workers: PtyWorkers = .{};
    const sess = try PtySession.spawnEx(t.allocator, "tail", .{
        .shell_path = "/bin/sh",
        .args = &.{ "-c", "printf '%32768sPTY-END' ''" },
        .login_shell = false,
        .cwd = "/tmp",
        .workers = &workers,
    });
    defer {
        sess.stop(true);
        sess.release();
        workers.wait();
    }
    try expectSoleOwner(t.io, sess, true);
    const output = try sess.replayAlloc(t.allocator);
    defer t.allocator.free(output);
    try t.expectEqual(32768 + "PTY-END".len, output.len);
    try t.expect(std.mem.allEqual(u8, output[0..32768], ' '));
    try t.expectEqualStrings("PTY-END", output[32768..]);
}

test "PTY close lets a cooperative child exit and reaps an unresponsive child without EOF" {
    if (is_windows) return error.SkipZigTest;
    const t = std.testing;
    for ([_]bool{ false, true }) |ignore| {
        const script = if (ignore)
            "trap '' HUP TERM; echo READY; exec /bin/sleep 30"
        else
            "trap 'exit 23' HUP TERM; echo READY; read -r line";
        const sess = try PtySession.spawnEx(t.allocator, "close-test", .{
            .shell_path = "/bin/sh",
            .args = &.{ "-c", script },
            .cwd = "/tmp",
        });
        defer {
            sess.stop(true);
            expectSoleOwner(t.io, sess, true) catch {};
            sess.release();
        }
        try expectPtyOutput(sess, "READY");
        sess.stop(false);
        sess.stop(false);
        try expectSoleOwner(t.io, sess, true);
        try t.expectEqual(@as(i32, if (ignore) 137 else 23), sess.exit_code.load(.acquire));
    }
}

test "PtySession width-segmented replay preserves exact historical cols across resizes" {
    const a = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var ring = try RingBuffer.init(a, 64);
    defer ring.deinit(a);

    var sess: PtySession = .{
        .allocator = a,
        .id = @constCast("seg-test"),
        .cwd = @constCast("/tmp"),
        .title = @constCast("zsh"),
        .master_fd = if (is_windows) null else -1,
        .child_pid = 0,
        .cols = 236,
        .rows = 55,
        .ring = ring,
        .loc = location.LocationTracker.init("zsh", "/tmp"),
    };
    sess.recordResizeMarkLocked(0, 236, 55);

    // Emit 10 bytes at 236x55, resize to 120x40, emit 8 bytes, then resize to 80x24 at EOF.
    {
        sess.mu.lockUncancelable(io);
        defer sess.mu.unlock(io);
        sess.ring.append("0123456789");
        sess.total_bytes += 10;
        sess.cols = 120;
        sess.rows = 40;
        sess.recordResizeMarkLocked(sess.total_bytes, 120, 40);
        sess.ring.append("abcdefgh");
        sess.total_bytes += 8;
        sess.cols = 80;
        sess.rows = 24;
        sess.recordResizeMarkLocked(sess.total_bytes, 80, 24);
    }

    // Segment 1: bytes 0..10 must replay at 236x55 with reset=true and has_more=true!
    const d1 = try sess.readDeltaAlloc(a, 0, 0);
    defer a.free(d1.bytes);
    try std.testing.expect(d1.reset);
    try std.testing.expect(d1.has_more);
    try std.testing.expectEqual(@as(u16, 236), d1.cols);
    try std.testing.expectEqual(@as(u16, 55), d1.rows);
    try std.testing.expectEqualStrings("0123456789", d1.bytes);
    try std.testing.expectEqual(@as(u64, 10), d1.next_cursor);

    // Segment 2: bytes 10..18 must replay at 120x40 with reset=false and has_more=false!
    const d2 = try sess.readDeltaAlloc(a, d1.next_cursor, 0);
    defer a.free(d2.bytes);
    try std.testing.expect(!d2.reset);
    try std.testing.expect(!d2.has_more);
    try std.testing.expectEqual(@as(u16, 120), d2.cols);
    try std.testing.expectEqual(@as(u16, 40), d2.rows);
    try std.testing.expectEqualStrings("abcdefgh", d2.bytes);
    try std.testing.expectEqual(@as(u64, 18), d2.next_cursor);
}

test "CLI terminal tab automatically closes and notifies callback when shell exits" {
    const a = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var mgr: PtyManager = .{ .allocator = a };
    defer mgr.deinit();

    const ExitSink = struct {
        fired: std.atomic.Value(bool) = .init(false),
        fn onExit(ctx: *anyopaque, _: []const u8, _: i32) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.fired.store(true, .release);
        }
    };
    var sink: ExitSink = .{};
    mgr.setExitCallback(&sink, ExitSink.onExit);

    const bid = try mgr.spawnCliTab("", "", "shell", "exit", "");
    defer a.free(bid);
    const sess = mgr.retainCliSession(bid);
    defer if (sess) |s| s.release();

    var waits: usize = 0;
    while (waits < 200 and !sink.fired.load(.acquire)) : (waits += 1) {
        io.sleep(.fromMilliseconds(20), .awake) catch break;
    }
    try std.testing.expect(sink.fired.load(.acquire));
    if (sess) |s| try expectSoleOwner(io, s, false);

    const status_json = try mgr.statusJsonAlloc(a);
    defer a.free(status_json);
    try std.testing.expect(std.mem.indexOf(u8, status_json, bid) == null);
    try std.testing.expect(mgr.retainCliSession(bid) == null);
}

test "Unix shell candidates resolve through PATH" {
    if (is_windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    for (unix_shell_candidates) |cand| {
        if (!std.mem.eql(u8, cand.id, "bash")) continue;
        const p = try findCandidatePathAlloc(a, cand);
        defer a.free(p);
        try std.testing.expect(std.fs.path.isAbsolute(p));
        try std.testing.expectEqualStrings("bash", std.fs.path.basename(p));
    }
}

test "Issue #25: VtQueryResponder answers DA1/DA2/DSR/XTVERSION across split chunks and ignores OSC/UTF-8" {
    const a = std.testing.allocator;
    const Sink = struct {
        a: Allocator,
        buf: std.ArrayList(u8) = .empty,
        fn emit(self: *@This(), reply: PtySession.VtQueryResponder.Reply) void {
            self.buf.appendSlice(self.a, reply.bytes()) catch {};
        }
    };
    var sink: Sink = .{ .a = a };
    defer sink.buf.deinit(a);
    var r: PtySession.VtQueryResponder = .{};

    // Split DA1 across chunks, plus DA1 with explicit 0 param, DA2, DSR-5, XTVERSION.
    r.feed("hello \x1b", &sink, Sink.emit);
    r.feed("[c", &sink, Sink.emit);
    try std.testing.expectEqualStrings("\x1b[?62;22c", sink.buf.items);

    sink.buf.clearRetainingCapacity();
    r.feed("\x1b[0c\x1b[>c\x1b[5n\x1b[>0q", &sink, Sink.emit);
    try std.testing.expectEqualStrings("\x1b[?62;22c\x1b[>1;0;0c\x1b[0n\x1bP>|Kephal\x1b\\", sink.buf.items);

    // Must ignore DA1 bytes embedded inside an OSC title string or UTF-8 containing 0x9b.
    sink.buf.clearRetainingCapacity();
    r.feed("\x1b]0;title \x1b[c\x07\xe4\xb8\x9b[c\x1b(c", &sink, Sink.emit);
    try std.testing.expectEqual(@as(usize, 0), sink.buf.items.len);
}

test "PTY replies survive a full input queue and a second blocked reply cannot pin a keeper" {
    if (!keeper.supported) return error.SkipZigTest;
    const t = std.testing;
    const Pair = struct {
        extern "c" fn socketpair(domain: c_int, kind: c_int, protocol: c_int, fds: *[2]c_int) c_int;

        fn paste(sess: *PtySession, data: []const u8) void {
            // The peer below checks the exact bytes and detects short writes.
            sess.write(data) catch {};
        }

        fn send(fd: c_int, data: []const u8) !void {
            var writable = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.OUT, .revents = 0 }};
            var pos: usize = 0;
            while (pos < data.len) {
                const n = std.c.write(fd, data[pos..].ptr, data.len - pos);
                if (n > 0) {
                    pos += @intCast(n);
                } else switch (std.c.errno(n)) {
                    .INTR => continue,
                    .AGAIN => if (try std.posix.poll(&writable, 2000) == 0) return error.StalledPtyReader,
                    else => return error.IoWriteFailed,
                }
            }
        }

        fn fill(fd: c_int) !usize {
            const chunk: [4096]u8 = @splat('x');
            var sent: usize = 0;
            while (sent < 8 << 20) {
                const n = std.c.write(fd, &chunk, chunk.len);
                if (n > 0) {
                    sent += @intCast(n);
                } else switch (std.c.errno(n)) {
                    .AGAIN => return sent,
                    .INTR => continue,
                    else => return error.IoWriteFailed,
                }
            }
            return error.QueueDidNotFill;
        }
    };
    // A full-duplex pair stands in for a quiet keeper. Its input capacity is
    // finite and the test decides exactly when the other end starts reading.
    var mgr: PtyManager = .{ .allocator = t.allocator };
    defer mgr.deinit();
    var fds: [2]c_int = undefined;
    if (Pair.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &fds) != 0) return error.SocketPairFailed;
    mgr.adoptCliTab(.{ .block_id = "vpty-8", .rows = 1 }, .{ .master = fds[0], .sock = fds[1], .pid = 0 }) catch |err| {
        unix_pty.closePipe(fds);
        return err;
    };
    const sess = mgr.retainCliSession("vpty-8") orelse return error.MissingCliSession;
    defer sess.release();
    const flags = std.c.fcntl(fds[0], std.c.F.GETFL, @as(c_int, 0));
    const nonblock: c_int = @bitCast(std.c.O{ .NONBLOCK = true });
    try t.expect(flags >= 0 and flags & nonblock != 0);
    try unix_pty.makeNonBlocking(fds[1]);

    // A paste longer than the socket buffer must not be split by a DA1 reply.
    const text = try t.allocator.alloc(u8, 512 << 10);
    defer t.allocator.free(text);
    @memset(text, 'x');
    const paste = (try sendInputAlloc(t.allocator, "paste", text, true)).?;
    defer t.allocator.free(paste);
    const writer = try std.Thread.spawn(shared.worker_thread, Pair.paste, .{ sess, paste });
    defer writer.join();
    errdefer sess.stop(true);
    var peer = [_]std.posix.pollfd{.{ .fd = fds[1], .events = std.posix.POLL.IN, .revents = 0 }};
    if (try std.posix.poll(&peer, 2000) == 0) return error.MissingPtyInput;
    const replies = "\x1b[?62;22c\x1b[0n\x1bP>|Kephal\x1b\\";
    try Pair.send(fds[1], "\x1b[c");
    try expectPtyOutput(sess, "\x1b[c");
    // The child has more output than fits in the socket before it can read
    // the paste. Wait for the first query to require another reader pass.
    try Pair.send(fds[1], text);
    const more = "OUTPUT DURING PASTE\x1b[5n\x1b[>q";
    try Pair.send(fds[1], more);
    try expectPtyOutput(sess, more);
    const bytes = try t.allocator.alloc(u8, paste.len + replies.len);
    defer t.allocator.free(bytes);
    var pos: usize = 0;
    while (pos < bytes.len) {
        if (try std.posix.poll(&peer, 2000) == 0) return error.MissingPtyReply;
        const n = std.c.read(fds[1], bytes[pos..].ptr, bytes.len - pos);
        if (n <= 0) return error.MissingPtyReply;
        pos += @intCast(n);
    }
    try t.expect(std.mem.eql(u8, paste, bytes[0..paste.len]));
    try t.expectEqualStrings(replies, bytes[paste.len..]);

    _ = try Pair.fill(fds[0]);
    try Pair.send(fds[1], "\x1b[>c");
    try expectPtyOutput(sess, "\x1b[>c");
    // A non-reading child can also exhaust the reply queue. Keep draining.
    const flood: [32 * 1024][3]u8 = @splat("\x1b[c".*);
    try Pair.send(fds[1], std.mem.asBytes(&flood));
    const last = "OUTPUT WITH FULL INPUT";
    try Pair.send(fds[1], last);
    try expectPtyOutput(sess, last);
    // Leave the queue full. Manager teardown must wake the reply writer.
}

test "ConPTY stop interrupts a pending input write while the pipe is still open" {
    if (!is_windows) return error.SkipZigTest;
    const t = std.testing;
    const Pending = struct {
        done: std.Io.Event = .unset,
        interrupted: bool = false,

        fn write(self: *@This(), session: *PtySession) void {
            defer self.done.set(std.testing.io);
            const data: [65536]u8 = @splat('x');
            session.write(&data) catch |err| {
                self.interrupted = err == error.Closed;
            };
        }
    };
    const sess = try PtySession.prepare(t.allocator, "blocked", .{}, "", "shell", 80, 24);
    defer sess.release();
    var peer: ?win_pty.HANDLE = null;
    if (win_pty.CreatePipe(&peer, &sess.win_in_write, null, 4096) == 0) return error.PipeFailed;
    var pending: Pending = .{};
    const writer = std.Thread.spawn(shared.worker_thread, Pending.write, .{ &pending, sess }) catch |err| {
        _ = win_pty.CloseHandle(peer.?);
        return err;
    };
    defer {
        // Also release a stuck writer if the assertion fails.
        _ = win_pty.CloseHandle(peer.?);
        writer.join();
    }
    // Reading just one byte proves the large synchronous write is in flight.
    var first: [1]u8 = undefined;
    var count: win_pty.DWORD = 0;
    try t.expect(win_pty.ReadFile(peer.?, &first, first.len, &count, null) != 0 and count == 1);
    sess.stop(true);
    try pending.done.waitTimeout(t.io, .{ .duration = .{ .raw = .fromSeconds(3), .clock = .awake } });
    try t.expect(pending.interrupted);
}

test "Issue #25: live PTY answers the fish-style DA1 query before subsequent input" {
    if (is_windows) return error.SkipZigTest;
    const t = std.testing;
    const Client = struct {
        ready: std.Io.Event = .unset,
        session: *PtySession = undefined,

        fn onOutput(ctx: *anyopaque, _: []const u8, data: []const u8) void {
            if (std.mem.indexOfScalar(u8, data, '!') == null) return;
            const client: *@This() = @ptrCast(@alignCast(ctx));
            client.ready.waitUncancelable(std.testing.io);
            client.session.write("K") catch {};
        }
    };
    var client: Client = .{};
    var workers: PtyWorkers = .{};
    const sess = try PtySession.spawnEx(t.allocator, "da1-live", .{
        .shell_path = "/bin/sh",
        .login_shell = false,
        .cwd = "/tmp",
        // The marker follows the query. Its output callback types a key
        // immediately, even if the reply thread has not yet been scheduled.
        .args = &.{ "-c", "stty -echo raw; printf '\\033[c!'; dd bs=1 count=10 2>/dev/null; printf END" },
        .on_output = Client.onOutput,
        .on_output_ctx = &client,
        .workers = &workers,
    });
    defer {
        sess.stop(true);
        sess.release();
        workers.wait();
    }
    client.session = sess;
    client.ready.set(t.io);
    try expectSoleOwner(t.io, sess, true);
    const out = try sess.replayAlloc(t.allocator);
    defer t.allocator.free(out);
    try t.expectEqualStrings("\x1b[c!\x1b[?62;22cKEND", out);
}

test "ConPtyOsc133AFilter strips OSC 133;A across split chunks while keeping other OSCs intact" {
    const t = std.testing;
    var f: PtySession.ConPtyOsc133AFilter = .{};
    var out: [512]u8 = undefined;

    // 1. Exact Nushell ConPTY sequence: drops 133;A;k=i;click_events=1, keeps 133;P, 133;B, 0;, 9;9;
    const sample =
        "\x1b]0;D:\\code\\Akivili\x07" ++
        "\x1b]9;9;D:\\code\\Akivili\x1b\\" ++
        "\x1b[120C\x1b]133;A;k=i;click_events=1\x1b\\" ++
        "\x1b[18;1HD:\\code\\Akivili> " ++
        "\x1b]133;P;k=r\x1b\\2026年12月16日\x1b]133;B\x1b\\" ++
        "\x1b]133;A\x07\x1b]133;A\x1b\\\x1b]133;C\x1b\\\x1b]133;D;0\x1b\\";
    const want =
        "\x1b]0;D:\\code\\Akivili\x07" ++
        "\x1b]9;9;D:\\code\\Akivili\x1b\\" ++
        "\x1b[120C" ++
        "\x1b[18;1HD:\\code\\Akivili> " ++
        "\x1b]133;P;k=r\x1b\\2026年12月16日\x1b]133;B\x1b\\" ++
        "\x1b]133;C\x1b\\\x1b]133;D;0\x1b\\";
    try t.expectEqualStrings(want, f.filterBuf(sample, &out));

    // 2. Byte-by-byte streaming produces the exact same output (worst-case chunk splitting).
    var f2: PtySession.ConPtyOsc133AFilter = .{};
    var acc: std.ArrayList(u8) = .empty;
    defer acc.deinit(t.allocator);
    var tiny: [16]u8 = undefined;
    for (sample) |byte| {
        const piece = f2.filterBuf(&.{byte}, &tiny);
        try acc.appendSlice(t.allocator, piece);
    }
    try t.expectEqualStrings(want, acc.items);

    // 3. Non-133;A sequences with shared prefix (e.g. 133;AB) pass through intact.
    var f3: PtySession.ConPtyOsc133AFilter = .{};
    const other = "\x1b]133;AB;x=1\x1b\\ok\x1b[32mhi";
    try t.expectEqualStrings(other, f3.filterBuf(other, &out));
}

test "Codex CLI uses its private profile on open, reopen and fresh attach" {
    if (is_windows) return error.SkipZigTest;
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    defer a.free(dir);
    // This shell checks the child environment without executing a real agent.
    {
        const file = try tmp.dir.createFile(t.io, "check-profile", .{});
        defer file.close(t.io);
        try file.writeStreamingAll(t.io,
            \\#!/bin/sh
            \\test "$CODEX_HOME" = "$PWD/runtime-profiles/codex/cli" &&
            \\test "$CODEX_SQLITE_HOME" = "$CODEX_HOME" &&
            \\test -z "$CODEX_THREAD_ID$CODEX_SESSION_ID" && echo PRIVATE_PROFILE
            \\read -r done
            \\
        );
        try file.setPermissions(t.io, .executable_file);
    }
    const shell = try tmp.dir.realPathFileAlloc(t.io, "check-profile", a);
    defer a.free(shell);
    var mgr: PtyManager = .{ .allocator = a, .data_dir = dir };
    defer mgr.deinit();
    const config = try std.json.Stringify.valueAlloc(a, .{ .shell = "custom", .custom_shell_path = shell }, .{});
    defer a.free(config);
    a.free(try mgr.saveConfigJsonAlloc(a, config));
    const id = try mgr.spawnCliTab("", dir, "codex", "", "");
    defer a.free(id);
    for (0..3) |step| {
        if (step == 1) try t.expect(try mgr.reopenCliTab(id, 80, 24));
        if (step == 2) {
            // Model a restored tab whose original PTY is gone.
            mgr.mu.lockUncancelable(t.io);
            const old = mgr.cli_tabs.items[0].session.?;
            mgr.cli_tabs.items[0].session = null;
            mgr.mu.unlock(t.io);
            old.stop(true);
            old.release();
            try t.expect(try mgr.attachCliPty(id, 80, 24));
        }
        const sess = mgr.retainCliSession(id) orelse return error.MissingCliSession;
        defer sess.release();
        for (0..80) |_| {
            const delta = try sess.readDeltaAlloc(a, 0, 50);
            defer a.free(delta.bytes);
            if (std.mem.indexOf(u8, delta.bytes, "PRIVATE_PROFILE") != null) break;
        } else return error.MissingCodexProfile;
    }
}

test "CLI initial input cannot pin the manager when a child stops reading" {
    if (is_windows) return error.SkipZigTest;
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    defer a.free(dir);
    // Issue a query but never read the response or the initial input.
    // The sleep bounds a broken implementation. Shutdown should interrupt it.
    try tmp.dir.writeFile(t.io, .{ .sub_path = "quiet.sh", .data =
        \\stty raw -echo || exit 1
        \\printf '\033[cQUIET'
        \\exec sleep 8
        \\
    });
    var mgr: PtyManager = .{ .allocator = a };
    var running = true;
    defer if (running) mgr.deinit();
    a.free(try mgr.saveConfigJsonAlloc(a,
        \\{"shell":"custom","custom_shell_path":"/bin/sh","custom_shell_args":"quiet.sh"}
    ));
    const prompt = try a.alloc(u8, 256 << 10);
    defer a.free(prompt);
    @memset(prompt, '\n');
    const id = try mgr.spawnCliTab("", dir, "shell", prompt, "");
    defer a.free(id);
    const sess = mgr.retainCliSession(id) orelse return error.MissingCliSession;
    defer sess.release();
    try expectPtyOutput(sess, "\x1b[cQUIET");
    mgr.deinit();
    running = false;
    try t.expect(sess.exited.load(.acquire));
    try t.expect(sess.exit_code.load(.acquire) != 0);
}

test "shell initial input is owned and precedes the next write exactly once" {
    if (is_windows) return error.SkipZigTest;
    const t = std.testing;
    var workers: PtyWorkers = .{};
    var prompt = "first".*;
    const sess = try PtySession.spawnEx(t.allocator, "initial", .{
        .shell_path = "/bin/sh",
        .args = &.{ "-c", "read -r one && read -r two && printf 'GOT:%s/%s' \"$one\" \"$two\"" },
        .cwd = "/tmp",
        .login_shell = false,
        .initial_prompt = &prompt,
        .workers = &workers,
    });
    defer {
        sess.stop(true);
        sess.release();
        workers.wait();
    }
    @memset(&prompt, 'z');
    try sess.write("second\r");
    try expectSoleOwner(t.io, sess, true);
    try expectPtyOutput(sess, "GOT:first/second");
}

test "CLI tab allocation failures leave no published session or outstanding worker" {
    if (is_windows) return error.SkipZigTest;
    const Check = struct {
        fn run(a: Allocator) !void {
            var mgr: PtyManager = .{ .allocator = a };
            defer mgr.deinit();
            const id = mgr.spawnCliTab("project", "/", "shell", ":", "parent") catch |err| {
                try std.testing.expectEqual(0, mgr.cli_tabs.items.len);
                try std.testing.expectEqual(0, mgr.last_spawned_block_id.len);
                return err;
            };
            defer a.free(id);
            try std.testing.expectEqualStrings(id, mgr.last_spawned_block_id);
            try std.testing.expect(mgr.closeCliTab(id));
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Check.run, .{});
}

test "closing a keeper tab reaps its program even after it drops the controlling tty" {
    if (!keeper.supported) return error.SkipZigTest;
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    defer a.free(dir);
    // Keep the socket name short even in a deeply nested checkout.
    const data_dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(data_dir);
    // On Linux use TIOCNOTTY when Python is available. On other hosts
    // exercise the same escalation with a signal-resistant shell.
    try tmp.dir.writeFile(t.io, .{ .sub_path = "resist.sh", .data =
        \\trap '' HUP TERM
        \\if [ "$(uname -s)" = Linux ] && command -v python3 >/dev/null; then
        \\    exec python3 -I -S -c 'import fcntl, termios, time
        \\fcntl.ioctl(0, termios.TIOCNOTTY)
        \\print("RESISTING", flush=True)
        \\time.sleep(8)'
        \\fi
        \\printf 'RESISTING'
        \\exec sleep 8
        \\
    });
    var mgr: PtyManager = .{ .allocator = a };
    var running = true;
    defer if (running) mgr.deinit();
    mgr.enableKeepers(data_dir, @import("test_options").kephal_exe);
    a.free(try mgr.saveConfigJsonAlloc(a,
        \\{"shell":"custom","custom_shell_path":"/bin/sh","custom_shell_args":"resist.sh"}
    ));
    const id = try mgr.spawnCliTab("", dir, "shell", "", "");
    defer a.free(id);
    errdefer if (running) {
        _ = mgr.closeCliTab(id);
    };
    const sess = mgr.retainCliSession(id) orelse return error.MissingCliSession;
    defer sess.release();
    try t.expect(sess.keeper_pid > 0);
    try expectPtyOutput(sess, "RESISTING");
    try t.expect(mgr.closeCliTab(id));
    mgr.deinit();
    running = false;
    try t.expect(sess.exited.load(.acquire));
    try t.expectEqual(137, sess.exit_code.load(.acquire));
}

test "reclaiming a CLI tab transfers keeper descriptors only after all allocations succeed" {
    if (!keeper.supported) return error.SkipZigTest;
    const Check = struct {
        fn run(a: Allocator) !void {
            var mgr: PtyManager = .{ .allocator = a };
            defer mgr.deinit();
            // No process is needed. An idle pipe keeps the reader waiting
            // until shutdown detaches the tab, just like a quiet keeper.
            const pipe = try unix_pty.wakePipe();
            mgr.adoptCliTab(.{
                .block_id = "vpty-7",
                .project_id = "project",
                .parent_id = "parent",
                .title = "reclaimed shell",
                .shell_path = "/bin/sh",
                .shell_label = "sh",
                .cwd = "/",
                .rows = 1,
            }, .{ .master = pipe[0], .sock = pipe[1], .pid = 0 }) catch |err| {
                unix_pty.closePipe(pipe);
                try std.testing.expectEqual(0, mgr.cli_tabs.items.len);
                return err;
            };
            const session = mgr.retainCliSession("vpty-7") orelse return error.MissingCliSession;
            defer session.release();
            try std.testing.expect(session.hasKeeper());
            try std.testing.expectEqualStrings("reclaimed shell", session.title);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Check.run, .{});
}

test "PtyManager.deinit drains a removed tab's exit callback and rejects a late attach" {
    const t = std.testing;
    const io = std.Io.Threaded.global_single_threaded.io();
    const ExitSink = struct {
        manager: *PtyManager,
        entered: std.Io.Event = .unset,
        rejected: bool = false,

        fn onExit(ctx: *anyopaque, id: []const u8, _: i32) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const callback_io = std.Io.Threaded.global_single_threaded.io();
            // The tab has already left the map. Re-enter the manager only
            // after teardown begins, while the worker still owns the session.
            self.entered.set(callback_io);
            self.manager.shutting_down.waitUncancelable(callback_io);
            _ = self.manager.attachCliPty(id, 80, 24) catch |err| {
                self.rejected = err == error.DaemonStopping;
                return;
            };
        }
    };
    var mgr: PtyManager = .{ .allocator = t.allocator };
    var sink: ExitSink = .{ .manager = &mgr };
    mgr.setExitCallback(&sink, ExitSink.onExit);
    {
        defer mgr.deinit();
        const id = try mgr.spawnCliTab("", "", "shell", "exit", "");
        defer t.allocator.free(id);
        try sink.entered.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } });
        try t.expect(mgr.retainCliSession(id) == null);
    }
    try t.expect(sink.rejected);
}

test "PtyManager.deinit waits for recently closed CLI tabs before returning" {
    const a = std.testing.allocator;
    var mgr: PtyManager = .{ .allocator = a };
    defer mgr.deinit();
    var i: usize = 0;
    while (i < 4) : (i += 1) {
        const bid = try mgr.spawnCliTabSized("", "", "shell", "", "", 80, 24);
        defer a.free(bid);
        try std.testing.expect(mgr.closeCliTab(bid));
    }
}

test "buildWindowsCommandLineForBinAlloc uses native flags for Nushell, PowerShell, POSIX shells, and cmd.exe" {
    const a = std.testing.allocator;

    // Nushell must use `-l -c` with external `^` invocation, NEVER cmd.exe `/c`.
    const nu_bare = try buildWindowsCommandLineForBinAlloc(a, "C:\\Program Files\\nu\\bin\\nu.exe", "claude", "", "");
    defer a.free(nu_bare);
    try std.testing.expectEqualStrings("\"C:\\Program Files\\nu\\bin\\nu.exe\" -l -c ^claude", nu_bare);
    try std.testing.expect(std.mem.indexOf(u8, nu_bare, " /c ") == null);

    const nu_full = try buildWindowsCommandLineForBinAlloc(a, "C:\\nu\\nu.exe", "C:\\Program Files\\Codex\\codex.exe", "fix \"bug\"", "");
    defer a.free(nu_full);
    try std.testing.expect(std.mem.startsWith(u8, nu_full, "C:\\nu\\nu.exe -l -c "));
    try std.testing.expect(std.mem.indexOf(u8, nu_full, "^\\\"C:\\\\Program Files\\\\Codex\\\\codex.exe\\\"") != null);

    // PowerShell quotes full paths containing spaces with `& '...'`.
    const pwsh_full = try buildWindowsCommandLineForBinAlloc(a, "pwsh.exe", "C:\\Program Files\\Codex\\codex.exe", "hi", "");
    defer a.free(pwsh_full);
    try std.testing.expectEqualStrings("pwsh.exe -NoLogo -Command \"& 'C:\\Program Files\\Codex\\codex.exe' 'hi'\"", pwsh_full);

    // cmd.exe uses `/s /c "..."` when paths or prompts require quoting.
    const cmd_full = try buildWindowsCommandLineForBinAlloc(a, "C:\\Windows\\System32\\cmd.exe", "C:\\Program Files\\Codex\\codex.exe", "hi there", "");
    defer a.free(cmd_full);
    try std.testing.expectEqualStrings("C:\\Windows\\System32\\cmd.exe /s /c \"\"C:\\Program Files\\Codex\\codex.exe\" \"hi there\"\"", cmd_full);

    // POSIX shells on Windows (Git Bash / zsh / fish) use `-lc`.
    const bash_cmd = try buildWindowsCommandLineForBinAlloc(a, "C:\\Git\\bin\\bash.exe", "claude", "check", "");
    defer a.free(bash_cmd);
    try std.testing.expectEqualStrings("C:\\Git\\bin\\bash.exe -lc \"exec claude 'check'\"", bash_cmd);

    // POSIX shells cannot directly exec `.cmd`/`.bat` shims; when no extensionless POSIX
    // sibling exists, pass the shim path and prompt via delayed-expanded env vars into
    // `cmd.exe /d /v:on /c` so spaces, quotes, pipes, `%VAR%`, and `!` are never reparsed.
    const bash_shim_no_prompt = try buildWindowsPosixAgentCommandZ(a, "C:\\Program Files & (1)\\my agent.cmd", "");
    defer a.free(bash_shim_no_prompt);
    try std.testing.expectEqualStrings(
        "exec env MSYS_NO_PATHCONV=1 KEPHAL_SHIM_BIN='\"C:\\Program Files & (1)\\my agent.cmd\"' cmd.exe /d /v:on /c '!KEPHAL_SHIM_BIN!'",
        bash_shim_no_prompt,
    );

    const bash_shim_prompt = try buildWindowsPosixAgentCommandZ(
        a,
        "C:\\NonExistent\\opencode.cmd",
        "say \"hi | bye & ok\" %PATH% ^ !x! \\\"q\\\" end\\",
    );
    defer a.free(bash_shim_prompt);
    try std.testing.expectEqualStrings(
        "exec env MSYS_NO_PATHCONV=1 KEPHAL_SHIM_BIN='\"C:\\NonExistent\\opencode.cmd\"' KEPHAL_SHIM_ARG='\"say \"\"hi | bye & ok\"\" %PATH% ^^ ^!x^! \\\\\"\"q\\\\\"\" end\\\\\"' cmd.exe /d /v:on /c '!KEPHAL_SHIM_BIN!' '!KEPHAL_SHIM_ARG!'",
        bash_shim_prompt,
    );

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "dima", .data = "#!/bin/sh\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "dima.cmd", .data = "@echo off\r\n" });
    const tmp_root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(tmp_root);
    const dima_cmd = try std.fs.path.join(a, &.{ tmp_root, "dima.cmd" });
    defer a.free(dima_cmd);
    const dima_posix = try std.fs.path.join(a, &.{ tmp_root, "dima" });
    defer a.free(dima_posix);
    const bash_sibling = try buildWindowsCommandLineForBinAlloc(a, "C:\\Git\\bin\\bash.exe", dima_cmd, "", "");
    defer a.free(bash_sibling);
    try std.testing.expect(std.mem.indexOf(u8, bash_sibling, dima_posix) != null);
    try std.testing.expect(std.mem.indexOf(u8, bash_sibling, ".cmd") == null);
}

test "buildUnixPathEntriesAlloc preserves PATH and Homebrew order and appends Nix/Guix profiles" {
    const a = std.testing.allocator;
    const dirs = try buildUnixPathEntriesAlloc(a, "/custom/bin:/usr/bin:/bin", "/home/alice", "alice");
    defer {
        for (dirs) |d| a.free(d);
        a.free(dirs);
    }
    // Existing PATH entries stay first in order.
    try std.testing.expectEqualStrings("/custom/bin", dirs[0]);
    try std.testing.expectEqualStrings("/usr/bin", dirs[1]);
    try std.testing.expectEqualStrings("/bin", dirs[2]);
    // Homebrew dirs stay next in original order.
    try std.testing.expectEqualStrings("/opt/homebrew/bin", dirs[3]);
    try std.testing.expectEqualStrings("/opt/homebrew/sbin", dirs[4]);
    try std.testing.expectEqualStrings("/usr/local/bin", dirs[5]);
    // All Nix & Guix profile dirs are included.
    const expected_nix_guix = [_][]const u8{
        "/run/current-system/sw/bin",
        "/nix/var/nix/profiles/default/bin",
        "/home/alice/.nix-profile/bin",
        "/etc/profiles/per-user/alice/bin",
        "/run/current-system/profile/bin",
        "/home/alice/.guix-profile/bin",
    };
    for (expected_nix_guix) |want| {
        var found = false;
        for (dirs) |d| if (std.mem.eql(u8, d, want)) {
            found = true;
            break;
        };
        try std.testing.expect(found);
    }

    // Empty USER skips /etc/profiles/per-user/... and existing entries are not duplicated.
    const dedup = try buildUnixPathEntriesAlloc(a, "/run/current-system/sw/bin:/usr/bin", "/home/bob", "");
    defer {
        for (dedup) |d| a.free(d);
        a.free(dedup);
    }
    var sw_count: usize = 0;
    for (dedup) |d| {
        if (std.mem.eql(u8, d, "/run/current-system/sw/bin")) sw_count += 1;
        try std.testing.expect(!std.mem.startsWith(u8, d, "/etc/profiles/per-user/"));
    }
    try std.testing.expectEqual(@as(usize, 1), sw_count);
}
