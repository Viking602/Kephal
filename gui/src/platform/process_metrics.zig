//! On-demand runtime process & resource metrics (CPU%, Memory, GPU%, GPU VRAM)
//! for the current Kephal process tree (GUI, Daemon, Agent runtimes, Browser/CEF, MCP, Terminals).
//! Purely in-memory: samples only when explicitly called by the Runtime Monitor popover.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;

pub const Role = enum {
    gui,
    daemon,
    launcher,
    browser,
    agent,
    mcp,
    shell,
    child,
};

pub const ProcessInfo = struct {
    pid: u32,
    ppid: u32,
    role: Role,
    name: []u8,
    label: []u8,
    cmdline: []u8,
    memory_bytes: u64,
    cpu_time_ns: u64,
    gpu_time_ns: u64,
    gpu_mem_bytes: u64 = 0,
    has_gpu: bool = false,
    cpu_percent: f32 = 0,
    gpu_percent: f32 = 0,

    pub fn deinit(self: *ProcessInfo, a: Allocator) void {
        if (self.name.len > 0) a.free(self.name);
        if (self.label.len > 0) a.free(self.label);
        if (self.cmdline.len > 0) a.free(self.cmdline);
    }
};

pub const Snapshot = struct {
    sample_ns: i128 = 0,
    has_rate_delta: bool = false,
    total_cpu_percent: f32 = 0,
    total_memory_bytes: u64 = 0,
    total_gpu_percent: f32 = 0,
    has_proc_gpu: bool = false,
    self_gpu_mem_bytes: u64 = 0,
    device_gpu_name: []u8 = &.{},
    device_gpu_percent: ?f32 = null,
    device_gpu_mem_bytes: u64 = 0,
    processes: []ProcessInfo = &.{},

    pub fn deinit(self: *Snapshot, a: Allocator) void {
        for (self.processes) |*p| p.deinit(a);
        if (self.processes.len > 0) a.free(self.processes);
        if (self.device_gpu_name.len > 0) a.free(self.device_gpu_name);
        self.* = .{};
    }
};

fn logicalCpuCount() usize {
    const n = std.Thread.getCpuCount() catch 1;
    return @max(@as(usize, 1), n);
}

fn normalizeCpuPercent(dcpu_ns: u64, dt_ns: i128, cpu_count: usize) f64 {
    if (dt_ns <= 0) return 0;
    const cores: f64 = @floatFromInt(@max(@as(usize, 1), cpu_count));
    const denom: f64 = @as(f64, @floatFromInt(dt_ns)) * cores;
    return std.math.clamp(100.0 * @as(f64, @floatFromInt(dcpu_ns)) / denom, 0.0, 100.0);
}

pub const Sampler = struct {
    prev_sample_ns: i128 = 0,
    prev_procs: std.AutoHashMapUnmanaged(u32, PrevCounters) = .empty,

    const PrevCounters = struct {
        cpu_ns: u64,
        gpu_ns: u64,
    };

    pub fn deinit(self: *Sampler, a: Allocator) void {
        self.prev_procs.deinit(a);
    }

    pub fn reset(self: *Sampler) void {
        self.prev_sample_ns = 0;
        self.prev_procs.clearRetainingCapacity();
    }

    pub fn sample(self: *Sampler, a: Allocator, daemon_pid: ?u32) !Snapshot {
        const now_ns: i128 = std.Io.Clock.awake.now(std.Io.Threaded.global_single_threaded.io()).nanoseconds;
        var snap = try collectRaw(a, currentPid(), daemon_pid);
        errdefer snap.deinit(a);
        snap.sample_ns = now_ns;

        const dt_ns: i128 = if (self.prev_sample_ns > 0 and now_ns > self.prev_sample_ns)
            now_ns - self.prev_sample_ns
        else
            0;
        const can_delta = dt_ns >= 50 * std.time.ns_per_ms;
        snap.has_rate_delta = can_delta;

        var total_cpu: f64 = 0;
        var total_mem: u64 = 0;
        var total_gpu: f64 = 0;
        var any_proc_gpu = false;
        const cpu_count = logicalCpuCount();

        for (snap.processes) |*proc| {
            total_mem +|= proc.memory_bytes;
            if (proc.has_gpu) any_proc_gpu = true;
            if (can_delta) {
                if (self.prev_procs.get(proc.pid)) |prev| {
                    const dt_f: f64 = @floatFromInt(dt_ns);
                    if (proc.cpu_time_ns >= prev.cpu_ns) {
                        const pct = normalizeCpuPercent(proc.cpu_time_ns - prev.cpu_ns, dt_ns, cpu_count);
                        proc.cpu_percent = @floatCast(pct);
                        total_cpu += pct;
                    }
                    if (proc.has_gpu and proc.gpu_time_ns >= prev.gpu_ns) {
                        const dgpu: f64 = @floatFromInt(proc.gpu_time_ns - prev.gpu_ns);
                        const gpct = std.math.clamp(100.0 * dgpu / dt_f, 0.0, 100.0);
                        proc.gpu_percent = @floatCast(gpct);
                        total_gpu += gpct;
                    }
                }
            }
        }

        snap.total_cpu_percent = @floatCast(std.math.clamp(total_cpu, 0.0, 100.0));
        snap.total_memory_bytes = total_mem;
        snap.total_gpu_percent = @floatCast(std.math.clamp(total_gpu, 0.0, 100.0));
        snap.has_proc_gpu = any_proc_gpu;

        std.mem.sort(ProcessInfo, snap.processes, {}, processLessThan);

        // Save latest counters in memory only (no persistence).
        self.prev_procs.clearRetainingCapacity();
        try self.prev_procs.ensureTotalCapacity(a, @intCast(snap.processes.len));
        for (snap.processes) |proc| {
            self.prev_procs.putAssumeCapacity(proc.pid, .{
                .cpu_ns = proc.cpu_time_ns,
                .gpu_ns = proc.gpu_time_ns,
            });
        }
        self.prev_sample_ns = now_ns;
        return snap;
    }
};

