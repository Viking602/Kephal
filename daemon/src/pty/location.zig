//! Live PTY terminal title, CWD, foreground command, and SSH remote-location tracker.
//! Runs zero-allocation streaming byte scanning on PTY output (OSC 0/2/7, SSH commands,
//! remote prompts, SSH disconnects, nested hops) plus fast in-kernel OS foreground
//! process & CWD probing (macOS `tcgetpgrp` + `KERN_PROCARGS2` + `proc_pidinfo`,
//! Linux `/proc/<pid>/{cmdline,cwd}`).
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;

const max_ssh_depth = 8;

const SmallStr = struct {
    buf: [256]u8 = undefined,
    len: usize = 0,

    fn slice(self: *const SmallStr) []const u8 {
        return self.buf[0..self.len];
    }

    fn set(self: *SmallStr, src: []const u8) bool {
        const n = @min(src.len, self.buf.len);
        if (self.len == n and std.mem.eql(u8, self.buf[0..self.len], src[0..n])) return false;
        @memcpy(self.buf[0..n], src[0..n]);
        self.len = n;
        return true;
    }

    fn clear(self: *SmallStr) bool {
        if (self.len == 0) return false;
        self.len = 0;
        return true;
    }
};

const PathStr = struct {
    buf: [1024]u8 = undefined,
    len: usize = 0,

    fn slice(self: *const PathStr) []const u8 {
        return self.buf[0..self.len];
    }

    fn set(self: *PathStr, src: []const u8) bool {
        const n = @min(src.len, self.buf.len);
        if (self.len == n and std.mem.eql(u8, self.buf[0..self.len], src[0..n])) return false;
        @memcpy(self.buf[0..n], src[0..n]);
        self.len = n;
        return true;
    }
};

const SshHop = struct {
    target: SmallStr = .{},
    prompt_user: SmallStr = .{},
    prompt_host: SmallStr = .{},
    prompt_dir: SmallStr = .{},
    remote_cwd_host: SmallStr = .{},
    remote_cwd_path: PathStr = .{},
    osc_title: SmallStr = .{},
};

pub const MetaSnapshot = struct {
    title: []u8,
    cwd: []u8,
    location: []u8,
    remote_target: []u8,
    meta_rev: u64,

    pub fn deinit(self: MetaSnapshot, a: Allocator) void {
        a.free(self.title);
        a.free(self.cwd);
        a.free(self.location);
        a.free(self.remote_target);
    }
};

const ParseState = enum { ground, esc, csi, osc, osc_esc };

