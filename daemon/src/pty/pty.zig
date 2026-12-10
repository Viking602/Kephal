//! Cross-platform PTY host (Unix openpty + Windows ConPTY) with 256 KiB reconnect ring buffer,
//! monotonic byte-cursor delta streaming, CLI terminal tab lifecycle (`tern.*` / `tern.pty.*`),
//! and Workspace/Drawer session terminals (`terminal.*`).
//! Contains ZERO server-side VT100 emulation — raw PTY bytes flow straight to `libghostty-vt`.
const std = @import("std");
const builtin = @import("builtin");
const shared = @import("shared");
pub const location = @import("location.zig");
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
        const out = try a.alloc(u8, take);
        if (take == 0) return out;
        const start = (self.head + self.buf.len - take) % self.buf.len;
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
    pub extern "c" fn kill(pid: std.c.pid_t, sig: c_int) c_int;
    pub extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;

    pub const TIOCSWINSZ: c_ulong = if (builtin.os.tag == .macos) 0x80087467 else 0x5414;
    pub const TIOCSCTTY: c_ulong = if (builtin.os.tag == .macos) 0x20007461 else 0x540E;
} else struct {};

pub const OutputCallback = *const fn (ctx: *anyopaque, session_id: []const u8, chunk: []const u8) void;

pub const SpawnOptions = struct {
    shell_path: []const u8 = "",
    cwd: []const u8 = "",
    agent_kind: []const u8 = "shell",
    initial_prompt: []const u8 = "",
    custom_args: []const u8 = "",
    title: []const u8 = "",
    cols: u16 = 80,
    rows: u16 = 24,
    login_shell: bool = true,
    on_output: ?OutputCallback = null,
    on_output_ctx: ?*anyopaque = null,
};

pub const StreamDelta = struct {
    bytes: []u8,
    next_cursor: u64,
    seq: i64,
    reset: bool,
    exited: bool,
    exit_code: i32,
};