fn roleRank(role: Role) u8 {
    return switch (role) {
        .gui => 0,
        .daemon => 1,
        .browser => 2,
        .agent => 3,
        .mcp => 4,
        .shell => 5,
        .child => 6,
        .launcher => 7,
    };
}

fn processLessThan(_: void, lhs: ProcessInfo, rhs: ProcessInfo) bool {
    const lr = roleRank(lhs.role);
    const rr = roleRank(rhs.role);
    if (lr != rr) return lr < rr;
    if (lhs.memory_bytes != rhs.memory_bytes) return lhs.memory_bytes > rhs.memory_bytes;
    return lhs.pid < rhs.pid;
}

pub fn currentPid() u32 {
    if (builtin.os.tag == .windows) {
        return GetCurrentProcessId();
    } else if (builtin.os.tag == .macos or builtin.os.tag == .linux) {
        const p = std.c.getpid();
        return if (p > 0) @intCast(p) else 0;
    }
    return 0;
}

pub const Classification = struct {
    role: Role,
    label: []const u8,
};

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i..][0..needle.len], needle)) return true;
    }
    return false;
}

fn hasWord(haystack: []const u8, word: []const u8) bool {
    if (word.len == 0 or word.len > haystack.len) return false;
    var i: usize = 0;
    while (i + word.len <= haystack.len) : (i += 1) {
        if (!std.ascii.eqlIgnoreCase(haystack[i..][0..word.len], word)) continue;
        const left_ok = i == 0 or haystack[i - 1] == ' ' or haystack[i - 1] == '/' or haystack[i - 1] == '\\';
        const right_pos = i + word.len;
        const right_ok = right_pos == haystack.len or haystack[right_pos] == ' ' or haystack[right_pos] == '.' or haystack[right_pos] == '\t';
        if (left_ok and right_ok) return true;
    }
    return false;
}