pub const LocationTracker = struct {
    base_title: SmallStr = .{},
    osc_title: SmallStr = .{},
    cwd: PathStr = .{},
    osc7_seen: bool = false,
    title_set_in_ssh: bool = false,
    title_set_in_fg: bool = false,

    ssh_stack: [max_ssh_depth]SshHop = @splat(.{}),
    ssh_depth: usize = 0,
    fg_ssh: SmallStr = .{},
    fg_cmd: SmallStr = .{},

    remote_user: SmallStr = .{},
    remote_host: SmallStr = .{},
    remote_dir: SmallStr = .{},
    remote_cwd_host: SmallStr = .{},
    remote_cwd_path: PathStr = .{},

    local_host_full: SmallStr = .{},
    local_host_short: SmallStr = .{},

    last_submit_ms: i64 = 0,
    last_probe_ms: i64 = 0,
    probe_requested: bool = false,
    meta_rev: u64 = 1,
    last_sig: u64 = 0,

    // Streaming ANSI/OSC + plain-text line scanner
    parse_state: ParseState = .ground,
    osc_buf: [2048]u8 = undefined,
    osc_len: usize = 0,
    csi_buf: [64]u8 = undefined,
    csi_len: usize = 0,
    line_buf: [512]u8 = undefined,
    line_len: usize = 0,
    alt_screen: bool = false,

    pub fn init(base_title: []const u8, initial_cwd: []const u8) LocationTracker {
        var t: LocationTracker = .{};
        _ = t.base_title.set(base_title);
        if (cleanLocalPath(initial_cwd)) |clean| _ = t.cwd.set(clean);
        t.initLocalHost();
        t.refreshSig();
        return t;
    }

    fn initLocalHost(self: *LocationTracker) void {
        if (builtin.os.tag == .macos or builtin.os.tag == .linux or builtin.os.tag == .freebsd) {
            var hbuf: [256]u8 = undefined;
            if (gethostname(&hbuf, hbuf.len) == 0) {
                const raw = std.mem.sliceTo(&hbuf, 0);
                var lower_buf: [256]u8 = undefined;
                const n = @min(raw.len, lower_buf.len);
                for (0..n) |i| lower_buf[i] = std.ascii.toLower(raw[i]);
                const trimmed = std.mem.trim(u8, lower_buf[0..n], " \t\r\n");
                _ = self.local_host_full.set(trimmed);
                if (std.mem.indexOfScalar(u8, trimmed, '.')) |dot| {
                    _ = self.local_host_short.set(trimmed[0..dot]);
                } else {
                    _ = self.local_host_short.set(trimmed);
                }
            }
        }
    }

    pub fn noteInput(self: *LocationTracker, bytes: []const u8) void {
        if (std.mem.indexOfAny(u8, bytes, "\r\n") != null) {
            self.last_submit_ms = nowMs();
            self.probe_requested = true;
        }
    }

    pub fn feedOutput(self: *LocationTracker, bytes: []const u8) void {
        for (bytes) |ch| {
            switch (self.parse_state) {
                .ground => {
                    if (ch == 0x1b) {
                        self.parse_state = .esc;
                    } else if (ch == '\r' or ch == '\n') {
                        if (self.line_len > 0) {
                            self.observeCompletedLine(self.line_buf[0..self.line_len]);
                            self.line_len = 0;
                        }
                    } else if (ch == 0x08) {
                        if (self.line_len > 0) self.line_len -= 1;
                    } else if (ch >= 0x20 and ch != 0x7f) {
                        if (!self.alt_screen and self.line_len < self.line_buf.len) {
                            self.line_buf[self.line_len] = ch;
                            self.line_len += 1;
                        }
                    }
                },
                .esc => {
                    if (ch == '[') {
                        self.csi_len = 0;
                        self.parse_state = .csi;
                    } else if (ch == ']') {
                        self.osc_len = 0;
                        self.parse_state = .osc;
                    } else if (ch == '(' or ch == ')' or ch == '*' or ch == '+') {
                        // charset designation (skip 1 more byte via simple fallback)
                        self.parse_state = .ground;
                    } else {
                        self.parse_state = .ground;
                    }
                },
                .csi => {
                    if (ch >= 0x40 and ch <= 0x7e) {
                        self.handleCsi(self.csi_buf[0..self.csi_len], ch);
                        self.parse_state = .ground;
                    } else if (ch == 0x1b) {
                        self.parse_state = .esc;
                    } else if (self.csi_len < self.csi_buf.len) {
                        self.csi_buf[self.csi_len] = ch;
                        self.csi_len += 1;
                    }
                },
                .osc => {
                    if (ch == 0x07) {
                        self.handleOsc(self.osc_buf[0..self.osc_len]);
                        self.osc_len = 0;
                        self.parse_state = .ground;
                    } else if (ch == 0x1b) {
                        self.parse_state = .osc_esc;
                    } else if (self.osc_len < self.osc_buf.len) {
                        self.osc_buf[self.osc_len] = ch;
                        self.osc_len += 1;
                    }
                },
                .osc_esc => {
                    if (ch == '\\') {
                        self.handleOsc(self.osc_buf[0..self.osc_len]);
                        self.osc_len = 0;
                        self.parse_state = .ground;
                    } else {
                        // Interrupted OSC; restart ESC handling
                        self.osc_len = 0;
                        self.parse_state = if (ch == '[') .csi else if (ch == ']') .osc else .ground;
                        self.csi_len = 0;
                    }
                },
            }
        }
        // Inspect the active cursor line for live remote prompts (e.g. "[maintain@shark-26-73 ~]$ ")
        if (!self.alt_screen and self.line_len > 3) {
            const line = self.line_buf[0..self.line_len];
            if (std.mem.indexOfScalar(u8, line, '@') != null) {
                if (parseShellPrompt(line)) |pr| {
                    self.applyObservedPrompt(pr.user, pr.host, pr.dir);
                }
            }
        }
        self.refreshSig();
    }

    fn handleCsi(self: *LocationTracker, params: []const u8, final: u8) void {
        if ((final == 'h' or final == 'l') and params.len >= 2 and params[0] == '?') {
            const rest = params[1..];
            if (std.mem.eql(u8, rest, "1049") or std.mem.eql(u8, rest, "47") or std.mem.eql(u8, rest, "1047")) {
                self.alt_screen = (final == 'h');
                self.line_len = 0;
            }
        } else if (final == 'K' or final == 'J') {
            if (params.len == 0 or std.mem.eql(u8, params, "2")) self.line_len = 0;
        }
    }

    fn handleOsc(self: *LocationTracker, payload: []const u8) void {
        const semi = std.mem.indexOfScalar(u8, payload, ';') orelse return;
        const code = payload[0..semi];
        const value = payload[semi + 1 ..];
        if (std.mem.eql(u8, code, "0") or std.mem.eql(u8, code, "2")) {
            self.handleOscTitle(value);
        } else if (std.mem.eql(u8, code, "7")) {
            self.handleOsc7(value);
        }
    }

    fn handleOscTitle(self: *LocationTracker, raw: []const u8) void {
        const value = std.mem.trim(u8, raw, " \t\r\n");
        _ = self.osc_title.set(value);
        if (self.inRemoteSession()) {
            self.title_set_in_ssh = true;
            if (self.ssh_depth > 0) _ = self.ssh_stack[self.ssh_depth - 1].osc_title.set(value);
            return;
        }
        if (self.fg_cmd.len > 0) {
            self.title_set_in_fg = true;
            self.title_set_in_ssh = false;
            return;
        }
        if (parseRemoteTitle(value)) |rt| {
            if (!self.isLocalHost(rt.host)) {
                self.title_set_in_ssh = true;
                _ = self.remote_user.set(rt.user);
                _ = self.remote_host.set(rt.host);
                _ = self.remote_dir.set(rt.dir);
                return;
            }
        }
        self.title_set_in_ssh = false;
        self.title_set_in_fg = false;
    }

    fn handleOsc7(self: *LocationTracker, raw: []const u8) void {
        var path_buf: [1024]u8 = undefined;
        const parsed = parseOsc7Uri(raw, &path_buf) orelse return;
        if (self.isLocalHost(parsed.host)) {
            _ = self.cwd.set(parsed.path);
            self.osc7_seen = true;
            if (self.ssh_depth == 0 or self.isActualLocalMachineHost(parsed.host)) {
                self.clearRemote();
            }
            return;
        }
        _ = self.remote_cwd_host.set(parsed.host);
        _ = self.remote_cwd_path.set(parsed.path);
        if (self.ssh_depth > 0) {
            const top = &self.ssh_stack[self.ssh_depth - 1];
            _ = top.remote_cwd_host.set(parsed.host);
            _ = top.remote_cwd_path.set(parsed.path);
        }
    }

    fn inRemoteSession(self: *const LocationTracker) bool {
        return self.ssh_depth > 0 or self.fg_ssh.len > 0 or self.remote_host.len > 0 or self.remote_cwd_host.len > 0;
    }

    fn clearRemote(self: *LocationTracker) void {
        self.ssh_depth = 0;
        _ = self.fg_ssh.clear();
        _ = self.remote_user.clear();
        _ = self.remote_host.clear();
        _ = self.remote_dir.clear();
        _ = self.remote_cwd_host.clear();
        self.remote_cwd_path.len = 0;
        if (self.title_set_in_ssh) {
            _ = self.osc_title.clear();
            self.title_set_in_ssh = false;
        }
    }

    fn pushSshHop(self: *LocationTracker, target_raw: []const u8) void {
        const target = std.mem.trim(u8, target_raw, " \t\r\n");
        if (target.len == 0) return;
        if (self.ssh_depth == 0 and self.remote_host.len > 0) {
            var base: SshHop = .{};
            base.target = self.fg_ssh;
            base.prompt_user = self.remote_user;
            base.prompt_host = self.remote_host;
            base.prompt_dir = self.remote_dir;
            base.remote_cwd_host = self.remote_cwd_host;
            base.remote_cwd_path = self.remote_cwd_path;
            if (self.title_set_in_ssh) base.osc_title = self.osc_title;
            self.ssh_stack[0] = base;
            self.ssh_depth = 1;
        } else if (self.ssh_depth > 0 and self.title_set_in_ssh and self.osc_title.len > 0) {
            self.ssh_stack[self.ssh_depth - 1].osc_title = self.osc_title;
        }
        if (self.ssh_depth >= max_ssh_depth) {
            for (0..max_ssh_depth - 1) |i| self.ssh_stack[i] = self.ssh_stack[i + 1];
            self.ssh_depth = max_ssh_depth - 1;
        }
        var hop: SshHop = .{};
        _ = hop.target.set(target);
        self.ssh_stack[self.ssh_depth] = hop;
        self.ssh_depth += 1;
        _ = self.remote_user.clear();
        _ = self.remote_host.clear();
        _ = self.remote_dir.clear();
        _ = self.remote_cwd_host.clear();
        self.remote_cwd_path.len = 0;
        // Clear any stale pre-SSH or parent-hop OSC title until the new remote hop sets its own.
        _ = self.osc_title.clear();
        self.title_set_in_ssh = true;
        self.title_set_in_fg = false;
        self.probe_requested = true;
    }

    fn popSshHop(self: *LocationTracker, closed_host: []const u8) void {
        self.probe_requested = true;
        if (self.ssh_depth == 0) {
            self.clearRemote();
            return;
        }
        const closed = std.mem.trim(u8, closed_host, " \t\r\n");
        var pop_idx = self.ssh_depth - 1;
        if (closed.len > 0) {
            var i = self.ssh_depth;
            while (i > 0) {
                i -= 1;
                if (hopMatchesClosedHost(&self.ssh_stack[i], closed)) {
                    pop_idx = i;
                    break;
                }
            }
        }
        self.ssh_depth = pop_idx;
        if (self.ssh_depth == 0) {
            self.clearRemote();
            return;
        }
        const parent = &self.ssh_stack[self.ssh_depth - 1];
        self.remote_user = parent.prompt_user;
        self.remote_host = parent.prompt_host;
        self.remote_dir = parent.prompt_dir;
        self.remote_cwd_host = parent.remote_cwd_host;
        self.remote_cwd_path = parent.remote_cwd_path;
        if (self.title_set_in_ssh) self.osc_title = parent.osc_title;
    }

    fn observeCompletedLine(self: *LocationTracker, raw_line: []const u8) void {
        if (self.alt_screen or raw_line.len < 3) return;
        const text = std.mem.trimEnd(u8, raw_line, " \t");
        if (text.len == 0) return;

        if (parseSshDisconnect(text)) |closed_host| {
            self.popSshHop(closed_host);
            return;
        }
        if (self.inRemoteSession()) {
            const tr = std.mem.trim(u8, text, " \t");
            if (std.mem.eql(u8, tr, "logout") or std.mem.eql(u8, tr, "登出")) {
                self.probe_requested = true;
            }
        }
        if (parseShellPrompt(text)) |pr| {
            self.applyObservedPrompt(pr.user, pr.host, pr.dir);
            if (pr.cmd.len > 0) {
                var target_buf: [256]u8 = undefined;
                if (parseSshCommand(pr.cmd, &target_buf)) |target| {
                    self.pushSshHop(target);
                } else if (self.inRemoteSession() and (std.mem.eql(u8, pr.cmd, "exit") or std.mem.eql(u8, pr.cmd, "logout") or std.mem.startsWith(u8, pr.cmd, "exit "))) {
                    self.probe_requested = true;
                }
            }
            return;
        }
        // Custom prompts (starship, oh-my-zsh, `> ssh 26.73`, `❯ ssh host`) when user recently submitted
        if (self.userSubmittedRecently()) {
            if (extractCommandAfterGenericPrompt(text)) |cmd| {
                var target_buf: [256]u8 = undefined;
                if (parseSshCommand(cmd, &target_buf)) |target| {
                    self.pushSshHop(target);
                }
            }
        }
    }

    fn userSubmittedRecently(self: *const LocationTracker) bool {
        if (self.last_submit_ms == 0) return false;
        const delta = nowMs() - self.last_submit_ms;
        return delta >= 0 and delta <= 5000;
    }

    fn applyObservedPrompt(self: *LocationTracker, user: []const u8, host: []const u8, dir: []const u8) void {
        if (self.isActualLocalMachineHost(host)) {
            self.clearRemote();
            return;
        }
        if (isGenericHostname(host)) {
            if (self.ssh_depth > 0) {
                const top = &self.ssh_stack[self.ssh_depth - 1];
                _ = top.prompt_user.set(user);
                _ = top.prompt_host.set(host);
                _ = top.prompt_dir.set(dir);
            }
            return;
        }
        if (self.isLocalHost(host)) {
            if (self.ssh_depth == 0) self.clearRemote();
            return;
        }
        _ = self.remote_user.set(user);
        _ = self.remote_host.set(host);
        _ = self.remote_dir.set(dir);
        if (self.ssh_depth > 0) {
            const top = &self.ssh_stack[self.ssh_depth - 1];
            _ = top.prompt_user.set(user);
            _ = top.prompt_host.set(host);
            _ = top.prompt_dir.set(dir);
        }
    }

    pub fn applyForegroundProbe(self: *LocationTracker, fg_ssh: []const u8, fg_cmd: []const u8, at_local_shell: bool, probed_cwd: []const u8) void {
        const ssh_trimmed = std.mem.trim(u8, fg_ssh, " \t\r\n");
        const cmd_trimmed = std.mem.trim(u8, fg_cmd, " \t\r\n");
        if (at_local_shell) {
            self.clearRemote();
            if (self.fg_cmd.clear() and self.title_set_in_fg) {
                _ = self.osc_title.clear();
                self.title_set_in_fg = false;
            }
            if (cleanLocalPath(probed_cwd)) |clean| {
                if (!self.osc7_seen or !std.mem.eql(u8, self.cwd.slice(), clean)) {
                    _ = self.cwd.set(clean);
                }
            }
        } else if (ssh_trimmed.len > 0) {
            const entering_ssh = !self.inRemoteSession();
            _ = self.fg_ssh.set(ssh_trimmed);
            _ = self.fg_cmd.clear();
            self.title_set_in_fg = false;
            if (entering_ssh) {
                _ = self.osc_title.clear();
                self.title_set_in_ssh = true;
            }
            if (self.ssh_depth == 0) {
                var hop: SshHop = .{};
                _ = hop.target.set(ssh_trimmed);
                hop.prompt_user = self.remote_user;
                hop.prompt_host = self.remote_host;
                hop.prompt_dir = self.remote_dir;
                hop.remote_cwd_host = self.remote_cwd_host;
                hop.remote_cwd_path = self.remote_cwd_path;
                self.ssh_stack[0] = hop;
                self.ssh_depth = 1;
            } else if (self.ssh_stack[0].target.len == 0) {
                _ = self.ssh_stack[0].target.set(ssh_trimmed);
            }
        } else {
            if (self.fg_cmd.set(cmd_trimmed)) {
                self.title_set_in_fg = false;
            }
        }
        self.refreshSig();
    }

    /// Fast OS-level foreground process & local CWD probe (~10µs on macOS/Linux, zero forks).
    pub fn probeOsForeground(self: *LocationTracker, master_fd: std.c.fd_t, shell_pid: i32, force: bool) void {
        if (builtin.os.tag != .macos and builtin.os.tag != .linux) return;
        if (master_fd < 0 or shell_pid <= 0) return;
        const now = nowMs();
        if (!force and !self.probe_requested and now - self.last_probe_ms < 250) return;
        self.last_probe_ms = now;
        self.probe_requested = false;

        const fg_pgid = queryForegroundPgid(master_fd);
        if (fg_pgid <= 0) return;
        if (fg_pgid == shell_pid) {
            var cwd_buf: [1024]u8 = undefined;
            const cwd = queryProcessCwd(shell_pid, &cwd_buf);
            self.applyForegroundProbe("", "", true, cwd);
            return;
        }
        var args_buf: [512]u8 = undefined;
        const cmdline = queryProcessCommandLine(fg_pgid, &args_buf);
        if (cmdline.len == 0) return;
        var ssh_buf: [256]u8 = undefined;
        if (parseSshCommand(cmdline, &ssh_buf)) |target| {
            self.applyForegroundProbe(target, "", false, "");
        } else {
            var clean_buf: [128]u8 = undefined;
            const clean = formatForegroundCommand(cmdline, &clean_buf);
            self.applyForegroundProbe("", clean, false, "");
        }
    }

    fn formatLiveLocation(self: *const LocationTracker, buf: []u8) []const u8 {
        if (self.ssh_depth > 0) {
            const top = &self.ssh_stack[self.ssh_depth - 1];
            if (top.prompt_host.len > 0 and !isGenericHostname(top.prompt_host.slice())) {
                return formatUserHostDir(buf, top.prompt_user.slice(), top.prompt_host.slice(), top.prompt_dir.slice());
            }
            if (top.remote_cwd_host.len > 0 and !isGenericHostname(top.remote_cwd_host.slice())) {
                return formatUserHostDir(buf, top.prompt_user.slice(), top.remote_cwd_host.slice(), compactRemoteDir(top.remote_cwd_path.slice()));
            }
            if (top.target.len > 0) {
                if (top.prompt_user.len > 0 and std.mem.indexOfScalar(u8, top.target.slice(), '@') == null) {
                    return std.fmt.bufPrint(buf, "{s}@{s}", .{ top.prompt_user.slice(), top.target.slice() }) catch top.target.slice();
                }
                return top.target.slice();
            }
        }
        if (self.remote_host.len > 0 and !isGenericHostname(self.remote_host.slice())) {
            return formatUserHostDir(buf, self.remote_user.slice(), self.remote_host.slice(), self.remote_dir.slice());
        }
        if (self.remote_cwd_host.len > 0 and !isGenericHostname(self.remote_cwd_host.slice())) {
            return formatUserHostDir(buf, "", self.remote_cwd_host.slice(), compactRemoteDir(self.remote_cwd_path.slice()));
        }
        if (self.fg_ssh.len > 0) return self.fg_ssh.slice();
        return "";
    }

    fn liveRemoteTarget(self: *const LocationTracker) []const u8 {
        if (self.ssh_depth > 0) {
            const t = std.mem.trim(u8, self.ssh_stack[self.ssh_depth - 1].target.slice(), " \t\r\n");
            if (t.len > 0) return t;
        }
        return std.mem.trim(u8, self.fg_ssh.slice(), " \t\r\n");
    }

    fn resolveDisplayTitle(self: *const LocationTracker, buf: []u8, loc: []const u8) []const u8 {
        const osc = formatMeaningfulOscTitle(self.osc_title.slice());
        if (self.inRemoteSession()) {
            if (self.title_set_in_ssh and osc.len > 0) return osc;
            if (loc.len > 0) {
                if (std.mem.indexOfScalar(u8, loc, '@') == null and std.mem.indexOfScalar(u8, loc, ':') == null) {
                    return std.fmt.bufPrint(buf, "ssh {s}", .{loc}) catch loc;
                }
                return loc;
            }
        }
        if (self.fg_cmd.len > 0) {
            if (self.title_set_in_fg and osc.len > 0) return osc;
            return self.fg_cmd.slice();
        }
        if (osc.len > 0) return osc;
        return self.base_title.slice();
    }

    fn refreshSig(self: *LocationTracker) void {
        var loc_buf: [320]u8 = undefined;
        const loc = self.formatLiveLocation(&loc_buf);
        var title_buf: [320]u8 = undefined;
        const title = self.resolveDisplayTitle(&title_buf, loc);
        const rt = self.liveRemoteTarget();
        var h = std.hash.Wyhash.init(0x4c4f4354);
        h.update(title);
        h.update("\x00");
        h.update(self.cwd.slice());
        h.update("\x00");
        h.update(loc);
        h.update("\x00");
        h.update(rt);
        const sig = h.final();
        if (sig != self.last_sig) {
            self.last_sig = sig;
            self.meta_rev += 1;
        }
    }

    pub fn snapshotAlloc(self: *const LocationTracker, a: Allocator) !MetaSnapshot {
        var loc_buf: [320]u8 = undefined;
        const loc = self.formatLiveLocation(&loc_buf);
        var title_buf: [320]u8 = undefined;
        const title = self.resolveDisplayTitle(&title_buf, loc);
        const rt = self.liveRemoteTarget();
        const title_dup = try a.dupe(u8, title);
        errdefer a.free(title_dup);
        const cwd_dup = try a.dupe(u8, self.cwd.slice());
        errdefer a.free(cwd_dup);
        const loc_dup = try a.dupe(u8, loc);
        errdefer a.free(loc_dup);
        const rt_dup = try a.dupe(u8, rt);
        return .{
            .title = title_dup,
            .cwd = cwd_dup,
            .location = loc_dup,
            .remote_target = rt_dup,
            .meta_rev = self.meta_rev,
        };
    }

    fn isLocalHost(self: *const LocationTracker, host: []const u8) bool {
        const h = std.mem.trim(u8, host, " \t\r\n");
        if (h.len == 0 or std.ascii.eqlIgnoreCase(h, "localhost") or std.ascii.eqlIgnoreCase(h, "localhost.localdomain") or std.mem.eql(u8, h, "127.0.0.1") or std.mem.eql(u8, h, "::1")) return true;
        if (self.local_host_full.len > 0 and std.ascii.eqlIgnoreCase(h, self.local_host_full.slice())) return true;
        if (self.local_host_short.len > 0 and std.ascii.eqlIgnoreCase(h, self.local_host_short.slice())) return true;
        if (std.mem.indexOfScalar(u8, h, '.')) |dot| {
            if (self.local_host_short.len > 0 and std.ascii.eqlIgnoreCase(h[0..dot], self.local_host_short.slice())) {
                if (std.ascii.endsWithIgnoreCase(h, ".local") or std.ascii.endsWithIgnoreCase(self.local_host_full.slice(), ".local")) return true;
            }
        }
        return false;
    }

    fn isActualLocalMachineHost(self: *const LocationTracker, host: []const u8) bool {
        if (isGenericHostname(host)) return false;
        return self.isLocalHost(host);
    }
};