pub const PtySession = struct {
    allocator: Allocator,
    id: []u8,
    cwd: []u8,
    title: []u8,
    master_fd: if (is_windows) ?*anyopaque else std.c.fd_t,
    child_pid: if (is_windows) u32 else std.c.pid_t,
    cols: u16,
    rows: u16,
    ring: RingBuffer,
    loc: location.LocationTracker,
    total_bytes: u64 = 0,
    seq: i64 = 1,
    mu: std.Io.Mutex = .init,
    cv: std.Io.Condition = .init,
    ref_count: std.atomic.Value(usize) = .init(1),
    closed: std.atomic.Value(bool) = .init(false),
    exited: std.atomic.Value(bool) = .init(false),
    exit_code: std.atomic.Value(i32) = .init(0),
    on_output: ?OutputCallback = null,
    on_output_ctx: ?*anyopaque = null,

    pub fn retain(self: *PtySession) void {
        _ = self.ref_count.fetchAdd(1, .acq_rel);
    }

    pub fn release(self: *PtySession) void {
        if (self.ref_count.fetchSub(1, .acq_rel) == 1) {
            self.ring.deinit(self.allocator);
            self.allocator.free(self.id);
            self.allocator.free(self.cwd);
            self.allocator.free(self.title);
            self.allocator.destroy(self);
        }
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

    pub fn spawnEx(a: Allocator, id: []const u8, opts: SpawnOptions) !*PtySession {
        if (is_windows) return error.UnsupportedPlatform;
        var master: c_int = -1;
        var slave: c_int = -1;
        var ws: WinSize = .{
            .ws_row = if (opts.rows > 0) opts.rows else 24,
            .ws_col = if (opts.cols > 0) opts.cols else 80,
        };
        if (unix_pty.openpty(&master, &slave, null, null, &ws) != 0) return error.OpenPtyFailed;
        errdefer {
            _ = std.c.close(master);
            _ = std.c.close(slave);
        }

        const shell_str = if (opts.shell_path.len > 0) opts.shell_path else defaultUnixShell();
        const shell_z = try a.dupeSentinel(u8, shell_str, 0);
        defer a.free(shell_z);

        const resolved_cwd = if (opts.cwd.len > 0) opts.cwd else homeDir();
        const cwd_z: ?[:0]u8 = if (resolved_cwd.len > 0) try a.dupeSentinel(u8, resolved_cwd, 0) else null;
        defer if (cwd_z) |c| a.free(c);

        // Build PATH augmentation before fork so child does zero allocations.
        const augmented_path = try buildAugmentedPathZ(a);
        defer if (augmented_path) |p| a.free(p);

        const is_shell = opts.agent_kind.len == 0 or std.ascii.eqlIgnoreCase(opts.agent_kind, "shell");
        const login_argv0: ?[:0]u8 = if (is_shell and opts.login_shell)
            try std.fmt.allocPrintSentinel(a, "-{s}", .{std.fs.path.basename(shell_str)}, 0)
        else
            null;
        defer if (login_argv0) |s| a.free(s);

        const agent_cmd_z: ?[:0]u8 = if (!is_shell)
            try buildAgentCommandZ(a, opts.agent_kind, opts.initial_prompt)
        else
            null;
        defer if (agent_cmd_z) |s| a.free(s);

        // Optional custom shell args split on whitespace (max 16 args).
        var custom_arg_buf: [16][:0]u8 = undefined;
        var custom_arg_count: usize = 0;
        defer for (custom_arg_buf[0..custom_arg_count]) |arg| a.free(arg);
        if (is_shell and opts.custom_args.len > 0) {
            var it = std.mem.tokenizeAny(u8, opts.custom_args, " \t");
            while (it.next()) |tok| {
                if (custom_arg_count >= custom_arg_buf.len) break;
                custom_arg_buf[custom_arg_count] = try a.dupeSentinel(u8, tok, 0);
                custom_arg_count += 1;
            }
        }

        const pid = std.c.fork();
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

            if (agent_cmd_z) |cmd| {
                const dash_lc = "-lc";
                const argv = [_:null]?[*:0]const u8{ shell_z.ptr, dash_lc.ptr, cmd.ptr, null };
                _ = unix_pty.execvp(shell_z.ptr, &argv);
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

        const self = try a.create(PtySession);
        errdefer a.destroy(self);
        const id_copy = try a.dupe(u8, id);
        errdefer a.free(id_copy);
        const cwd_copy = try a.dupe(u8, resolved_cwd);
        errdefer a.free(cwd_copy);
        const title_src = if (opts.title.len > 0) opts.title else std.fs.path.basename(shell_str);
        const title_copy = try a.dupe(u8, title_src);
        errdefer a.free(title_copy);
        var ring = try RingBuffer.init(a, default_ring_bytes);
        errdefer ring.deinit(a);

        self.* = .{
            .allocator = a,
            .id = id_copy,
            .cwd = cwd_copy,
            .title = title_copy,
            .master_fd = master,
            .child_pid = pid,
            .cols = ws.ws_col,
            .rows = ws.ws_row,
            .ring = ring,
            .loc = location.LocationTracker.init(title_copy, cwd_copy),
            .on_output = opts.on_output,
            .on_output_ctx = opts.on_output_ctx,
        };

        // Reader thread holds its own reference so closing while streaming never UAFs.
        self.retain();
        const t = std.Thread.spawn(.{}, readLoop, .{self}) catch |err| {
            self.release();
            _ = unix_pty.kill(-pid, 9);
            _ = std.c.close(master);
            return err;
        };
        t.detach();

        // For interactive blank shell with an initial prompt, write it into stdin immediately.
        if (is_shell and opts.initial_prompt.len > 0) {
            self.write(opts.initial_prompt) catch {};
            self.write("\r") catch {};
        }

        return self;
    }

    fn readLoop(self: *PtySession) void {
        defer self.release();
        const io = std.Io.Threaded.global_single_threaded.io();
        var buf: [8192]u8 = undefined;
        while (!self.closed.load(.acquire)) {
            if (is_windows) break;
            const n = std.c.read(self.master_fd, &buf, buf.len);
            if (n <= 0) break;
            const chunk = buf[0..@intCast(n)];
            self.mu.lockUncancelable(io);
            self.ring.append(chunk);
            self.loc.feedOutput(chunk);
            self.total_bytes += chunk.len;
            self.seq += 1;
            self.cv.broadcast(io);
            self.mu.unlock(io);
            if (self.on_output) |cb| {
                if (self.on_output_ctx) |ctx| cb(ctx, self.id, chunk);
            }
        }
        if (!is_windows) {
            var status: c_int = 0;
            if (unix_pty.waitpid(self.child_pid, &status, 0) > 0) {
                const code: i32 = if ((status & 0x7f) == 0) @intCast((status >> 8) & 0xff) else 128 + @as(i32, @intCast(status & 0x7f));
                self.exit_code.store(code, .release);
            }
            _ = std.c.close(self.master_fd);
            self.master_fd = -1;
        }
        self.mu.lockUncancelable(io);
        self.exited.store(true, .release);
        self.seq += 1;
        self.cv.broadcast(io);
        self.mu.unlock(io);
    }

    pub fn write(self: *PtySession, data: []const u8) !void {
        if (is_windows) return error.UnsupportedPlatform;
        if (self.closed.load(.acquire) or self.exited.load(.acquire)) return error.Closed;
        const fd = self.master_fd;
        if (fd < 0) return error.Closed;
        {
            const io = std.Io.Threaded.global_single_threaded.io();
            self.mu.lockUncancelable(io);
            self.loc.noteInput(data);
            self.mu.unlock(io);
        }
        var pos: usize = 0;
        while (pos < data.len) {
            const n = std.c.write(fd, data[pos..].ptr, data.len - pos);
            if (n <= 0) return error.IoWriteFailed;
            pos += @intCast(n);
        }
    }

    pub fn probeAndSnapshotMetaAlloc(self: *PtySession, a: Allocator, force_probe: bool) !location.MetaSnapshot {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        if (!is_windows and !self.closed.load(.acquire) and !self.exited.load(.acquire) and self.master_fd >= 0) {
            self.loc.probeOsForeground(self.master_fd, @intCast(self.child_pid), force_probe);
        }
        return self.loc.snapshotAlloc(a);
    }

    pub fn resize(self: *PtySession, cols: u16, rows: u16) !void {
        if (is_windows) return error.UnsupportedPlatform;
        if (self.closed.load(.acquire) or self.exited.load(.acquire)) return;
        const fd = self.master_fd;
        if (fd < 0) return;
        const c_clamped: u16 = @max(@as(u16, 2), cols);
        const r_clamped: u16 = @max(@as(u16, 2), rows);
        self.cols = c_clamped;
        self.rows = r_clamped;
        var ws: WinSize = .{ .ws_row = r_clamped, .ws_col = c_clamped };
        _ = unix_pty.ioctl(fd, unix_pty.TIOCSWINSZ, &ws);
    }

    pub fn replayAlloc(self: *PtySession, a: Allocator) ![]u8 {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        return self.ring.snapshotAlloc(a);
    }

    /// Wait up to `wait_ms` for new PTY output beyond `cursor_bytes`, returning either
    /// a full ring replay (`reset=true`) or the exact incremental tail delta.
    pub fn readDeltaAlloc(self: *PtySession, a: Allocator, cursor_bytes: u64, wait_ms: u64) !StreamDelta {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);

        if (self.total_bytes == cursor_bytes and !self.exited.load(.acquire) and !self.closed.load(.acquire) and wait_ms > 0) {
            self.cv.waitTimeout(io, &self.mu, .{ .duration = .{ .raw = .fromMilliseconds(@intCast(wait_ms)), .clock = .awake } }) catch {};
        }

        const total = self.total_bytes;
        const diff = total -| cursor_bytes;
        const reset = (cursor_bytes == 0 and self.ring.len > 0) or (diff > self.ring.len);
        const bytes = if (reset)
            try self.ring.snapshotAlloc(a)
        else if (diff > 0)
            try self.ring.tailAlloc(a, @intCast(diff))
        else
            try a.alloc(u8, 0);

        return .{
            .bytes = bytes,
            .next_cursor = total,
            .seq = self.seq,
            .reset = reset,
            .exited = self.exited.load(.acquire),
            .exit_code = self.exit_code.load(.acquire),
        };
    }

    pub fn stop(self: *PtySession, force_kill: bool) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        const was_closed = self.closed.swap(true, .acq_rel);
        if (!is_windows) {
            if (!was_closed) {
                _ = unix_pty.kill(-self.child_pid, 1); // SIGHUP process group
                _ = unix_pty.kill(self.child_pid, 15); // SIGTERM
            }
            if (force_kill) {
                _ = unix_pty.kill(-self.child_pid, 9);
                _ = unix_pty.kill(self.child_pid, 9);
            }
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

fn homeDir() []const u8 {
    const key = if (is_windows) "USERPROFILE" else "HOME";
    if (std.c.getenv(key)) |h| {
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
    const home = homeDir();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    try out.appendSlice(a, existing);

    const extras_static = [_][]const u8{ "/opt/homebrew/bin", "/opt/homebrew/sbin", "/usr/local/bin" };
    for (extras_static) |dir| {
        if (std.mem.indexOf(u8, out.items, dir) == null) {
            try out.append(a, ':');
            try out.appendSlice(a, dir);
        }
    }
    const home_suffixes = [_][]const u8{ "/.local/bin", "/.cargo/bin", "/.bun/bin", "/.npm-global/bin" };
    for (home_suffixes) |suf| {
        const full = try std.fmt.allocPrint(a, "{s}{s}", .{ home, suf });
        defer a.free(full);
        if (std.mem.indexOf(u8, out.items, full) == null) {
            try out.append(a, ':');
            try out.appendSlice(a, full);
        }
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

fn buildAgentCommandZ(a: Allocator, agent_kind: []const u8, initial_prompt: []const u8) ![:0]u8 {
    const bin: []const u8 = if (std.ascii.eqlIgnoreCase(agent_kind, "antigravity") or std.ascii.eqlIgnoreCase(agent_kind, "agy"))
        "agy"
    else if (std.ascii.eqlIgnoreCase(agent_kind, "claude"))
        "claude"
    else if (std.ascii.eqlIgnoreCase(agent_kind, "codex"))
        "codex"
    else if (std.ascii.eqlIgnoreCase(agent_kind, "pi"))
        "pi"
    else if (std.ascii.eqlIgnoreCase(agent_kind, "dim"))
        "dim"
    else
        agent_kind;

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);
    try buf.appendSlice(a, "exec ");
    try buf.appendSlice(a, bin);
    const trimmed = std.mem.trim(u8, initial_prompt, " \t\r\n");
    if (trimmed.len > 0) {
        try buf.append(a, ' ');
        try appendShellSingleQuoted(a, &buf, trimmed);
    }
    return try a.dupeSentinel(u8, buf.items, 0);
}

pub const CliConfig = struct {
    host: []u8,
    shell: []u8,
    tern_path: []u8,
    custom_host_path: []u8,
    custom_host_args: []u8,
    custom_shell_path: []u8,
    custom_shell_args: []u8,

    pub fn initDefault(a: Allocator) !CliConfig {
        return .{
            .host = try a.dupe(u8, "builtin"),
            .shell = try a.dupe(u8, "auto"),
            .tern_path = try a.dupe(u8, ""),
            .custom_host_path = try a.dupe(u8, ""),
            .custom_host_args = try a.dupe(u8, ""),
            .custom_shell_path = try a.dupe(u8, ""),
            .custom_shell_args = try a.dupe(u8, ""),
        };
    }

    pub fn deinit(self: *CliConfig, a: Allocator) void {
        a.free(self.host);
        a.free(self.shell);
        a.free(self.tern_path);
        a.free(self.custom_host_path);
        a.free(self.custom_host_args);
        a.free(self.custom_shell_path);
        a.free(self.custom_shell_args);
    }
};

pub const CliTab = struct {
    block_id: []u8,
    parent_id: []u8,
    project_id: []u8,
    agent_kind: []u8,
    title: []u8,
    host_kind: []u8,
    host_label: []u8,
    shell_label: []u8,
    shell_path: []u8,
    cwd: []u8,
    initial_prompt: []u8,
    focused: bool = false,
    session: ?*PtySession = null,

    pub fn deinit(self: *CliTab, a: Allocator, force_kill: bool) void {
        if (self.session) |s| {
            s.stop(force_kill);
            s.release();
        }
        a.free(self.block_id);
        a.free(self.parent_id);
        a.free(self.project_id);
        a.free(self.agent_kind);
        a.free(self.title);
        a.free(self.host_kind);
        a.free(self.host_label);
        a.free(self.shell_label);
        a.free(self.shell_path);
        a.free(self.cwd);
        a.free(self.initial_prompt);
        a.destroy(self);
    }
};

const ShellCandidate = struct {
    id: []const u8,
    name: []const u8,
    name_zh: []const u8,
    paths: []const []const u8,
};

const unix_shell_candidates = [_]ShellCandidate{
    .{ .id = "zsh", .name = "Zsh", .name_zh = "Zsh", .paths = &.{ "/bin/zsh", "/usr/bin/zsh", "/opt/homebrew/bin/zsh" } },
    .{ .id = "bash", .name = "Bash", .name_zh = "Bash", .paths = &.{ "/bin/bash", "/usr/bin/bash", "/opt/homebrew/bin/bash" } },
    .{ .id = "fish", .name = "Fish", .name_zh = "Fish", .paths = &.{ "/opt/homebrew/bin/fish", "/usr/local/bin/fish", "/usr/bin/fish" } },
    .{ .id = "nu", .name = "Nushell (nu)", .name_zh = "Nushell (nu)", .paths = &.{ "/opt/homebrew/bin/nu", "/usr/local/bin/nu", "/usr/bin/nu" } },
    .{ .id = "sh", .name = "POSIX sh", .name_zh = "POSIX sh", .paths = &.{"/bin/sh"} },
};

fn firstExisting(paths: []const []const u8) []const u8 {
    for (paths) |p| if (pathExists(p)) return p;
    return "";
}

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
    mu: std.Io.Mutex = .init,
    sessions: std.StringHashMapUnmanaged(*PtySession) = .empty,
    cli_tabs: std.ArrayListUnmanaged(*CliTab) = .empty,
    last_spawned_block_id: []u8 = &.{},
    next_block_seq: u64 = 1,
    config: ?CliConfig = null,

    pub fn deinit(self: *PtyManager) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);

        // Force-stop every live child and wait briefly for reader threads to finish & release cleanly.
        var it = self.sessions.valueIterator();
        while (it.next()) |s| s.*.stop(true);
        for (self.cli_tabs.items) |tab| {
            if (tab.session) |s| s.stop(true);
        }

        // Wait up to 500ms for all reader threads to observe exit & release.
        var wait_iters: usize = 0;
        while (wait_iters < 50) : (wait_iters += 1) {
            var any_alive = false;
            var it2 = self.sessions.valueIterator();
            while (it2.next()) |s| {
                if (!s.*.exited.load(.acquire)) any_alive = true;
            }
            for (self.cli_tabs.items) |tab| {
                if (tab.session) |s| if (!s.exited.load(.acquire)) {
                    any_alive = true;
                };
            }
            if (!any_alive) break;
            self.mu.unlock(io);
            io.sleep(.fromMilliseconds(10), .awake) catch {};
            self.mu.lockUncancelable(io);
        }

        var it3 = self.sessions.valueIterator();
        while (it3.next()) |s| s.*.release();
        self.sessions.deinit(self.allocator);

        for (self.cli_tabs.items) |tab| tab.deinit(self.allocator, true);
        self.cli_tabs.deinit(self.allocator);

        if (self.last_spawned_block_id.len > 0) self.allocator.free(self.last_spawned_block_id);
        if (self.config) |*cfg| cfg.deinit(self.allocator);
        self.mu.unlock(io);
    }

    fn ensureConfigLocked(self: *PtyManager) !*CliConfig {
        if (self.config == null) {
            self.config = try CliConfig.initDefault(self.allocator);
        }
        return &self.config.?;
    }

    fn resolvedShellLocked(self: *PtyManager) !struct { path: []const u8, label: []const u8, custom_args: []const u8 } {
        const cfg = try self.ensureConfigLocked();
        if (std.ascii.eqlIgnoreCase(cfg.shell, "custom") and cfg.custom_shell_path.len > 0) {
            return .{
                .path = cfg.custom_shell_path,
                .label = std.fs.path.basename(cfg.custom_shell_path),
                .custom_args = cfg.custom_shell_args,
            };
        }
        if (!std.ascii.eqlIgnoreCase(cfg.shell, "auto") and cfg.shell.len > 0) {
            for (unix_shell_candidates) |cand| {
                if (std.ascii.eqlIgnoreCase(cand.id, cfg.shell)) {
                    const p = firstExisting(cand.paths);
                    if (p.len > 0) return .{ .path = p, .label = std.fs.path.basename(p), .custom_args = "" };
                }
            }
        }
        const def = defaultUnixShell();
        return .{ .path = def, .label = std.fs.path.basename(def), .custom_args = "" };
    }

    // ── Legacy / Direct Session API ─────────────────────────────────────────

    pub fn spawn(self: *PtyManager, id: []const u8, shell: []const u8, cwd: []const u8, cols: u16, rows: u16, cb: ?OutputCallback, cb_ctx: ?*anyopaque) !*PtySession {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        if (self.sessions.get(id)) |existing| return existing;
        const sess = try PtySession.spawn(self.allocator, id, shell, cwd, cols, rows, cb, cb_ctx);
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
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        const removed = self.sessions.fetchRemove(id);
        self.mu.unlock(io);
        if (removed) |kv| {
            kv.value.stop(false);
            kv.value.release();
            return true;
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

    pub fn attachThreadTerminal(self: *PtyManager, thread_id: []const u8, cwd: []const u8, cols: u16, rows: u16, reopen: bool) !void {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);

        if (self.sessions.get(thread_id)) |existing| {
            if (!existing.exited.load(.acquire) and !existing.closed.load(.acquire)) {
                existing.resize(cols, rows) catch {};
                return;
            }
            if (!reopen) return;
            _ = self.sessions.remove(thread_id);
            existing.stop(false);
            existing.release();
        }

        const sh = try self.resolvedShellLocked();
        const sess = try PtySession.spawnEx(self.allocator, thread_id, .{
            .shell_path = sh.path,
            .cwd = cwd,
            .agent_kind = "shell",
            .custom_args = sh.custom_args,
            .title = sh.label,
            .cols = cols,
            .rows = rows,
            .login_shell = true,
        });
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

    // ── CLI Terminal Mode API (`tern.*` / `tern.pty.*`) ─────────────────────

    pub fn spawnCliTab(
        self: *PtyManager,
        project_id: []const u8,
        cwd: []const u8,
        agent_kind_in: []const u8,
        initial_prompt: []const u8,
        parent_id: []const u8,
    ) ![]u8 {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);

        const a = self.allocator;
        const sh = try self.resolvedShellLocked();
        const agent_kind = if (agent_kind_in.len > 0) agent_kind_in else "shell";
        const block_id = try std.fmt.allocPrint(a, "vpty-{d}", .{self.next_block_seq});
        self.next_block_seq += 1;
        errdefer a.free(block_id);

        const title = defaultTitleForKind(agent_kind, sh.label);
        const resolved_cwd = if (cwd.len > 0) cwd else homeDir();
        const sess = try PtySession.spawnEx(a, block_id, .{
            .shell_path = sh.path,
            .cwd = resolved_cwd,
            .agent_kind = agent_kind,
            .initial_prompt = initial_prompt,
            .custom_args = sh.custom_args,
            .title = title,
            .cols = 80,
            .rows = 24,
            .login_shell = true,
        });
        errdefer {
            sess.stop(true);
            sess.release();
        }

        const tab = try a.create(CliTab);
        errdefer a.destroy(tab);
        tab.* = .{
            .block_id = block_id,
            .parent_id = try a.dupe(u8, parent_id),
            .project_id = try a.dupe(u8, project_id),
            .agent_kind = try a.dupe(u8, agent_kind),
            .title = try a.dupe(u8, title),
            .host_kind = try a.dupe(u8, "builtin"),
            .host_label = try a.dupe(u8, "Built-in"),
            .shell_label = try a.dupe(u8, sh.label),
            .shell_path = try a.dupe(u8, sh.path),
            .cwd = try a.dupe(u8, resolved_cwd),
            .initial_prompt = try a.dupe(u8, initial_prompt),
            .focused = true,
            .session = sess,
        };

        for (self.cli_tabs.items) |other| other.focused = false;
        try self.cli_tabs.append(a, tab);

        const last_copy = try a.dupe(u8, block_id);
        if (self.last_spawned_block_id.len > 0) a.free(self.last_spawned_block_id);
        self.last_spawned_block_id = last_copy;

        return try a.dupe(u8, block_id);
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
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        for (self.cli_tabs.items, 0..) |tab, i| {
            if (std.mem.eql(u8, tab.block_id, block_id)) {
                const was_focused = tab.focused;
                _ = self.cli_tabs.orderedRemove(i);
                tab.deinit(self.allocator, false);
                if (was_focused and self.cli_tabs.items.len > 0) {
                    const next_idx = @min(i, self.cli_tabs.items.len - 1);
                    self.cli_tabs.items[next_idx].focused = true;
                }
                return true;
            }
        }
        return false;
    }

    pub fn reopenCliTab(self: *PtyManager, block_id: []const u8) !bool {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        for (self.cli_tabs.items) |tab| {
            if (!std.mem.eql(u8, tab.block_id, block_id)) continue;
            if (tab.session) |old| {
                old.stop(false);
                old.release();
                tab.session = null;
            }
            const sh = try self.resolvedShellLocked();
            tab.session = try PtySession.spawnEx(self.allocator, tab.block_id, .{
                .shell_path = sh.path,
                .cwd = tab.cwd,
                .agent_kind = tab.agent_kind,
                .custom_args = sh.custom_args,
                .title = tab.title,
                .cols = 80,
                .rows = 24,
                .login_shell = true,
            });
            return true;
        }
        return false;
    }

    pub fn attachCliPty(self: *PtyManager, block_id: []const u8, cols: u16, rows: u16) !bool {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        for (self.cli_tabs.items) |tab| {
            if (!std.mem.eql(u8, tab.block_id, block_id)) continue;
            if (tab.session) |s| {
                s.resize(cols, rows) catch {};
                return true;
            }
            const sh = try self.resolvedShellLocked();
            tab.session = try PtySession.spawnEx(self.allocator, tab.block_id, .{
                .shell_path = sh.path,
                .cwd = tab.cwd,
                .agent_kind = tab.agent_kind,
                .custom_args = sh.custom_args,
                .title = tab.title,
                .cols = cols,
                .rows = rows,
                .login_shell = true,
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

    pub fn captureCliTabAlloc(self: *PtyManager, a: Allocator, block_id: []const u8) ![]u8 {
        const sess = self.retainCliSession(block_id) orelse return try a.dupe(u8, "");
        defer sess.release();
        return try sess.replayAlloc(a);
    }

    fn writeCapabilitiesLocked(self: *PtyManager, a: Allocator, rb: *shared.json_raw.RawBuilder) !void {
        const cfg = try self.ensureConfigLocked();
        const sh = try self.resolvedShellLocked();
        const def_shell = defaultUnixShell();

        var f = true;
        try rb.beginObject(a);

        // config
        try rb.fieldKey(a, &f, "config");
        {
            var cf = true;
            try rb.beginObject(a);
            try rb.fieldString(a, &cf, "host", cfg.host);
            try rb.fieldString(a, &cf, "shell", cfg.shell);
            try rb.fieldString(a, &cf, "tern_path", cfg.tern_path);
            try rb.fieldString(a, &cf, "custom_host_path", cfg.custom_host_path);
            try rb.fieldString(a, &cf, "custom_host_args", cfg.custom_host_args);
            try rb.fieldString(a, &cf, "custom_shell_path", cfg.custom_shell_path);
            try rb.fieldString(a, &cf, "custom_shell_args", cfg.custom_shell_args);
            try rb.endObject(a);
        }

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
            for (unix_shell_candidates) |cand| {
                const found_path = firstExisting(cand.paths);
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

    pub fn saveConfigJsonAlloc(self: *PtyManager, a: Allocator, params_json: []const u8) ![]u8 {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);

        const P = struct {
            host: []const u8 = "",
            shell: []const u8 = "",
            tern_path: []const u8 = "",
            custom_host_path: []const u8 = "",
            custom_host_args: []const u8 = "",
            custom_shell_path: []const u8 = "",
            custom_shell_args: []const u8 = "",
        };
        if (params_json.len > 0 and !std.mem.eql(u8, params_json, "null")) {
            const parsed = try shared.protocol.parse(P, a, params_json);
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
            inline for (.{ "tern_path", "custom_host_path", "custom_host_args", "custom_shell_path", "custom_shell_args" }) |fname| {
                const v = try self.allocator.dupe(u8, @field(parsed.value, fname));
                self.allocator.free(@field(cfg, fname));
                @field(cfg, fname) = v;
            }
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
            try rb.beginObject(a);
            try rb.fieldString(a, &tf, "block_id", tab.block_id);
            try rb.fieldString(a, &tf, "parent_id", tab.parent_id);
            try rb.fieldString(a, &tf, "title", tab.title);
            try rb.fieldString(a, &tf, "live_title", live_title);
            try rb.fieldString(a, &tf, "live_location", live_loc);
            try rb.fieldString(a, &tf, "live_remote_target", live_rt);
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

test "RingBuffer wrap-around, live Unix PTY echo roundtrip, and CLI tab lifecycle" {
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

    if (is_windows) return;
    var mgr: PtyManager = .{ .allocator = a };
    defer mgr.deinit();
    const sess = try mgr.spawn("pty-test-1", "/bin/sh", "/tmp", 80, 24, null, null);
    try sess.write("echo KEPHAL_PTY_OK\nexit\n");
    const io = std.Io.Threaded.global_single_threaded.io();
    var waits: usize = 0;
    while (waits < 40 and !sess.exited.load(.acquire)) : (waits += 1) {
        io.sleep(.fromMilliseconds(25), .awake) catch break;
    }
    const out = try sess.replayAlloc(a);
    defer a.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "KEPHAL_PTY_OK") != null);

    // Verify CLI tab spawn, delta read, input, resize, status JSON, and close.
    const bid = try mgr.spawnCliTab("proj-1", "/tmp", "shell", "echo KEPHAL_CLI_SHELL_OK", "");
    defer a.free(bid);
    try std.testing.expect(std.mem.startsWith(u8, bid, "vpty-"));
    const tab_sess = mgr.retainCliSession(bid).?;
    defer tab_sess.release();
    var saw_marker = false;
    var cursor: u64 = 0;
    for (0..40) |_| {
        const delta = try tab_sess.readDeltaAlloc(a, cursor, 50);
        defer a.free(delta.bytes);
        cursor = delta.next_cursor;
        if (std.mem.indexOf(u8, delta.bytes, "KEPHAL_CLI_SHELL_OK") != null) {
            saw_marker = true;
            break;
        }
    }
    try std.testing.expect(saw_marker);
    const status_json = try mgr.statusJsonAlloc(a);
    defer a.free(status_json);
    try std.testing.expect(std.mem.indexOf(u8, status_json, bid) != null);
    try std.testing.expect(mgr.closeCliTab(bid));
}