pub fn classifyProcess(pid: u32, gui_pid: u32, daemon_pid: ?u32, comm: []const u8, cmdline: []const u8) Classification {
    if (pid == gui_pid and gui_pid != 0) return .{ .role = .gui, .label = "Kephal GUI" };
    if (daemon_pid) |dpid| {
        if (pid == dpid and dpid != 0) return .{ .role = .daemon, .label = "Kephal Daemon" };
    }
    if (containsIgnoreCase(cmdline, "browser-mcp")) return .{ .role = .mcp, .label = "MCP · Browser" };
    if (containsIgnoreCase(cmdline, "computer-mcp")) return .{ .role = .mcp, .label = "MCP · Computer" };
    if (containsIgnoreCase(comm, "kephal") and hasWord(cmdline, "mcp")) return .{ .role = .mcp, .label = "MCP · Core" };
    if (containsIgnoreCase(comm, "kephal") and hasWord(cmdline, "daemon")) return .{ .role = .daemon, .label = "Kephal Daemon" };

    if (containsIgnoreCase(comm, "Browser Engine") or containsIgnoreCase(cmdline, "browser-engine") or containsIgnoreCase(cmdline, "Browser Engine")) {
        if (containsIgnoreCase(cmdline, "(GPU)") or containsIgnoreCase(cmdline, "--type=gpu-process")) return .{ .role = .browser, .label = "Browser GPU" };
        if (containsIgnoreCase(cmdline, "(Renderer)") or containsIgnoreCase(cmdline, "--type=renderer")) return .{ .role = .browser, .label = "Browser Renderer" };
        if (containsIgnoreCase(cmdline, "Helper")) return .{ .role = .browser, .label = "Browser Helper" };
        return .{ .role = .browser, .label = "Browser Engine" };
    }

    if (containsIgnoreCase(comm, "codex") or hasWord(cmdline, "codex")) return .{ .role = .agent, .label = "Codex Agent" };
    if (containsIgnoreCase(comm, "claude") or hasWord(cmdline, "claude")) return .{ .role = .agent, .label = "Claude Agent" };
    if (containsIgnoreCase(comm, "opencode") or hasWord(cmdline, "opencode")) return .{ .role = .agent, .label = "OpenCode Agent" };
    if (std.ascii.eqlIgnoreCase(comm, "pi") or containsIgnoreCase(cmdline, "pi-coding-agent") or containsIgnoreCase(cmdline, "pi --mode")) {
        return .{ .role = .agent, .label = "Pi Agent" };
    }
    if (std.ascii.eqlIgnoreCase(comm, "dim") or hasWord(cmdline, "dim")) return .{ .role = .agent, .label = "Dim Agent" };
    if (std.ascii.eqlIgnoreCase(comm, "agy") or containsIgnoreCase(cmdline, "antigravity")) return .{ .role = .agent, .label = "AGY Agent" };

    for ([_][]const u8{ "zsh", "bash", "fish", "sh", "nu", "pwsh", "powershell", "powershell.exe", "pwsh.exe", "cmd.exe" }) |sh| {
        if (std.ascii.eqlIgnoreCase(comm, sh)) return .{ .role = .shell, .label = "Terminal Shell" };
    }

    if (std.ascii.eqlIgnoreCase(comm, "kephal") or std.ascii.eqlIgnoreCase(comm, "kephal-dev") or std.ascii.eqlIgnoreCase(comm, "kephal.exe")) {
        return .{ .role = .launcher, .label = "Kephal Launcher" };
    }
    return .{ .role = .child, .label = if (comm.len > 0) comm else "Process" };
}

fn cSlice(buf: []const u8) []const u8 {
    const end = std.mem.indexOfScalar(u8, buf, 0) orelse buf.len;
    return buf[0..end];
}

// ── macOS backend (libproc + IOKit IOAccelerator) ───────────────────────────

const MacProcSample = extern struct {
    pid: u32,
    ppid: u32,
    memory_bytes: u64,
    cpu_time_ns: u64,
    gpu_time_ns: u64,
    has_gpu: u8,
    comm: [64]u8,
    cmdline: [192]u8,
};

const MacGpuDeviceInfo = extern struct {
    name: [96]u8,
    utilization_pct: i32,
    in_use_mem_bytes: u64,
    self_metal_bytes: u64,
};

extern "c" fn kephal_macos_sample_processes(
    gui_pid: u32,
    daemon_pid: u32,
    out_buf: [*]MacProcSample,
    cap: usize,
    out_gpu: ?*MacGpuDeviceInfo,
) usize;

fn collectMacos(a: Allocator, gui_pid: u32, daemon_pid: ?u32) !Snapshot {
    var raw: [128]MacProcSample = undefined;
    var gpu: MacGpuDeviceInfo = std.mem.zeroes(MacGpuDeviceInfo);
    const n = kephal_macos_sample_processes(gui_pid, daemon_pid orelse 0, &raw, raw.len, &gpu);

    var list = try a.alloc(ProcessInfo, n);
    var built: usize = 0;
    errdefer {
        for (list[0..built]) |*p| p.deinit(a);
        a.free(list);
    }

    for (raw[0..n]) |item| {
        const comm = cSlice(&item.comm);
        const cmd = cSlice(&item.cmdline);
        const cls = classifyProcess(item.pid, gui_pid, daemon_pid, comm, cmd);
        const name_dup = try a.dupe(u8, if (comm.len > 0) comm else cls.label);
        errdefer a.free(name_dup);
        const label_dup = try a.dupe(u8, cls.label);
        errdefer a.free(label_dup);
        const cmd_dup = try a.dupe(u8, if (cmd.len > 0) cmd else comm);
        errdefer a.free(cmd_dup);

        list[built] = .{
            .pid = item.pid,
            .ppid = item.ppid,
            .role = cls.role,
            .name = name_dup,
            .label = label_dup,
            .cmdline = cmd_dup,
            .memory_bytes = item.memory_bytes,
            .cpu_time_ns = item.cpu_time_ns,
            .gpu_time_ns = item.gpu_time_ns,
            .gpu_mem_bytes = if (item.pid == gui_pid) gpu.self_metal_bytes else 0,
            .has_gpu = item.has_gpu != 0,
        };
        built += 1;
    }

    const gpu_name = cSlice(&gpu.name);
    const name_copy: []u8 = if (gpu_name.len > 0) try a.dupe(u8, gpu_name) else &.{};
    return .{
        .self_gpu_mem_bytes = gpu.self_metal_bytes,
        .device_gpu_name = name_copy,
        .device_gpu_percent = if (gpu.utilization_pct >= 0) @floatFromInt(gpu.utilization_pct) else null,
        .device_gpu_mem_bytes = gpu.in_use_mem_bytes,
        .processes = list,
    };
}