// ── Parsing & formatting helpers ────────────────────────────────────────

pub fn formatMeaningfulOscTitle(raw: []const u8) []const u8 {
    const title = std.mem.trim(u8, raw, " \t\r\n");
    if (title.len == 0) return "";
    if (std.mem.eql(u8, title, "~") or std.mem.startsWith(u8, title, "~/") or std.mem.startsWith(u8, title, "~\\")) return "";
    if (title[0] == '/') return "";
    if (title.len >= 3 and std.ascii.isAlphabetic(title[0]) and title[1] == ':' and (title[2] == '\\' or title[2] == '/')) return "";
    return title;
}

fn isGenericHostname(host: []const u8) bool {
    const h = std.mem.trim(u8, host, " \t\r\n");
    return h.len == 0 or
        std.ascii.eqlIgnoreCase(h, "localhost") or
        std.ascii.eqlIgnoreCase(h, "localhost.localdomain") or
        std.mem.eql(u8, h, "127.0.0.1") or
        std.mem.eql(u8, h, "::1") or
        std.ascii.eqlIgnoreCase(h, "bogon");
}

fn formatUserHostDir(buf: []u8, user: []const u8, host: []const u8, dir: []const u8) []const u8 {
    const h = std.mem.trim(u8, host, " \t\r\n");
    if (h.len == 0) return "";
    const u = std.mem.trim(u8, user, " \t\r\n");
    const d = std.mem.trim(u8, dir, " \t\r\n");
    if (u.len > 0 and d.len > 0) return std.fmt.bufPrint(buf, "{s}@{s}:{s}", .{ u, h, d }) catch h;
    if (u.len > 0) return std.fmt.bufPrint(buf, "{s}@{s}", .{ u, h }) catch h;
    if (d.len > 0) return std.fmt.bufPrint(buf, "{s}:{s}", .{ h, d }) catch h;
    return h;
}