// ── Linux backend (/proc + DRM fdinfo + /sys/class/drm) ─────────────────────

fn readSmallFile(path: [:0]const u8, buf: []u8) ?[]const u8 {
    const fd = std.c.open(path.ptr, .{ .ACCMODE = .RDONLY }, @as(std.c.mode_t, 0));
    if (fd < 0) return null;
    defer _ = std.c.close(fd);
    var total: usize = 0;
    while (total < buf.len) {
        const n = std.c.read(fd, buf.ptr + total, buf.len - total);
        if (n <= 0) break;
        total += @intCast(n);
    }
    return buf[0..total];
}

fn collectLinux(a: Allocator, gui_pid: u32, daemon_pid: ?u32) !Snapshot {
    const Node = struct {
        pid: u32,
        ppid: u32,
        comm: [64]u8 = @splat(0),
        comm_len: usize = 0,
        cpu_ticks: u64 = 0,
        rss_pages: u64 = 0,
        selected: bool = false,
    };

    var nodes: std.ArrayList(Node) = .empty;
    defer nodes.deinit(a);

    const dir = std.c.opendir("/proc") orelse return .{};
    defer _ = std.c.closedir(dir);

    var path_buf: [128]u8 = undefined;
    var stat_buf: [1024]u8 = undefined;
    var gui_ppid: u32 = 0;

    while (std.c.readdir(dir)) |ent| {
        const name_z: [*:0]const u8 = @ptrCast(&ent.name);
        const name = std.mem.sliceTo(name_z, 0);
        if (name.len == 0 or !std.ascii.isDigit(name[0])) continue;
        const pid = std.fmt.parseUnsigned(u32, name, 10) catch continue;
        const stat_path = std.fmt.bufPrintSentinel(&path_buf, "/proc/{d}/stat", .{pid}, 0) catch continue;
        const raw = readSmallFile(stat_path, &stat_buf) orelse continue;
        const lp = std.mem.indexOfScalar(u8, raw, '(') orelse continue;
        const rp = std.mem.lastIndexOfScalar(u8, raw, ')') orelse continue;
        if (rp <= lp or rp + 2 >= raw.len) continue;
        const comm_slice = raw[lp + 1 .. rp];
        var fields = std.mem.tokenizeScalar(u8, raw[rp + 2 ..], ' ');
        _ = fields.next() orelse continue; // state
        const ppid = std.fmt.parseUnsigned(u32, fields.next() orelse continue, 10) catch 0;
        var utime: u64 = 0;
        var stime: u64 = 0;
        var rss: u64 = 0;
        var idx: usize = 4; // field 4 is ppid; next is 5 (pgrp)
        while (fields.next()) |tok| {
            idx += 1;
            if (idx == 14) utime = std.fmt.parseUnsigned(u64, tok, 10) catch 0;
            if (idx == 15) stime = std.fmt.parseUnsigned(u64, tok, 10) catch 0;
            if (idx == 24) {
                const signed = std.fmt.parseInt(i64, tok, 10) catch 0;
                if (signed > 0) rss = @intCast(signed);
                break;
            }
        }
        var node: Node = .{
            .pid = pid,
            .ppid = ppid,
            .cpu_ticks = utime +| stime,
            .rss_pages = rss,
            .selected = (pid == gui_pid) or (daemon_pid != null and pid == daemon_pid.?),
        };
        const cn = @min(comm_slice.len, node.comm.len);
        @memcpy(node.comm[0..cn], comm_slice[0..cn]);
        node.comm_len = cn;
        if (pid == gui_pid) gui_ppid = ppid;
        try nodes.append(a, node);
    }

    if (gui_ppid > 1) {
        for (nodes.items) |*n| {
            if (n.pid == gui_ppid) {
                const c = n.comm[0..n.comm_len];
                if (std.mem.eql(u8, c, "kephal") or std.mem.eql(u8, c, "kephal-dev")) n.selected = true;
                break;
            }
        }
    }
    for (0..8) |_| {
        var changed = false;
        for (nodes.items) |*n| {
            if (n.selected or n.ppid <= 1) continue;
            for (nodes.items) |parent| {
                if (parent.selected and parent.pid == n.ppid) {
                    n.selected = true;
                    changed = true;
                    break;
                }
            }
        }
        if (!changed) break;
    }

    const page_size: u64 = blk: {
        const v = std.c.sysconf(@intFromEnum(std.c._SC.PAGESIZE));
        break :blk if (v > 0) @intCast(v) else 4096;
    };
    const clk_tck: u64 = blk: {
        // _SC_CLK_TCK is 2 on glibc and musl. std.c._SC has no member for it.
        const v = std.c.sysconf(2);
        break :blk if (v > 0) @intCast(v) else 100;
    };

    var out: std.ArrayList(ProcessInfo) = .empty;
    errdefer {
        for (out.items) |*p| p.deinit(a);
        out.deinit(a);
    }
    var cmd_raw: [512]u8 = undefined;
    var cmd_fmt: [192]u8 = undefined;
    for (nodes.items) |n| {
        if (!n.selected) continue;
        const comm = n.comm[0..n.comm_len];
        const cmd_path: [:0]const u8 = std.fmt.bufPrintSentinel(&path_buf, "/proc/{d}/cmdline", .{n.pid}, 0) catch "";
        var cmd_len: usize = 0;
        if (cmd_path.len > 0) {
            if (readSmallFile(cmd_path, &cmd_raw)) |bytes| {
                var first_arg = true;
                var pos: usize = 0;
                while (pos < bytes.len and cmd_len + 1 < cmd_fmt.len) {
                    const end = std.mem.indexOfScalarPos(u8, bytes, pos, 0) orelse bytes.len;
                    var seg = bytes[pos..end];
                    pos = if (end < bytes.len) end + 1 else bytes.len;
                    if (seg.len == 0) continue;
                    if (first_arg) {
                        if (std.mem.lastIndexOfScalar(u8, seg, '/')) |sl| if (sl + 1 < seg.len) {
                            seg = seg[sl + 1 ..];
                        };
                        first_arg = false;
                    } else if (cmd_len + 1 < cmd_fmt.len) {
                        cmd_fmt[cmd_len] = ' ';
                        cmd_len += 1;
                    }
                    for (seg) |ch| {
                        if (cmd_len + 1 >= cmd_fmt.len) break;
                        cmd_fmt[cmd_len] = if (ch < 0x20 or ch == 0x7f) ' ' else ch;
                        cmd_len += 1;
                    }
                }
            }
        }
        const cmd = if (cmd_len > 0) cmd_fmt[0..cmd_len] else comm;
        const cls = classifyProcess(n.pid, gui_pid, daemon_pid, comm, cmd);
        const gpu_info = readLinuxProcDrmGpu(n.pid);
        try out.append(a, .{
            .pid = n.pid,
            .ppid = n.ppid,
            .role = cls.role,
            .name = try a.dupe(u8, if (comm.len > 0) comm else cls.label),
            .label = try a.dupe(u8, cls.label),
            .cmdline = try a.dupe(u8, cmd),
            .memory_bytes = n.rss_pages *| page_size,
            .cpu_time_ns = @intCast((@as(u128, n.cpu_ticks) * std.time.ns_per_s) / clk_tck),
            .gpu_time_ns = gpu_info.gpu_ns,
            .gpu_mem_bytes = gpu_info.vram_bytes,
            .has_gpu = gpu_info.has_gpu,
        });
    }

    var dev_gpu_pct: ?f32 = null;
    var dev_vram: u64 = 0;
    var sys_buf: [64]u8 = undefined;
    for (0..4) |card| {
        const busy_path = std.fmt.bufPrintSentinel(&path_buf, "/sys/class/drm/card{d}/device/gpu_busy_percent", .{card}, 0) catch continue;
        if (readSmallFile(busy_path, &sys_buf)) |s| {
            const trimmed = std.mem.trim(u8, s, " \t\r\n");
            if (std.fmt.parseFloat(f32, trimmed)) |pct| {
                dev_gpu_pct = pct;
            } else |_| {}
        }
        const vram_path = std.fmt.bufPrintSentinel(&path_buf, "/sys/class/drm/card{d}/device/mem_info_vram_used", .{card}, 0) catch continue;
        if (readSmallFile(vram_path, &sys_buf)) |s| {
            const trimmed = std.mem.trim(u8, s, " \t\r\n");
            if (std.fmt.parseUnsigned(u64, trimmed, 10)) |bytes| {
                dev_vram +|= bytes;
            } else |_| {}
        }
    }

    return .{
        .device_gpu_percent = dev_gpu_pct,
        .device_gpu_mem_bytes = dev_vram,
        .processes = try out.toOwnedSlice(a),
    };
}

const DrmGpu = struct { gpu_ns: u64 = 0, vram_bytes: u64 = 0, has_gpu: bool = false };

fn readLinuxProcDrmGpu(pid: u32) DrmGpu {
    var res: DrmGpu = .{};
    var dir_buf: [64]u8 = undefined;
    const dir_path = std.fmt.bufPrintSentinel(&dir_buf, "/proc/{d}/fdinfo", .{pid}, 0) catch return res;
    const dir = std.c.opendir(dir_path.ptr) orelse return res;
    defer _ = std.c.closedir(dir);

    var path_buf: [128]u8 = undefined;
    var file_buf: [2048]u8 = undefined;
    var seen_clients: [8]u64 = @splat(0);
    var seen_count: usize = 0;

    while (std.c.readdir(dir)) |ent| {
        const name_z: [*:0]const u8 = @ptrCast(&ent.name);
        const name = std.mem.sliceTo(name_z, 0);
        if (name.len == 0 or !std.ascii.isDigit(name[0])) continue;
        const p = std.fmt.bufPrintSentinel(&path_buf, "/proc/{d}/fdinfo/{s}", .{ pid, name }, 0) catch continue;
        const raw = readSmallFile(p, &file_buf) orelse continue;
        if (std.mem.indexOf(u8, raw, "drm-client-id:") == null) continue;
        res.has_gpu = true;

        var client_id: u64 = 0;
        var lines = std.mem.splitScalar(u8, raw, '\n');
        var eng_ns: u64 = 0;
        var vram: u64 = 0;
        while (lines.next()) |line| {
            if (std.mem.startsWith(u8, line, "drm-client-id:")) {
                client_id = std.fmt.parseUnsigned(u64, std.mem.trim(u8, line["drm-client-id:".len..], " \t\r"), 10) catch 0;
            } else if (std.mem.startsWith(u8, line, "drm-engine-render:") or std.mem.startsWith(u8, line, "drm-engine-gfx:") or std.mem.startsWith(u8, line, "drm-engine-3d:")) {
                const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
                var tok = std.mem.tokenizeAny(u8, line[colon + 1 ..], " \t\r");
                const val = std.fmt.parseUnsigned(u64, tok.next() orelse continue, 10) catch 0;
                eng_ns +|= val;
            } else if (std.mem.startsWith(u8, line, "drm-memory-vram:") or std.mem.startsWith(u8, line, "drm-resident-vram:")) {
                const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
                var tok = std.mem.tokenizeAny(u8, line[colon + 1 ..], " \t\r");
                const val = std.fmt.parseUnsigned(u64, tok.next() orelse continue, 10) catch 0;
                const unit = tok.next() orelse "";
                if (std.mem.eql(u8, unit, "KiB")) vram +|= val *| 1024 else if (std.mem.eql(u8, unit, "MiB")) vram +|= val *| (1024 * 1024) else vram +|= val;
            }
        }
        if (client_id != 0) {
            var dup = false;
            for (seen_clients[0..seen_count]) |cid| if (cid == client_id) {
                dup = true;
                break;
            };
            if (dup) continue;
            if (seen_count < seen_clients.len) {
                seen_clients[seen_count] = client_id;
                seen_count += 1;
            }
        }
        res.gpu_ns +|= eng_ns;
        res.vram_bytes +|= vram;
    }
    return res;
}