fn compactRemoteDir(p: []const u8) []const u8 {
    const s = std.mem.trim(u8, p, " \t\r\n");
    if (s.len == 0 or std.mem.eql(u8, s, "/") or std.mem.eql(u8, s, "~")) return s;
    const trimmed = std.mem.trimEnd(u8, s, "/");
    return if (trimmed.len == 0) "/" else trimmed;
}

fn cleanLocalPath(p: []const u8) ?[]const u8 {
    const s = std.mem.trim(u8, p, " \t\r\n");
    if (s.len == 0) return null;
    if (s.len == 1 and (s[0] == '/' or s[0] == '\\')) return s;
    if (s.len == 3 and std.ascii.isAlphabetic(s[0]) and s[1] == ':' and (s[2] == '/' or s[2] == '\\')) return s;
    const trimmed = std.mem.trimEnd(u8, s, "/\\");
    return if (trimmed.len == 0) null else trimmed;
}

fn hasControlChars(s: []const u8) bool {
    for (s) |ch| if (ch < 0x20 or ch == 0x7f) return true;
    return false;
}

fn validPromptUser(u: []const u8) bool {
    if (u.len == 0 or u.len > 32) return false;
    if (!std.ascii.isAlphabetic(u[0]) and u[0] != '_') return false;
    for (u) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-' and c != '.') return false;
    }
    return true;
}