// ── Windows backend (Toolhelp32 + GetProcessTimes + K32GetProcessMemoryInfo) ─

const FILETIME = extern struct { dwLowDateTime: u32, dwHighDateTime: u32 };
const PROCESSENTRY32W = extern struct {
    dwSize: u32,
    cntUsage: u32,
    th32ProcessID: u32,
    th32DefaultHeapID: usize,
    th32ModuleID: u32,
    cntThreads: u32,
    th32ParentProcessID: u32,
    pcPriClassBase: i32,
    dwFlags: u32,
    szExeFile: [260]u16,
};
const PROCESS_MEMORY_COUNTERS = extern struct {
    cb: u32,
    PageFaultCount: u32,
    PeakWorkingSetSize: usize,
    WorkingSetSize: usize,
    QuotaPeakPagedPoolUsage: usize,
    QuotaPagedPoolUsage: usize,
    QuotaPeakNonPagedPoolUsage: usize,
    QuotaNonPagedPoolUsage: usize,
    PagefileUsage: usize,
    PeakPagefileUsage: usize,
};

extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) u32;
extern "kernel32" fn CreateToolhelp32Snapshot(dwFlags: u32, th32ProcessID: u32) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn Process32FirstW(hSnapshot: *anyopaque, lppe: *PROCESSENTRY32W) callconv(.winapi) i32;
extern "kernel32" fn Process32NextW(hSnapshot: *anyopaque, lppe: *PROCESSENTRY32W) callconv(.winapi) i32;
extern "kernel32" fn OpenProcess(dwDesiredAccess: u32, bInheritHandle: i32, dwProcessId: u32) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn CloseHandle(hObject: *anyopaque) callconv(.winapi) i32;
extern "kernel32" fn GetProcessTimes(hProcess: *anyopaque, lpCreationTime: *FILETIME, lpExitTime: *FILETIME, lpKernelTime: *FILETIME, lpUserTime: *FILETIME) callconv(.winapi) i32;
extern "kernel32" fn K32GetProcessMemoryInfo(Process: *anyopaque, ppsmemCounters: *PROCESS_MEMORY_COUNTERS, cb: u32) callconv(.winapi) i32;