fn validPromptHost(h: []const u8) bool {
    if (h.len == 0 or h.len > 128) return false;
    var has_alnum = false;
    for (h) |c| {
        if (std.ascii.isAlphanumeric(c)) {
            has_alnum = true;
        } else if (c != '-' and c != '.' and c != '_' and c != ':') {
            return false;
        }
    }
    return has_alnum;
}

const RemoteTitle = struct { user: []const u8, host: []const u8, dir: []const u8 };

fn parseRemoteTitle(raw: []const u8) ?RemoteTitle {
    const s = std.mem.trim(u8, raw, " \t\r\n");
    const at = std.mem.indexOfScalar(u8, s, '@') orelse return null;
    if (at == 0 or at > 32) return null;
    const user = s[0..at];
    if (!validPromptUser(user)) return null;
    const rest = s[at + 1 ..];
    const col = std.mem.indexOfScalar(u8, rest, ':') orelse return null;
    const host = std.mem.trim(u8, rest[0..col], " \t");
    if (!validPromptHost(host)) return null;
    const dir = std.mem.trim(u8, rest[col + 1 ..], " \t");
    if (dir.len == 0) return null;
    return .{ .user = user, .host = host, .dir = dir };
}

const Osc7Result = struct { host: []const u8, path: []const u8 };

fn parseOsc7Uri(raw: []const u8, path_buf: []u8) ?Osc7Result {
    const s = std.mem.trim(u8, raw, " \t\r\n");
    if (s.len < 8 or s.len > 2048 or !std.ascii.startsWithIgnoreCase(s, "file://")) return null;
    const rest = s[7..];
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return null;
    const host = std.mem.trim(u8, rest[0..slash], " \t");
    const escaped = rest[slash..];
    var out_len: usize = 0;
    var i: usize = 0;
    while (i < escaped.len and out_len < path_buf.len) {
        if (escaped[i] == '%' and i + 2 < escaped.len) {
            const hi = hexDigit(escaped[i + 1]) orelse return null;
            const lo = hexDigit(escaped[i + 2]) orelse return null;
            path_buf[out_len] = (hi << 4) | lo;
            out_len += 1;
            i += 3;
        } else {
            path_buf[out_len] = escaped[i];
            out_len += 1;
            i += 1;
        }
    }
    var decoded = path_buf[0..out_len];
    if (decoded.len == 0 or hasControlChars(host) or hasControlChars(decoded)) return null;
    if (decoded.len >= 3 and decoded[0] == '/' and std.ascii.isAlphabetic(decoded[1]) and decoded[2] == ':') {
        decoded = decoded[1..];
    }
    const clean = cleanLocalPath(decoded) orelse return null;
    return .{ .host = host, .path = clean };
}

fn hexDigit(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

const ShellPrompt = struct { user: []const u8, host: []const u8, dir: []const u8, cmd: []const u8 };

fn parseShellPrompt(line: []const u8) ?ShellPrompt {
    var s = std.mem.trimEnd(u8, line, " \t");
    if (s.len == 0 or std.mem.indexOf(u8, s, "://") != null) return null;
    if (s[0] == '(') {
        if (std.mem.indexOfScalar(u8, s, ')')) |end| {
            if (end > 1 and end < 40 and end + 1 < s.len and s[end + 1] == ' ' and std.mem.indexOfAny(u8, s[1..end], " \t@:/") == null) {
                s = std.mem.trimStart(u8, s[end + 2 ..], " ");
            }
        }
    }
    if (s.len == 0) return null;

    // 1. Bracketed prompt: [user@host dir]$ or [user@host:dir]#
    if (s[0] == '[') {
        const close = std.mem.indexOfScalar(u8, s, ']') orelse return null;
        if (close <= 3 or close + 1 >= s.len) return null;
        const sigil = s[close + 1];
        if (sigil != '$' and sigil != '#' and sigil != '%') return null;
        const rest = s[close + 2 ..];
        if (rest.len > 0 and rest[0] != ' ') return null;
        const inside = std.mem.trim(u8, s[1..close], " \t");
        const at = std.mem.indexOfScalar(u8, inside, '@') orelse return null;
        if (at == 0) return null;
        const user = inside[0..at];
        if (!validPromptUser(user)) return null;
        const after = inside[at + 1 ..];
        var host: []const u8 = after;
        var dir: []const u8 = "";
        if (std.mem.indexOfScalar(u8, after, ' ')) |sp| {
            host = after[0..sp];
            dir = std.mem.trim(u8, after[sp + 1 ..], " \t");
        } else if (std.mem.indexOfScalar(u8, after, ':')) |col| {
            host = after[0..col];
            dir = std.mem.trim(u8, after[col + 1 ..], " \t");
        }
        if (!validPromptHost(host) or hasControlChars(dir)) return null;
        return .{ .user = user, .host = host, .dir = dir, .cmd = std.mem.trim(u8, rest, " \t") };
    }

    // 2. Unbracketed user@host:dir$ [cmd] or user@host dir % [cmd]
    const at = std.mem.indexOfScalar(u8, s, '@') orelse return null;
    if (at == 0 or at > 32) return null;
    const user = s[0..at];
    if (!validPromptUser(user)) return null;
    const after = s[at + 1 ..];
    const col_opt = std.mem.indexOfScalar(u8, after, ':');
    const sp_opt = std.mem.indexOfScalar(u8, after, ' ');
    if (col_opt) |col| {
        if (col > 0 and (sp_opt == null or col < sp_opt.?)) {
            const host = after[0..col];
            if (!validPromptHost(host)) return null;
            const rest = after[col + 1 ..];
            const sig = findPromptSigil(rest) orelse return null;
            const dir = std.mem.trim(u8, rest[0..sig.idx], " \t");
            if (dir.len == 0 or std.mem.indexOfScalar(u8, dir, ' ') != null or isAllDigits(dir) or hasControlChars(dir)) return null;
            return .{ .user = user, .host = host, .dir = dir, .cmd = std.mem.trim(u8, rest[sig.idx + sig.len ..], " \t") };
        }
    }
    if (sp_opt) |sp| {
        if (sp > 0) {
            const host = after[0..sp];
            if (!validPromptHost(host)) return null;
            const rest = std.mem.trimStart(u8, after[sp + 1 ..], " ");
            const sp2 = std.mem.indexOfScalar(u8, rest, ' ') orelse return null;
            if (sp2 == 0) return null;
            const dir = rest[0..sp2];
            if (std.mem.indexOfAny(u8, dir, "@:") != null or hasControlChars(dir)) return null;
            const tail = std.mem.trimStart(u8, rest[sp2 + 1 ..], " ");
            const sig_len = leadingPromptSigilLen(tail);
            if (sig_len == 0) return null;
            const after_sig = tail[sig_len..];
            if (after_sig.len > 0 and after_sig[0] != ' ') return null;
            return .{ .user = user, .host = host, .dir = dir, .cmd = std.mem.trim(u8, after_sig, " \t") };
        }
    }
    return null;
}

fn findPromptSigil(s: []const u8) ?struct { idx: usize, len: usize } {
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '$' or s[i] == '#' or s[i] == '%') {
            if (i + 1 == s.len or s[i + 1] == ' ') return .{ .idx = i, .len = 1 };
            i += 1;
        } else if (i + 3 <= s.len and std.mem.eql(u8, s[i .. i + 3], "❯")) {
            if (i + 3 == s.len or s[i + 3] == ' ') return .{ .idx = i, .len = 3 };
            i += 3;
        } else {
            i += 1;
        }
    }
    return null;
}

fn leadingPromptSigilLen(s: []const u8) usize {
    if (s.len == 0) return 0;
    if (s[0] == '%' or s[0] == '$' or s[0] == '#') return 1;
    if (s.len >= 3 and std.mem.eql(u8, s[0..3], "❯")) return 3;
    return 0;
}