fn fileTimeToNs(ft: FILETIME) u64 {
    const ticks = (@as(u64, ft.dwHighDateTime) << 32) | @as(u64, ft.dwLowDateTime);
    return ticks *| 100;
}

fn collectWindows(a: Allocator, gui_pid: u32, daemon_pid: ?u32) !Snapshot {
    const INVALID_HANDLE: usize = std.math.maxInt(usize);
    const snap_h = CreateToolhelp32Snapshot(0x00000002, 0) orelse return .{};
    if (@intFromPtr(snap_h) == INVALID_HANDLE) return .{};
    defer _ = CloseHandle(snap_h);

    const Node = struct {
        pid: u32,
        ppid: u32,
        name: [64]u8 = @splat(0),
        name_len: usize = 0,
        selected: bool = false,
    };
    var nodes: std.ArrayList(Node) = .empty;
    defer nodes.deinit(a);

    var pe: PROCESSENTRY32W = std.mem.zeroes(PROCESSENTRY32W);
    pe.dwSize = @sizeOf(PROCESSENTRY32W);
    var ok = Process32FirstW(snap_h, &pe);
    while (ok != 0) : (ok = Process32NextW(snap_h, &pe)) {
        var n: Node = .{
            .pid = pe.th32ProcessID,
            .ppid = pe.th32ParentProcessID,
            .selected = (pe.th32ProcessID == gui_pid) or (daemon_pid != null and pe.th32ProcessID == daemon_pid.?),
        };
        const wlen = std.mem.indexOfScalar(u16, &pe.szExeFile, 0) orelse pe.szExeFile.len;
        const utf8 = std.unicode.utf16LeToUtf8Alloc(a, pe.szExeFile[0..wlen]) catch null;
        if (utf8) |s| {
            defer a.free(s);
            const cn = @min(s.len, n.name.len);
            @memcpy(n.name[0..cn], s[0..cn]);
            n.name_len = cn;
        }
        try nodes.append(a, n);
    }

    for (0..8) |_| {
        var changed = false;
        for (nodes.items) |*n| {
            if (n.selected or n.ppid == 0) continue;
            for (nodes.items) |parent| {
                if (parent.selected and parent.pid == n.ppid) {
                    n.selected = true;
                    changed = true;
                    break;
                }
            }
        }
        if (!changed) break;
    }

    var out: std.ArrayList(ProcessInfo) = .empty;
    errdefer {
        for (out.items) |*p| p.deinit(a);
        out.deinit(a);
    }
    const PROCESS_QUERY_LIMITED_INFORMATION: u32 = 0x1000;
    for (nodes.items) |n| {
        if (!n.selected) continue;
        const comm = n.name[0..n.name_len];
        const cls = classifyProcess(n.pid, gui_pid, daemon_pid, comm, comm);
        var mem: u64 = 0;
        var cpu_ns: u64 = 0;
        if (OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, n.pid)) |h| {
            defer _ = CloseHandle(h);
            var ct: FILETIME = undefined;
            var et: FILETIME = undefined;
            var kt: FILETIME = undefined;
            var ut: FILETIME = undefined;
            if (GetProcessTimes(h, &ct, &et, &kt, &ut) != 0) {
                cpu_ns = fileTimeToNs(kt) +| fileTimeToNs(ut);
            }
            var pmc: PROCESS_MEMORY_COUNTERS = std.mem.zeroes(PROCESS_MEMORY_COUNTERS);
            pmc.cb = @sizeOf(PROCESS_MEMORY_COUNTERS);
            if (K32GetProcessMemoryInfo(h, &pmc, @sizeOf(PROCESS_MEMORY_COUNTERS)) != 0) {
                mem = @intCast(pmc.WorkingSetSize);
            }
        }
        try out.append(a, .{
            .pid = n.pid,
            .ppid = n.ppid,
            .role = cls.role,
            .name = try a.dupe(u8, if (comm.len > 0) comm else cls.label),
            .label = try a.dupe(u8, cls.label),
            .cmdline = try a.dupe(u8, comm),
            .memory_bytes = mem,
            .cpu_time_ns = cpu_ns,
            .gpu_time_ns = 0,
            .has_gpu = cls.role == .gui or cls.role == .browser,
        });
    }
    return .{ .processes = try out.toOwnedSlice(a) };
}

fn collectRaw(a: Allocator, gui_pid: u32, daemon_pid: ?u32) !Snapshot {
    return switch (builtin.os.tag) {
        .macos => collectMacos(a, gui_pid, daemon_pid),
        .linux => collectLinux(a, gui_pid, daemon_pid),
        .windows => collectWindows(a, gui_pid, daemon_pid),
        else => .{},
    };
}

test "classifyProcess identifies Kephal GUI, Daemon, agents, MCP servers, browser helpers and shells" {
    try std.testing.expectEqual(Role.gui, classifyProcess(100, 100, 200, "kephal-gui", "kephal-gui").role);
    try std.testing.expectEqual(Role.daemon, classifyProcess(200, 100, 200, "kephal", "kephal daemon").role);
    const bm = classifyProcess(301, 100, 200, "kephal", "kephal browser-mcp --data-dir /tmp");
    try std.testing.expectEqual(Role.mcp, bm.role);
    try std.testing.expectEqualStrings("MCP · Browser", bm.label);
    const cm = classifyProcess(302, 100, 200, "kephal", "kephal computer-mcp --data-dir /tmp");
    try std.testing.expectEqualStrings("MCP · Computer", cm.label);
    const codex = classifyProcess(303, 100, 200, "codex", "codex app-server --listen stdio://");
    try std.testing.expectEqual(Role.agent, codex.role);
    try std.testing.expectEqualStrings("Codex Agent", codex.label);
    const pi = classifyProcess(304, 100, 200, "node", "node pi-coding-agent --mode rpc");
    try std.testing.expectEqual(Role.agent, pi.role);
    try std.testing.expectEqualStrings("Pi Agent", pi.label);
    const gpu_h = classifyProcess(305, 100, 200, "Kephal Browser Engine Helper (GPU)", "Kephal Browser Engine Helper (GPU) --type=gpu-process");
    try std.testing.expectEqual(Role.browser, gpu_h.role);
    try std.testing.expectEqualStrings("Browser GPU", gpu_h.label);
    const sh = classifyProcess(306, 100, 200, "zsh", "zsh -l");
    try std.testing.expectEqual(Role.shell, sh.role);
}

test "Sampler collects live self process memory and computes CPU delta without leaking" {
    const a = std.testing.allocator;
    var sampler: Sampler = .{};
    defer sampler.deinit(a);

    var first = try sampler.sample(a, null);
    defer first.deinit(a);
    try std.testing.expect(!first.has_rate_delta);
    try std.testing.expect(first.processes.len >= 1);
    const self_pid = currentPid();
    var found_self = false;
    for (first.processes) |proc| {
        if (proc.pid == self_pid) {
            found_self = true;
            try std.testing.expectEqual(Role.gui, proc.role);
            try std.testing.expect(proc.memory_bytes > 0);
        }
    }
    try std.testing.expect(found_self);
    try std.testing.expect(first.total_memory_bytes > 0);
    if (builtin.os.tag == .macos) {
        try std.testing.expect(first.device_gpu_name.len > 0);
    }

    // Do a brief burst of work so delta sample measures finite non-negative CPU%.
    var acc: u64 = 0;
    const deadline = std.Io.Clock.awake.now(std.Io.Threaded.global_single_threaded.io()).nanoseconds + 60 * std.time.ns_per_ms;
    while (std.Io.Clock.awake.now(std.Io.Threaded.global_single_threaded.io()).nanoseconds < deadline) {
        acc +%= 1;
    }
    std.mem.doNotOptimizeAway(&acc);

    var second = try sampler.sample(a, null);
    defer second.deinit(a);
    try std.testing.expect(second.has_rate_delta);
    try std.testing.expect(second.total_cpu_percent >= 0 and second.total_cpu_percent <= 100.0);
}

test "normalizeCpuPercent scales multi-core CPU time onto a 0-100 percent machine scale" {
    const dt: i128 = 1_000_000_000; // 1s wall time
    // 2 full cores active on a 16-core machine = 12.5% of total CPU.
    try std.testing.expectApproxEqAbs(@as(f64, 12.5), normalizeCpuPercent(2_000_000_000, dt, 16), 0.001);
    // 1.34 cores active on an 8-core machine = 16.75%, never 134%.
    try std.testing.expectApproxEqAbs(@as(f64, 16.75), normalizeCpuPercent(1_340_000_000, dt, 8), 0.001);
    // Saturating beyond total cores clamps cleanly at 100%.
    try std.testing.expectApproxEqAbs(@as(f64, 100.0), normalizeCpuPercent(20_000_000_000, dt, 16), 0.001);
}