fn isAllDigits(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

fn extractCommandAfterGenericPrompt(line: []const u8) ?[]const u8 {
    const s = std.mem.trim(u8, line, " \t\r\n");
    if (s.len == 0) return null;
    for ([_][]const u8{ "ssh ", "sftp ", "mosh ", "telnet ", "autossh ", "sshpass " }) |pfx| {
        if (std.mem.startsWith(u8, s, pfx)) return s;
    }
    for ([_][]const u8{ "> ", "$ ", "# ", "% ", "❯ ", "✗ ", "✔ ", "➜ " }) |sep| {
        if (std.mem.lastIndexOf(u8, s, sep)) |idx| {
            const cmd = std.mem.trim(u8, s[idx + sep.len ..], " \t");
            if (cmd.len > 0) return cmd;
        }
    }
    return null;
}

fn parseSshDisconnect(line: []const u8) ?[]const u8 {
    const s = std.mem.trim(u8, line, " \t\r\n");
    for ([_][]const u8{ "Connection to ", "Shared connection to " }) |pfx| {
        if (std.mem.startsWith(u8, s, pfx)) {
            const rest = s[pfx.len..];
            var it = std.mem.tokenizeAny(u8, rest, " \t");
            const host = it.next() orelse return null;
            const w1 = it.next() orelse return null;
            if (std.mem.startsWith(u8, w1, "closed")) return std.mem.trim(u8, host, "[]");
            if (std.mem.eql(u8, w1, "port")) {
                _ = it.next() orelse return null;
                const w3 = it.next() orelse return null;
                if (std.mem.startsWith(u8, w3, "closed")) return std.mem.trim(u8, host, "[]");
            }
        }
    }
    const conn_err = "ssh: connect to host ";
    if (std.mem.startsWith(u8, s, conn_err)) {
        var it = std.mem.tokenizeAny(u8, s[conn_err.len..], " \t");
        if (it.next()) |h| return std.mem.trim(u8, h, "[]");
    }
    const dns_err = "ssh: Could not resolve hostname ";
    if (std.mem.startsWith(u8, s, dns_err)) {
        const rest = s[dns_err.len..];
        const end = std.mem.indexOfScalar(u8, rest, ':') orelse rest.len;
        const h = std.mem.trim(u8, rest[0..end], " \t");
        if (h.len > 0) return h;
    }
    return null;
}

fn hopMatchesClosedHost(h: *const SshHop, closed: []const u8) bool {
    if (closed.len == 0) return false;
    const th = stripUserFromTarget(h.target.slice());
    if (th.len > 0) {
        if (std.ascii.eqlIgnoreCase(th, closed)) return true;
        if (th.len > closed.len and std.ascii.startsWithIgnoreCase(th, closed) and th[closed.len] == ':') return true;
    }
    if (h.prompt_host.len > 0 and std.ascii.eqlIgnoreCase(h.prompt_host.slice(), closed)) return true;
    return false;
}

fn stripUserFromTarget(target: []const u8) []const u8 {
    if (std.mem.lastIndexOfScalar(u8, target, '@')) |at| {
        if (at + 1 < target.len) return target[at + 1 ..];
    }
    return target;
}

fn parseSshCommand(cmdline: []const u8, out_buf: []u8) ?[]const u8 {
    var tokens: [32][]const u8 = undefined;
    var n: usize = 0;
    var it = std.mem.tokenizeAny(u8, cmdline, " \t");
    while (it.next()) |tok| {
        if (n >= tokens.len) break;
        tokens[n] = tok;
        n += 1;
    }
    if (n < 2) return null;
    // If chained with && / ; / ||, inspect the final segment
    var start: usize = 0;
    for (0..n) |i| {
        if (std.mem.eql(u8, tokens[i], "&&") or std.mem.eql(u8, tokens[i], ";") or std.mem.eql(u8, tokens[i], "||")) {
            start = i + 1;
        }
    }
    var i = start;
    while (i < n) {
        const tok = tokens[i];
        if (std.mem.indexOfScalar(u8, tok, '=')) |eq| {
            if (eq > 0) {
                i += 1;
                continue;
            }
        }
        const base = std.fs.path.basename(tok);
        if (std.ascii.eqlIgnoreCase(base, "exec") or std.ascii.eqlIgnoreCase(base, "command") or std.ascii.eqlIgnoreCase(base, "env")) {
            i += 1;
            continue;
        }
        if (std.ascii.eqlIgnoreCase(base, "sudo") or std.ascii.eqlIgnoreCase(base, "sshpass")) {
            i += 1;
            while (i < n and std.mem.startsWith(u8, tokens[i], "-")) {
                const fl = tokens[i];
                if (fl.len == 2 and (fl[1] == 'p' or fl[1] == 'f' or fl[1] == 'd' or fl[1] == 'P' or fl[1] == 'u' or fl[1] == 'g' or fl[1] == 'h') and i + 1 < n) {
                    i += 2;
                } else {
                    i += 1;
                }
            }
            continue;
        }
        break;
    }
    if (i >= n) return null;
    const cmd = std.fs.path.basename(tokens[i]);
    if (!std.ascii.eqlIgnoreCase(cmd, "ssh") and !std.ascii.eqlIgnoreCase(cmd, "autossh") and !std.ascii.eqlIgnoreCase(cmd, "sftp") and !std.ascii.eqlIgnoreCase(cmd, "mosh") and !std.ascii.eqlIgnoreCase(cmd, "telnet")) {
        return null;
    }
    // Extract destination + optional -l user (skipping flags that take a parameter)
    var login_user: []const u8 = "";
    var dest: []const u8 = "";
    var j = i + 1;
    while (j < n) : (j += 1) {
        const arg = tokens[j];
        if (std.mem.eql(u8, arg, "--")) {
            if (j + 1 < n) dest = tokens[j + 1];
            break;
        }
        if (std.mem.startsWith(u8, arg, "-") and arg.len >= 2) {
            if (std.mem.eql(u8, arg, "-l") and j + 1 < n) {
                login_user = tokens[j + 1];
                j += 1;
                continue;
            }
            // OpenSSH flags taking an argument
            const opt = arg[1];
            const takes_arg = std.mem.indexOfScalar(u8, "BbcDEeFIiJLlmOopQRSWw", opt) != null;
            if (takes_arg and arg.len == 2 and j + 1 < n) j += 1;
            continue;
        }
        dest = arg;
        break;
    }
    if (dest.len == 0) return null;
    // Strip ssh:// prefix if present
    if (std.ascii.startsWithIgnoreCase(dest, "ssh://")) dest = dest[6..];
    if (std.mem.indexOfScalar(u8, dest, '/')) |sl| dest = dest[0..sl];
    dest = std.mem.trim(u8, dest, "\"'");
    if (dest.len == 0) return null;
    if (login_user.len > 0 and std.mem.indexOfScalar(u8, dest, '@') == null) {
        return std.fmt.bufPrint(out_buf, "{s}@{s}", .{ login_user, dest }) catch dest;
    }
    const copy_len = @min(dest.len, out_buf.len);
    @memcpy(out_buf[0..copy_len], dest[0..copy_len]);
    return out_buf[0..copy_len];
}

fn formatForegroundCommand(cmdline: []const u8, out_buf: []u8) []const u8 {
    var it = std.mem.tokenizeAny(u8, cmdline, " \t");
    const first = it.next() orelse return "";
    const base = std.fs.path.basename(first);
    if (base.len == 0) return "";
    // Skip login-shell dash prefix
    const clean_base = if (base[0] == '-' and base.len > 1) base[1..] else base;
    if (it.next()) |arg1| {
        if (arg1.len > 0 and arg1.len <= 48 and arg1[0] != '-') {
            const arg_short = if (std.mem.indexOfScalar(u8, arg1, '/') != null) std.fs.path.basename(arg1) else arg1;
            if (arg_short.len > 0) {
                return std.fmt.bufPrint(out_buf, "{s} {s}", .{ clean_base, arg_short }) catch clean_base;
            }
        }
    }
    const n = @min(clean_base.len, out_buf.len);
    @memcpy(out_buf[0..n], clean_base[0..n]);
    return out_buf[0..n];
}

fn nowMs() i64 {
    var tv: std.c.timeval = undefined;
    if (builtin.os.tag == .macos or builtin.os.tag == .linux or builtin.os.tag == .freebsd) {
        _ = gettimeofday(&tv, null);
        return @as(i64, tv.sec) * 1000 + @divTrunc(@as(i64, tv.usec), 1000);
    }
    return 0;
}

extern "c" fn gethostname(name: [*]u8, namelen: usize) c_int;
extern "c" fn gettimeofday(tv: *std.c.timeval, tz: ?*anyopaque) c_int;
extern "c" fn tcgetpgrp(fd: std.c.fd_t) std.c.pid_t;

fn queryForegroundPgid(master_fd: std.c.fd_t) i32 {
    if (builtin.os.tag == .macos or builtin.os.tag == .linux or builtin.os.tag == .freebsd) {
        const pg = tcgetpgrp(master_fd);
        return if (pg > 0) @intCast(pg) else 0;
    }
    return 0;
}

// macOS in-kernel syscalls (zero forks, <10µs)
extern "c" fn proc_pidinfo(pid: c_int, flavor: c_int, arg: u64, buffer: *anyopaque, buffersize: c_int) c_int;
extern "c" fn sysctl(name: [*]c_int, namelen: c_uint, oldp: ?*anyopaque, oldlenp: *usize, newp: ?*const anyopaque, newlen: usize) c_int;

fn queryProcessCwd(pid: i32, out_buf: []u8) []const u8 {
    if (builtin.os.tag == .macos) {
        // Verified against macOS SDK: sizeof(proc_vnodepathinfo)=2352, offset(pvi_cdir.vip_path)=152, len=1024, flavor=9
        var vpi: [2352]u8 align(8) = undefined;
        const rc = proc_pidinfo(@intCast(pid), 9, 0, &vpi, @intCast(vpi.len));
        if (rc <= 152) return "";
        const raw = std.mem.sliceTo(vpi[152 .. 152 + 1024], 0);
        const n = @min(raw.len, out_buf.len);
        @memcpy(out_buf[0..n], raw[0..n]);
        return out_buf[0..n];
    } else if (builtin.os.tag == .linux) {
        var path_z: [64]u8 = undefined;
        const p = std.fmt.bufPrintZ(&path_z, "/proc/{d}/cwd", .{pid}) catch return "";
        const n = std.c.readlink(p.ptr, out_buf.ptr, out_buf.len);
        return if (n > 0) out_buf[0..@intCast(n)] else "";
    }
    return "";
}

fn queryProcessCommandLine(pid: i32, out_buf: []u8) []const u8 {
    if (builtin.os.tag == .macos) {
        var mib = [3]c_int{ 1, 49, @intCast(pid) }; // CTL_KERN=1, KERN_PROCARGS2=49
        var raw: [4096]u8 = undefined;
        var len: usize = raw.len;
        if (sysctl(&mib, 3, &raw, &len, null, 0) != 0 or len < 5) return "";
        const argc = std.mem.readInt(i32, raw[0..4], .little);
        if (argc <= 0 or argc > 64) return "";
        var pos: usize = 4;
        // Skip exec_path\0
        while (pos < len and raw[pos] != 0) : (pos += 1) {}
        // Skip padding \0 bytes
        while (pos < len and raw[pos] == 0) : (pos += 1) {}
        var out_len: usize = 0;
        var arg_i: i32 = 0;
        while (arg_i < argc and pos < len) : (arg_i += 1) {
            const start = pos;
            while (pos < len and raw[pos] != 0) : (pos += 1) {}
            const arg = raw[start..pos];
            pos += 1;
            if (arg.len == 0) continue;
            if (out_len > 0 and out_len < out_buf.len) {
                out_buf[out_len] = ' ';
                out_len += 1;
            }
            const copy_n = @min(arg.len, out_buf.len - out_len);
            @memcpy(out_buf[out_len .. out_len + copy_n], arg[0..copy_n]);
            out_len += copy_n;
            if (out_len >= out_buf.len) break;
        }
        return out_buf[0..out_len];
    } else if (builtin.os.tag == .linux) {
        var path_z: [64]u8 = undefined;
        const p = std.fmt.bufPrintZ(&path_z, "/proc/{d}/cmdline", .{pid}) catch return "";
        const fd = std.c.open(p.ptr, .{ .ACCMODE = .RDONLY }, @as(std.c.mode_t, 0));
        if (fd < 0) return "";
        defer _ = std.c.close(fd);
        const n = std.c.read(fd, out_buf.ptr, out_buf.len);
        if (n <= 0) return "";
        const slice = out_buf[0..@intCast(n)];
        for (slice) |*b| if (b.* == 0) {
            b.* = ' ';
        };
        return std.mem.trim(u8, slice, " \t\r\n");
    }
    return "";
}

test "LocationTracker tracks OSC 0/2, OSC 7, SSH hops, remote prompts, and clean local exit" {
    const a = std.testing.allocator;
    var loc = LocationTracker.init("zsh", "/Users/viking/Projects/test");

    // 1. Initial state
    {
        const s = try loc.snapshotAlloc(a);
        defer s.deinit(a);
        try std.testing.expectEqualStrings("zsh", s.title);
        try std.testing.expectEqualStrings("/Users/viking/Projects/test", s.cwd);
    }

    // 2. OSC 7 updates local CWD; bare path OSC 2 does not clobber title
    loc.feedOutput("\x1b]7;file://localhost/Users/viking/Projects/my%20app\x07\x1b]2;~/Projects/my app\x07");
    {
        const s = try loc.snapshotAlloc(a);
        defer s.deinit(a);
        try std.testing.expectEqualStrings("zsh", s.title);
        try std.testing.expectEqualStrings("/Users/viking/Projects/my app", s.cwd);
    }

    // 3. Running `ssh 26.73` from a starship prompt immediately updates title!
    loc.noteInput("ssh 26.73\r");
    loc.feedOutput("\x1b[32m> \x1b[0mssh 26.73\r\n** WARNING: connecting...\r\n");
    {
        const s = try loc.snapshotAlloc(a);
        defer s.deinit(a);
        try std.testing.expectEqualStrings("ssh 26.73", s.title);
        try std.testing.expectEqualStrings("26.73", s.remote_target);
    }

    // 4. Remote bastion prompt updates title & location to maintain@shark-26-73:~
    loc.feedOutput("[maintain@shark-26-73 ~]$ ");
    {
        const s = try loc.snapshotAlloc(a);
        defer s.deinit(a);
        try std.testing.expectEqualStrings("maintain@shark-26-73:~", s.title);
        try std.testing.expectEqualStrings("maintain@shark-26-73:~", s.location);
    }

    // 5. Nested SSH hop updates to 172.28.25.249 and then nested prompt
    loc.feedOutput("ssh 172.28.25.249\r\n");
    {
        const s = try loc.snapshotAlloc(a);
        defer s.deinit(a);
        try std.testing.expectEqualStrings("ssh 172.28.25.249", s.title);
    }
    loc.feedOutput("[maintain@ywzx-harbor-25-109 ~]$ ");
    {
        const s = try loc.snapshotAlloc(a);
        defer s.deinit(a);
        try std.testing.expectEqualStrings("maintain@ywzx-harbor-25-109:~", s.title);
    }

    // 6. Nested SSH disconnect restores bastion host
    loc.feedOutput("exit\r\nConnection to 172.28.25.249 closed.\r\n[maintain@shark-26-73 ~]$ ");
    {
        const s = try loc.snapshotAlloc(a);
        defer s.deinit(a);
        try std.testing.expectEqualStrings("maintain@shark-26-73:~", s.title);
    }

    // 7. Exit back to local shell -> cleanly restores zsh & probed local CWD
    loc.feedOutput("exit\r\nConnection to 26.73 closed.\r\n");
    loc.applyForegroundProbe("", "", true, "/Users/viking/Projects/test");
    {
        const s = try loc.snapshotAlloc(a);
        defer s.deinit(a);
        try std.testing.expectEqualStrings("zsh", s.title);
        try std.testing.expectEqualStrings("/Users/viking/Projects/test", s.cwd);
        try std.testing.expectEqualStrings("", s.location);
    }

    // 8. Non-SSH foreground command (e.g. vim main.go) shows command then reverts on exit
    loc.applyForegroundProbe("", "vim main.go", false, "");
    {
        const s = try loc.snapshotAlloc(a);
        defer s.deinit(a);
        try std.testing.expectEqualStrings("vim main.go", s.title);
    }
    loc.applyForegroundProbe("", "", true, "/Users/viking/Projects/test");
    {
        const s = try loc.snapshotAlloc(a);
        defer s.deinit(a);
        try std.testing.expectEqualStrings("zsh", s.title);
    }
}
