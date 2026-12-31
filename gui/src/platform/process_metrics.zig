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
    usage,
    mcp,
    shell,
    child,
};

pub const MemoryMetric = enum {
    platform_default,
    private_working_set,
    working_set,
    pss,
    physical_footprint,
    rss,
};

pub const ProcessInfo = struct {
    pid: u32,
    ppid: u32,
    role: Role,
    name: []u8,
    label: []u8,
    cmdline: []u8,
    /// The same metric is used for every row, sorting and the snapshot total.
    memory_bytes: ?u64,
    /// Unadjusted resident size (full working set on Windows).
    resident_bytes: ?u64 = null,
    cpu_time_ns: ?u64,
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
    memory_metric: MemoryMetric = .platform_default,
    total_memory_bytes: ?u64 = null,
    total_gpu_percent: f32 = 0,
    has_proc_gpu: bool = false,
    // Independent counters. A process footprint may already include storage
    // backing graphics resources, especially on a unified-memory device.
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

const max_gpu_nodes = 64;

const DeviceGpuNodes = struct {
    adapter_luid: u64 = 0,
    node_count: u8 = 0,
    running_ns: [max_gpu_nodes]u64 = @splat(0),
};

pub const Sampler = struct {
    prev_sample_ns: i128 = 0,
    prev_procs: std.AutoHashMapUnmanaged(u32, PrevCounters) = .empty,
    prev_dev_gpu: DeviceGpuNodes = .{},

    const PrevCounters = struct {
        cpu_ns: ?u64,
        gpu_ns: u64,
    };

    pub fn deinit(self: *Sampler, a: Allocator) void {
        self.prev_procs.deinit(a);
    }

    pub fn reset(self: *Sampler) void {
        self.prev_sample_ns = 0;
        self.prev_procs.clearRetainingCapacity();
        self.prev_dev_gpu = .{};
    }

    pub fn sample(self: *Sampler, a: Allocator, daemon_pid: ?u32) !Snapshot {
        const now_ns: i128 = std.Io.Clock.awake.now(std.Io.Threaded.global_single_threaded.io()).nanoseconds;
        var cur_dev_gpu: DeviceGpuNodes = .{};
        var snap = try collectRaw(a, currentPid(), daemon_pid, &cur_dev_gpu);
        errdefer snap.deinit(a);
        snap.sample_ns = now_ns;

        const dt_ns: i128 = if (self.prev_sample_ns > 0 and now_ns > self.prev_sample_ns)
            now_ns - self.prev_sample_ns
        else
            0;
        const can_delta = dt_ns >= 50 * std.time.ns_per_ms;
        snap.has_rate_delta = can_delta;

        var total_cpu: f64 = 0;
        var total_mem: ?u64 = null;
        var total_gpu: f64 = 0;
        var any_proc_gpu = false;
        const cpu_count = logicalCpuCount();

        for (snap.processes) |*proc| {
            if (proc.memory_bytes) |bytes| total_mem = (total_mem orelse 0) +| bytes;
            if (proc.role == .gui) {
                snap.self_gpu_mem_bytes = proc.gpu_mem_bytes;
            }
            if (proc.has_gpu) any_proc_gpu = true;
            if (can_delta) {
                if (self.prev_procs.get(proc.pid)) |prev| {
                    const dt_f: f64 = @floatFromInt(dt_ns);
                    // A retained row can temporarily lack usage counters.
                    // Never count the process lifetime as one sample interval.
                    if (proc.cpu_time_ns) |cpu_ns| if (prev.cpu_ns) |prev_ns| {
                        const pct = normalizeCpuPercent(cpu_ns -| prev_ns, dt_ns, cpu_count);
                        proc.cpu_percent = @floatCast(pct);
                        total_cpu += pct;
                    };
                    if (proc.has_gpu and proc.gpu_time_ns >= prev.gpu_ns) {
                        const dgpu: f64 = @floatFromInt(proc.gpu_time_ns - prev.gpu_ns);
                        const gpct = std.math.clamp(100.0 * dgpu / dt_f, 0.0, 100.0);
                        proc.gpu_percent = @floatCast(gpct);
                        total_gpu += gpct;
                    }
                }
            }
        }

        if (snap.device_gpu_percent == null and can_delta and cur_dev_gpu.node_count > 0 and
            cur_dev_gpu.adapter_luid == self.prev_dev_gpu.adapter_luid and
            cur_dev_gpu.node_count == self.prev_dev_gpu.node_count)
        {
            const dt_f: f64 = @floatFromInt(dt_ns);
            var max_pct: f64 = 0;
            for (0..cur_dev_gpu.node_count) |ni| {
                const cur_ns = cur_dev_gpu.running_ns[ni];
                const prev_ns = self.prev_dev_gpu.running_ns[ni];
                if (cur_ns >= prev_ns) {
                    const pct = std.math.clamp(100.0 * @as(f64, @floatFromInt(cur_ns - prev_ns)) / dt_f, 0.0, 100.0);
                    if (pct > max_pct) max_pct = pct;
                }
            }
            snap.device_gpu_percent = @floatCast(max_pct);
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
        self.prev_dev_gpu = cur_dev_gpu;
        self.prev_sample_ns = now_ns;
        return snap;
    }
};

fn roleRank(role: Role) u8 {
    return switch (role) {
        .gui => 0,
        .daemon => 1,
        .browser => 2,
        .agent, .usage => 3,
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
    const lm = lhs.memory_bytes orelse 0;
    const rm = rhs.memory_bytes orelse 0;
    if (lm != rm) return lm > rm;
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
    return needle.len != 0 and std.ascii.findIgnoreCase(haystack, needle) != null;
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

// Walk the process snapshot once in parent order, independent of enumeration
// order. A selected node is queued exactly once, including overlapping roots.
fn selectDescendants(a: Allocator, nodes: anytype) !void {
    var heads: std.AutoHashMapUnmanaged(u32, usize) = .empty;
    defer heads.deinit(a);
    const sibling = try a.alloc(usize, nodes.len);
    defer a.free(sibling);
    const queue = try a.alloc(u32, nodes.len);
    defer a.free(queue);
    var count: usize = 0;
    for (nodes, 0..) |node, idx| {
        if (node.selected and node.pid > 1) {
            queue[count] = node.pid;
            count += 1;
        } else if (node.pid > 1 and node.ppid > 1) {
            const entry = try heads.getOrPut(a, node.ppid);
            sibling[idx] = if (entry.found_existing) entry.value_ptr.* else nodes.len;
            entry.value_ptr.* = idx;
        }
    }
    var next: usize = 0;
    while (next < count) : (next += 1) {
        var idx = heads.get(queue[next]) orelse continue;
        while (idx < nodes.len) : (idx = sibling[idx]) {
            if (nodes[idx].selected) continue;
            nodes[idx].selected = true;
            queue[count] = nodes[idx].pid;
            count += 1;
        }
    }
}

test "process tree includes deep descendants, siblings and overlapping roots only once" {
    const Node = struct { pid: u32, ppid: u32, selected: bool = false };
    var nodes: [140]Node = undefined;
    for (nodes[0..136], 0..) |*n, i| {
        const pid: u32 = @intCast(200 - i);
        n.* = .{ .pid = pid, .ppid = pid - 1, .selected = pid == 65 or pid == 70 };
    }
    nodes[136] = .{ .pid = 233, .ppid = 100 };
    nodes[137] = .{ .pid = 64, .ppid = 1 };
    nodes[138] = .{ .pid = 61, .ppid = 62 };
    nodes[139] = .{ .pid = 62, .ppid = 61 };
    try selectDescendants(std.testing.allocator, &nodes);
    for (nodes, 0..) |node, i| try std.testing.expectEqual(i < 137, node.selected);
}

fn isLauncherName(name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(name, "kephal") or std.ascii.eqlIgnoreCase(name, "kephal-dev") or std.ascii.eqlIgnoreCase(name, "kephal.exe");
}

pub fn classifyProcess(pid: u32, gui_pid: u32, daemon_pid: ?u32, comm: []const u8, cmdline: []const u8) Classification {
    if (pid == gui_pid and gui_pid != 0) return .{ .role = .gui, .label = "Kephal GUI" };
    if (daemon_pid) |dpid| {
        if (pid == dpid and dpid != 0) return .{ .role = .daemon, .label = "Kephal Daemon" };
    }
    // During fork/exec the name and argv can come from different executables.
    // Both Unix collectors strip the path from argv[0].
    var args = std.mem.tokenizeAny(u8, cmdline, " \t");
    const exe = args.next() orelse comm;
    if (isLauncherName(comm) and !isLauncherName(exe)) return .{ .role = .child, .label = exe };
    if (std.ascii.eqlIgnoreCase(comm, "agy") or std.ascii.eqlIgnoreCase(comm, "agy.exe")) {
        const command = args.next() orelse "";
        if (std.mem.eql(u8, command, "usage")) return .{ .role = .usage, .label = "AGY Usage" };
        if (std.mem.eql(u8, command, "acp")) return .{ .role = .agent, .label = "AGY ACP" };
        return .{ .role = .agent, .label = "AGY Agent" };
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
    if (containsIgnoreCase(cmdline, "antigravity")) return .{ .role = .agent, .label = "AGY Agent" };

    for ([_][]const u8{ "zsh", "bash", "fish", "sh", "nu", "pwsh", "powershell", "powershell.exe", "pwsh.exe", "cmd.exe" }) |sh| {
        if (std.ascii.eqlIgnoreCase(comm, sh)) return .{ .role = .shell, .label = "Terminal Shell" };
    }

    if (isLauncherName(comm)) {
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
    footprint_bytes: u64,
    resident_bytes: u64,
    cpu_time_ns: u64,
    gpu_time_ns: u64,
    has_gpu: u8,
    has_usage: u8,
    has_identity: u8,
    comm: [64]u8,
    cmdline: [192]u8,
};

const MacGpuDeviceInfo = extern struct {
    name: [96]u8,
    utilization_pct: i32,
    in_use_mem_bytes: u64,
};

extern "c" fn kephal_macos_sample_processes(
    gui_pid: u32,
    daemon_pid: u32,
    out_buf: [*]MacProcSample,
    cap: usize,
    out_gpu: ?*MacGpuDeviceInfo,
) usize;

fn collectMacos(a: Allocator, gui_pid: u32, daemon_pid: ?u32) !Snapshot {
    var local: [32]MacProcSample = undefined;
    var raw: []MacProcSample = &local;
    defer if (raw.ptr != &local) a.free(raw);
    var gpu: MacGpuDeviceInfo = undefined;
    // A full buffer may have truncated a sibling list or the BFS itself.
    const n = while (true) {
        const count = kephal_macos_sample_processes(gui_pid, daemon_pid orelse 0, raw.ptr, raw.len, &gpu);
        if (count == std.math.maxInt(usize)) return error.OutOfMemory;
        if (count < raw.len) break count;
        const larger = try a.alloc(MacProcSample, try std.math.mul(usize, raw.len, 2));
        if (raw.ptr != &local) a.free(raw);
        raw = larger;
    };

    return macSnapshot(a, raw[0..n], gpu, gui_pid, daemon_pid);
}

fn macSnapshot(a: Allocator, raw: []const MacProcSample, gpu: MacGpuDeviceInfo, gui_pid: u32, daemon_pid: ?u32) !Snapshot {
    var list = try a.alloc(ProcessInfo, raw.len);
    var built: usize = 0;
    errdefer {
        for (list[0..built]) |*p| p.deinit(a);
        a.free(list);
    }

    var gui_parent: u32 = 0;
    var metric: MemoryMetric = .rss;
    for (raw) |item| {
        if (item.pid != gui_pid) continue;
        gui_parent = item.ppid;
        if (item.footprint_bytes > 0) metric = .physical_footprint;
        break;
    }
    for (raw) |item| {
        const comm = cSlice(&item.comm);
        const cmd = cSlice(&item.cmdline);
        var cls = classifyProcess(item.pid, gui_pid, daemon_pid, comm, cmd);
        // Only the GUI's actual parent can be the app wrapper. A newly
        // forked helper may still report both the parent's name and argv.
        if (cls.role == .launcher and item.pid != gui_parent) cls = .{ .role = .child, .label = comm };
        const name_dup = try a.dupe(u8, if (comm.len > 0) comm else cls.label);
        errdefer a.free(name_dup);
        const label_dup = try a.dupe(u8, cls.label);
        errdefer a.free(label_dup);
        const cmd_dup = try a.dupe(u8, if (cmd.len > 0) cmd else comm);
        errdefer a.free(cmd_dup);

        const resident: ?u64 = if (item.has_usage != 0) item.resident_bytes else null;
        const footprint: ?u64 = if (item.footprint_bytes > 0) item.footprint_bytes else null;
        list[built] = .{
            .pid = item.pid,
            .ppid = item.ppid,
            .role = cls.role,
            .name = name_dup,
            .label = label_dup,
            .cmdline = cmd_dup,
            .memory_bytes = if (metric == .physical_footprint) footprint else resident,
            .resident_bytes = resident,
            .cpu_time_ns = if (item.has_usage != 0) item.cpu_time_ns else null,
            .gpu_time_ns = item.gpu_time_ns,
            .has_gpu = item.has_gpu != 0,
        };
        built += 1;
    }

    const gpu_name = cSlice(&gpu.name);
    const name_copy: []u8 = if (gpu_name.len > 0) try a.dupe(u8, gpu_name) else &.{};
    return .{
        .memory_metric = metric,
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

fn parseLinuxPss(rollup: []const u8) ?u64 {
    var lines = std.mem.tokenizeScalar(u8, rollup, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.tokenizeAny(u8, line, " \t\r");
        if (!std.mem.eql(u8, fields.next() orelse continue, "Pss:")) continue;
        const kib = std.fmt.parseUnsigned(u64, fields.next() orelse return null, 10) catch return null;
        if (!std.mem.eql(u8, fields.next() orelse return null, "kB") or fields.next() != null) return null;
        return std.math.mul(u64, kib, 1024) catch null;
    }
    return null;
}

fn linuxPss(pid: u32) ?u64 {
    var path_buf: [64]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&path_buf, "/proc/{d}/smaps_rollup", .{pid}, 0) catch return null;
    var buf: [4096]u8 = undefined;
    return parseLinuxPss(readSmallFile(path, &buf) orelse return null);
}

fn collectLinux(a: Allocator, gui_pid: u32, daemon_pid: ?u32) !Snapshot {
    const Node = struct {
        pid: u32,
        ppid: u32,
        comm: [64]u8 = @splat(0),
        comm_len: usize = 0,
        cpu_ticks: u64 = 0,
        rss_pages: ?u64 = null,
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
        var rss: ?u64 = null;
        var idx: usize = 4; // field 4 is ppid; next is 5 (pgrp)
        while (fields.next()) |tok| {
            idx += 1;
            if (idx == 14) utime = std.fmt.parseUnsigned(u64, tok, 10) catch 0;
            if (idx == 15) stime = std.fmt.parseUnsigned(u64, tok, 10) catch 0;
            if (idx == 24) {
                rss = std.fmt.parseUnsigned(u64, tok, 10) catch null;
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
    try selectDescendants(a, nodes.items);

    const page_size: u64 = blk: {
        const v = std.c.sysconf(@backingInt(std.c._SC.PAGESIZE));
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
    // Rollups walk page tables. Only read them for the selected process
    // tree, and keep one metric even when a child denies access or exits.
    const gui_pss = linuxPss(gui_pid);
    const metric: MemoryMetric = if (gui_pss != null) .pss else .rss;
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
        const resident: ?u64 = if (n.rss_pages) |pages| std.math.mul(u64, pages, page_size) catch null else null;
        const memory = if (metric == .rss) resident else if (n.pid == gui_pid) gui_pss else linuxPss(n.pid);
        try out.append(a, .{
            .pid = n.pid,
            .ppid = n.ppid,
            .role = cls.role,
            .name = try a.dupe(u8, if (comm.len > 0) comm else cls.label),
            .label = try a.dupe(u8, cls.label),
            .cmdline = try a.dupe(u8, cmd),
            .memory_bytes = memory,
            .resident_bytes = resident,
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
        .memory_metric = metric,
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

// ── Windows backend (Toolhelp32 + GetProcessTimes + DXGI + WDDM D3DKMT) ─────

const FILETIME = extern struct { dwLowDateTime: u32, dwHighDateTime: u32 };
const LUID = extern struct { LowPart: u32, HighPart: i32 };
const GUID = extern struct { d1: u32, d2: u16, d3: u16, d4: [8]u8 };
const ComObj = extern struct { vtbl: [*]const *const anyopaque };

const IID_IDXGIFactory1 = GUID{
    .d1 = 0x770aae78,
    .d2 = 0xf26f,
    .d3 = 0x4dba,
    .d4 = .{ 0xa8, 0x29, 0x25, 0x3c, 0x83, 0xd1, 0xb3, 0x87 },
};

const DXGI_ADAPTER_FLAG_SOFTWARE: u32 = 2;

const DXGI_ADAPTER_DESC1 = extern struct {
    Description: [128]u16,
    VendorId: u32,
    DeviceId: u32,
    SubSysId: u32,
    Revision: u32,
    DedicatedVideoMemory: usize,
    DedicatedSystemMemory: usize,
    SharedSystemMemory: usize,
    AdapterLuid: LUID,
    Flags: u32,
};

const D3DKMT_QUERYSTATISTICS_ADAPTER: u32 = 0;
const D3DKMT_QUERYSTATISTICS_PROCESS_ADAPTER: u32 = 2;
const D3DKMT_QUERYSTATISTICS_SEGMENT: u32 = 3;
const D3DKMT_QUERYSTATISTICS_PROCESS_SEGMENT: u32 = 4;
const D3DKMT_QUERYSTATISTICS_NODE: u32 = 5;
const D3DKMT_QUERYSTATISTICS_PROCESS_NODE: u32 = 6;
const D3DKMT_QUERYSTATISTICS_PROCESS_SEGMENT_GROUP: u32 = 9;

// Exact x64 Windows WDDM ABI from d3dkmthk.h (sizeof = 808, QueryResult = 776 bytes at offset 24).
const D3DKMT_QUERYSTATISTICS = extern struct {
    Type: u32,
    AdapterLuid: LUID,
    _pad0: u32 = 0,
    hProcess: ?*anyopaque = null,
    QueryResult: [776]u8 = @splat(0),
    QueryId: u32 = 0,
    _pad1: u32 = 0,

    comptime {
        if (builtin.os.tag == .windows and @sizeOf(usize) == 8) {
            std.debug.assert(@offsetOf(D3DKMT_QUERYSTATISTICS, "AdapterLuid") == 4);
            std.debug.assert(@offsetOf(D3DKMT_QUERYSTATISTICS, "hProcess") == 16);
            std.debug.assert(@offsetOf(D3DKMT_QUERYSTATISTICS, "QueryResult") == 24);
            std.debug.assert(@offsetOf(D3DKMT_QUERYSTATISTICS, "QueryId") == 800);
            std.debug.assert(@sizeOf(D3DKMT_QUERYSTATISTICS) == 808);
        }
    }
};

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

const PROCESS_MEMORY_COUNTERS_EX2 = extern struct {
    base: PROCESS_MEMORY_COUNTERS,
    PrivateUsage: usize,
    PrivateWorkingSetSize: usize,
    SharedCommitUsage: u64,
};

const WinMemory = struct {
    working_set: ?u64 = null,
    private_working_set: ?u64 = null,

    fn fromCounters(pmc: *const PROCESS_MEMORY_COUNTERS_EX2) WinMemory {
        // Older Windows versions can succeed but write only the base or EX
        // prefix. A reported private working set of zero is a valid reading.
        if (pmc.base.cb < @sizeOf(PROCESS_MEMORY_COUNTERS)) return .{};
        return .{
            .working_set = pmc.base.WorkingSetSize,
            .private_working_set = if (pmc.base.cb >= @sizeOf(PROCESS_MEMORY_COUNTERS_EX2)) pmc.PrivateWorkingSetSize else null,
        };
    }

    fn read(h: *anyopaque, request_private: bool) WinMemory {
        var pmc = std.mem.zeroes(PROCESS_MEMORY_COUNTERS_EX2);
        if (request_private and K32GetProcessMemoryInfo(h, &pmc.base, @sizeOf(PROCESS_MEMORY_COUNTERS_EX2)) != 0)
            return fromCounters(&pmc);
        if (K32GetProcessMemoryInfo(h, &pmc.base, @sizeOf(PROCESS_MEMORY_COUNTERS)) == 0) return .{};
        return .{ .working_set = pmc.base.WorkingSetSize };
    }

    fn availableMetric(self: WinMemory) MemoryMetric {
        return if (self.private_working_set != null) .private_working_set else .working_set;
    }

    fn bytes(self: WinMemory, metric: MemoryMetric) ?u64 {
        return switch (metric) {
            .private_working_set => self.private_working_set,
            .working_set => self.working_set,
            else => unreachable,
        };
    }
};

extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) u32;
extern "kernel32" fn GetCurrentProcess() callconv(.winapi) *anyopaque;
extern "kernel32" fn GetModuleHandleA(lpModuleName: [*:0]const u8) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn LoadLibraryA(lpLibFileName: [*:0]const u8) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn GetProcAddress(hModule: *anyopaque, lpProcName: [*:0]const u8) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn CreateToolhelp32Snapshot(dwFlags: u32, th32ProcessID: u32) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn Process32FirstW(hSnapshot: *anyopaque, lppe: *PROCESSENTRY32W) callconv(.winapi) i32;
extern "kernel32" fn Process32NextW(hSnapshot: *anyopaque, lppe: *PROCESSENTRY32W) callconv(.winapi) i32;
extern "kernel32" fn OpenProcess(dwDesiredAccess: u32, bInheritHandle: i32, dwProcessId: u32) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn CloseHandle(hObject: *anyopaque) callconv(.winapi) i32;
extern "kernel32" fn GetProcessTimes(hProcess: *anyopaque, lpCreationTime: *FILETIME, lpExitTime: *FILETIME, lpKernelTime: *FILETIME, lpUserTime: *FILETIME) callconv(.winapi) i32;
extern "kernel32" fn K32GetProcessMemoryInfo(Process: *anyopaque, ppsmemCounters: *PROCESS_MEMORY_COUNTERS, cb: u32) callconv(.winapi) i32;

const FnCreateDXGIFactory1 = *const fn (*const GUID, *?*anyopaque) callconv(.winapi) i32;
const FnD3DKMTQueryStatistics = *const fn (*D3DKMT_QUERYSTATISTICS) callconv(.winapi) i32;

const WinGpuApi = struct {
    create_factory: ?FnCreateDXGIFactory1 = null,
    query_stats: ?FnD3DKMTQueryStatistics = null,
    loaded: bool = false,
};

var win_gpu_api: WinGpuApi = .{};

fn loadWinGpuApi() WinGpuApi {
    if (!win_gpu_api.loaded) {
        if (GetModuleHandleA("dxgi.dll") orelse LoadLibraryA("dxgi.dll")) |dxgi| {
            if (GetProcAddress(dxgi, "CreateDXGIFactory1")) |p| {
                win_gpu_api.create_factory = @ptrCast(@alignCast(p));
            }
        }
        if (GetModuleHandleA("gdi32.dll") orelse LoadLibraryA("gdi32.dll")) |gdi| {
            if (GetProcAddress(gdi, "D3DKMTQueryStatistics")) |p| {
                win_gpu_api.query_stats = @ptrCast(@alignCast(p));
            }
        }
        win_gpu_api.loaded = true;
    }
    return win_gpu_api;
}

fn comRelease(obj: *ComObj) void {
    const Fn = *const fn (*ComObj) callconv(.winapi) u32;
    const f: Fn = @ptrCast(obj.vtbl[2]);
    _ = f(obj);
}

fn readLe(comptime T: type, bytes: []const u8, offset: usize) T {
    return std.mem.readInt(T, bytes[offset..][0..@sizeOf(T)], .little);
}

fn luidKey(luid: LUID) u64 {
    return (@as(u64, @as(u32, @bitCast(luid.HighPart))) << 32) | @as(u64, luid.LowPart);
}

fn fileTimeToNs(ft: FILETIME) u64 {
    const ticks = (@as(u64, ft.dwHighDateTime) << 32) | @as(u64, ft.dwLowDateTime);
    return ticks *| 100;
}

const WinGpuAdapter = struct {
    luid: LUID,
    vendor_id: u32,
    device_id: u32,
    subsys_id: u32,
    revision: u32,
    dedicated_vram_limit: u64,
    nb_segments: u32,
    node_count: u32,
    dedicated_seg_mask: u64,
    device_vram_bytes: u64,
    rt0: i64,
    name: [128]u8 = @splat(0),
    name_len: usize = 0,
};

fn isDuplicateAdapterAlias(a: WinGpuAdapter, b: WinGpuAdapter) bool {
    if (luidKey(a.luid) == luidKey(b.luid)) return true;
    if (a.vendor_id != b.vendor_id or a.device_id != b.device_id or
        a.subsys_id != b.subsys_id or a.revision != b.revision or
        a.dedicated_vram_limit != b.dedicated_vram_limit or
        a.nb_segments != b.nb_segments or a.node_count != b.node_count)
    {
        return false;
    }
    // Windows virtual/indirect display mirrors expose a second LUID backed by the
    // same physical WDDM adapter counters, so node-0 cumulative RunningTime matches
    // within a few milliseconds (50ms tolerance = 500_000 100ns ticks).
    const diff: u64 = if (a.rt0 >= b.rt0) @intCast(a.rt0 - b.rt0) else @intCast(b.rt0 - a.rt0);
    return diff <= 500_000;
}

fn enumWindowsAdapters(a: Allocator, api: WinGpuApi, out: *[16]WinGpuAdapter) usize {
    if (@sizeOf(usize) != 8) return 0;
    const create_factory = api.create_factory orelse return 0;
    const query_stats = api.query_stats orelse return 0;

    var raw_fac: ?*anyopaque = null;
    if (create_factory(&IID_IDXGIFactory1, &raw_fac) < 0) return 0;
    const factory: *ComObj = @ptrCast(@alignCast(raw_fac orelse return 0));
    defer comRelease(factory);

    const FnEnumAdapters1 = *const fn (*ComObj, u32, *?*anyopaque) callconv(.winapi) i32;
    const FnGetDesc1 = *const fn (*ComObj, *DXGI_ADAPTER_DESC1) callconv(.winapi) i32;
    const enum_adapters1: FnEnumAdapters1 = @ptrCast(factory.vtbl[12]);

    var count: usize = 0;
    var idx: u32 = 0;
    while (count < out.len and idx < 32) : (idx += 1) {
        var raw_ad: ?*anyopaque = null;
        if (enum_adapters1(factory, idx, &raw_ad) != 0) break;
        const adapter: *ComObj = @ptrCast(@alignCast(raw_ad orelse break));
        defer comRelease(adapter);

        var desc: DXGI_ADAPTER_DESC1 = std.mem.zeroes(DXGI_ADAPTER_DESC1);
        const get_desc1: FnGetDesc1 = @ptrCast(adapter.vtbl[10]);
        if (get_desc1(adapter, &desc) < 0) continue;
        if ((desc.Flags & DXGI_ADAPTER_FLAG_SOFTWARE) != 0) continue;

        var aq = D3DKMT_QUERYSTATISTICS{
            .Type = D3DKMT_QUERYSTATISTICS_ADAPTER,
            .AdapterLuid = desc.AdapterLuid,
        };
        if (query_stats(&aq) != 0) continue;
        const nb_segments = readLe(u32, &aq.QueryResult, 0);
        const node_count = @min(readLe(u32, &aq.QueryResult, 4), max_gpu_nodes);

        var ded_vram: u64 = 0;
        var shared_vram: u64 = 0;
        var ded_mask: u64 = 0;
        const seg_cap = @min(nb_segments, 64);
        for (0..seg_cap) |si| {
            var sq = D3DKMT_QUERYSTATISTICS{
                .Type = D3DKMT_QUERYSTATISTICS_SEGMENT,
                .AdapterLuid = desc.AdapterLuid,
                .QueryId = @intCast(si),
            };
            if (query_stats(&sq) == 0) {
                const resident = readLe(u64, &sq.QueryResult, 16);
                const aperture = readLe(u32, &sq.QueryResult, 40);
                if (aperture == 0) {
                    ded_vram +|= resident;
                    ded_mask |= (@as(u64, 1) << @intCast(si));
                } else {
                    shared_vram +|= resident;
                }
            }
        }

        var rt0: i64 = 0;
        if (node_count > 0) {
            var nq = D3DKMT_QUERYSTATISTICS{
                .Type = D3DKMT_QUERYSTATISTICS_NODE,
                .AdapterLuid = desc.AdapterLuid,
                .QueryId = 0,
            };
            if (query_stats(&nq) == 0) rt0 = readLe(i64, &nq.QueryResult, 0);
        }

        var cand: WinGpuAdapter = .{
            .luid = desc.AdapterLuid,
            .vendor_id = desc.VendorId,
            .device_id = desc.DeviceId,
            .subsys_id = desc.SubSysId,
            .revision = desc.Revision,
            .dedicated_vram_limit = @intCast(desc.DedicatedVideoMemory),
            .nb_segments = seg_cap,
            .node_count = node_count,
            .dedicated_seg_mask = ded_mask,
            .device_vram_bytes = if (ded_vram > 0) ded_vram else shared_vram,
            .rt0 = rt0,
        };
        const wlen = std.mem.indexOfScalar(u16, &desc.Description, 0) orelse desc.Description.len;
        if (std.unicode.utf16LeToUtf8Alloc(a, desc.Description[0..wlen]) catch null) |utf8| {
            defer a.free(utf8);
            const trimmed = std.mem.trim(u8, utf8, " \t\r\n");
            const cn = @min(trimmed.len, cand.name.len);
            @memcpy(cand.name[0..cn], trimmed[0..cn]);
            cand.name_len = cn;
        }

        var dup = false;
        for (out[0..count]) |existing| {
            if (isDuplicateAdapterAlias(existing, cand)) {
                dup = true;
                break;
            }
        }
        if (dup) continue;
        out[count] = cand;
        count += 1;
    }
    return count;
}

fn queryWinProcAdapterGpu(query_stats: FnD3DKMTQueryStatistics, ad: WinGpuAdapter, h_proc: *anyopaque) ?struct { gpu_ns: u64, vram_bytes: u64 } {
    var pa = D3DKMT_QUERYSTATISTICS{
        .Type = D3DKMT_QUERYSTATISTICS_PROCESS_ADAPTER,
        .AdapterLuid = ad.luid,
        .hProcess = h_proc,
    };
    if (query_stats(&pa) != 0) return null;

    var gpu_ns: u64 = 0;
    for (0..ad.node_count) |ni| {
        var pn = D3DKMT_QUERYSTATISTICS{
            .Type = D3DKMT_QUERYSTATISTICS_PROCESS_NODE,
            .AdapterLuid = ad.luid,
            .hProcess = h_proc,
            .QueryId = @intCast(ni),
        };
        if (query_stats(&pn) == 0) {
            const rt = readLe(i64, &pn.QueryResult, 0);
            if (rt > 0) gpu_ns +|= @as(u64, @intCast(rt)) *| 100;
        }
    }

    // Prefer WDDM 2.1+ ProcessSegmentGroup (0 = LOCAL dedicated VRAM, 1 = NON_LOCAL shared),
    // falling back to ProcessSegment summation on older drivers.
    var vram: u64 = 0;
    var pg_local = D3DKMT_QUERYSTATISTICS{
        .Type = D3DKMT_QUERYSTATISTICS_PROCESS_SEGMENT_GROUP,
        .AdapterLuid = ad.luid,
        .hProcess = h_proc,
        .QueryId = 0,
    };
    if (query_stats(&pg_local) == 0) {
        vram = readLe(u64, &pg_local.QueryResult, 16);
        if (vram == 0) {
            var pg_shared = D3DKMT_QUERYSTATISTICS{
                .Type = D3DKMT_QUERYSTATISTICS_PROCESS_SEGMENT_GROUP,
                .AdapterLuid = ad.luid,
                .hProcess = h_proc,
                .QueryId = 1,
            };
            if (query_stats(&pg_shared) == 0) {
                vram = readLe(u64, &pg_shared.QueryResult, 16);
            }
        }
    } else {
        var ded: u64 = 0;
        var shared: u64 = 0;
        for (0..ad.nb_segments) |si| {
            var ps = D3DKMT_QUERYSTATISTICS{
                .Type = D3DKMT_QUERYSTATISTICS_PROCESS_SEGMENT,
                .AdapterLuid = ad.luid,
                .hProcess = h_proc,
                .QueryId = @intCast(si),
            };
            if (query_stats(&ps) == 0) {
                const com = readLe(u64, &ps.QueryResult, 0);
                if ((ad.dedicated_seg_mask & (@as(u64, 1) << @intCast(si))) != 0) {
                    ded +|= com;
                } else {
                    shared +|= com;
                }
            }
        }
        vram = if (ded > 0) ded else shared;
    }

    return .{ .gpu_ns = gpu_ns, .vram_bytes = vram };
}

fn collectWindows(a: Allocator, gui_pid: u32, daemon_pid: ?u32, out_dev_gpu: *DeviceGpuNodes) !Snapshot {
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

    const gui_ppid = for (nodes.items) |node| {
        if (node.pid == gui_pid) break node.ppid;
    } else 0;
    if (gui_ppid > 1) {
        for (nodes.items) |*node| {
            if (node.pid != gui_ppid) continue;
            if (isLauncherName(node.name[0..node.name_len])) node.selected = true;
            break;
        }
    }
    try selectDescendants(a, nodes.items);

    const gpu_api = loadWinGpuApi();
    var adapters: [16]WinGpuAdapter = undefined;
    const adapter_count = enumWindowsAdapters(a, gpu_api, &adapters);
    var primary_idx: ?usize = null;
    var primary_self_vram: u64 = 0;

    var out: std.ArrayList(ProcessInfo) = .empty;
    errdefer {
        for (out.items) |*p| p.deinit(a);
        out.deinit(a);
    }
    const PROCESS_QUERY_INFORMATION: u32 = 0x0400;
    const PROCESS_QUERY_LIMITED_INFORMATION: u32 = 0x1000;
    // Choose once using our own handle. A failed child query must never
    // substitute shared pages into a private working set total.
    const gui_mem = WinMemory.read(GetCurrentProcess(), true);
    const memory_metric = gui_mem.availableMetric();
    for (nodes.items) |n| {
        if (!n.selected) continue;
        const comm = n.name[0..n.name_len];
        const cls = classifyProcess(n.pid, gui_pid, daemon_pid, comm, comm);
        var mem: WinMemory = .{};
        var cpu_ns: ?u64 = null;
        var gpu_ns: u64 = 0;
        var gpu_mem: u64 = 0;
        var has_gpu = false;

        const own_handle = n.pid != gui_pid;
        const proc_h: ?*anyopaque = if (!own_handle)
            GetCurrentProcess()
        else
            OpenProcess(PROCESS_QUERY_INFORMATION, 0, n.pid) orelse
                OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, n.pid);

        if (proc_h) |h| {
            defer if (own_handle) {
                _ = CloseHandle(h);
            };
            var ct: FILETIME = undefined;
            var et: FILETIME = undefined;
            var kt: FILETIME = undefined;
            var ut: FILETIME = undefined;
            if (GetProcessTimes(h, &ct, &et, &kt, &ut) != 0) {
                cpu_ns = fileTimeToNs(kt) +| fileTimeToNs(ut);
            }
            mem = if (own_handle) WinMemory.read(h, memory_metric == .private_working_set) else gui_mem;
            if (gpu_api.query_stats) |query_stats| {
                for (adapters[0..adapter_count], 0..) |ad, ai| {
                    if (queryWinProcAdapterGpu(query_stats, ad, h)) |pg| {
                        has_gpu = true;
                        gpu_ns +|= pg.gpu_ns;
                        gpu_mem +|= pg.vram_bytes;
                        if (n.pid == gui_pid and (primary_idx == null or pg.vram_bytes > primary_self_vram)) {
                            primary_idx = ai;
                            primary_self_vram = pg.vram_bytes;
                        }
                    }
                }
            }
        }

        try out.append(a, .{
            .pid = n.pid,
            .ppid = n.ppid,
            .role = cls.role,
            .name = try a.dupe(u8, if (comm.len > 0) comm else cls.label),
            .label = try a.dupe(u8, cls.label),
            .cmdline = try a.dupe(u8, comm),
            .memory_bytes = mem.bytes(memory_metric),
            .resident_bytes = mem.working_set,
            .cpu_time_ns = cpu_ns,
            .gpu_time_ns = gpu_ns,
            .gpu_mem_bytes = gpu_mem,
            .has_gpu = has_gpu,
        });
    }

    var gpu_name: []u8 = &.{};
    errdefer if (gpu_name.len > 0) a.free(gpu_name);
    var dev_vram: u64 = 0;
    if (adapter_count > 0) {
        const ad = adapters[primary_idx orelse 0];
        if (ad.name_len > 0) gpu_name = try a.dupe(u8, ad.name[0..ad.name_len]);
        dev_vram = ad.device_vram_bytes;
        if (gpu_api.query_stats) |query_stats| {
            out_dev_gpu.adapter_luid = luidKey(ad.luid);
            out_dev_gpu.node_count = @intCast(@min(ad.node_count, max_gpu_nodes));
            for (0..out_dev_gpu.node_count) |ni| {
                var nq = D3DKMT_QUERYSTATISTICS{
                    .Type = D3DKMT_QUERYSTATISTICS_NODE,
                    .AdapterLuid = ad.luid,
                    .QueryId = @intCast(ni),
                };
                if (query_stats(&nq) == 0) {
                    const rt = readLe(i64, &nq.QueryResult, 0);
                    out_dev_gpu.running_ns[ni] = if (rt > 0) @as(u64, @intCast(rt)) *| 100 else 0;
                }
            }
        }
    }

    return .{
        .memory_metric = memory_metric,
        .device_gpu_name = gpu_name,
        .device_gpu_mem_bytes = dev_vram,
        .processes = try out.toOwnedSlice(a),
    };
}

fn collectRaw(a: Allocator, gui_pid: u32, daemon_pid: ?u32, out_dev_gpu: *DeviceGpuNodes) !Snapshot {
    return switch (builtin.os.tag) {
        .macos => collectMacos(a, gui_pid, daemon_pid),
        .linux => collectLinux(a, gui_pid, daemon_pid),
        .windows => collectWindows(a, gui_pid, daemon_pid, out_dev_gpu),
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
    try std.testing.expectEqual(Role.launcher, classifyProcess(99, 100, 200, "kephal", "kephal").role);
    const git = classifyProcess(72411, 71967, 72038, "kephal", "git for-each-ref --format=...");
    try std.testing.expectEqual(Role.child, git.role);
    try std.testing.expectEqualStrings("git", git.label);
    try std.testing.expectEqual(Role.usage, classifyProcess(307, 100, 200, "agy", "agy usage --json").role);
    try std.testing.expectEqualStrings("AGY ACP", classifyProcess(308, 100, 200, "agy", "agy acp").label);
}

test "Linux rollup reads only the exact Pss field in KiB and preserves a measured zero" {
    const t = std.testing;
    const raw =
        \\00123000-7ffe0000 ---p 00000000 00:00 0 [rollup]
        \\Rss:               120000 kB
        \\Pss_Dirty:           2000 kB
        \\Pss:                61440 kB
        \\Pss_File:            1000 kB
        \\SwapPss:               24 kB
    ;
    try t.expectEqual(@as(?u64, 60 << 20), parseLinuxPss(raw));
    try t.expectEqual(@as(?u64, 0), parseLinuxPss("Pss:\t0 kB\n"));
    for ([_][]const u8{
        "",        "Rss: 42 kB\nPss_Anon: 25 kB\nSwapPss: 2 kB", "Pss: -1 kB",
        "Pss: 40", "Pss: 12 MB",                                 "Pss: 18446744073709551615 kB",
    }) |bad| try t.expect(parseLinuxPss(bad) == null);
}

test "macOS keeps a single memory metric across footprint, task-only and unreadable processes" {
    const t = std.testing;
    var rows = std.mem.zeroes([4]MacProcSample);
    for (&rows, 0..) |*row, i| {
        row.pid = @intCast(10 + i);
        row.has_identity = 1;
    }
    rows[0].has_usage = 1;
    rows[0].resident_bytes = 80 << 20;
    rows[0].footprint_bytes = 42 << 20;
    rows[1].has_usage = 1;
    rows[1].resident_bytes = 70 << 20;
    rows[1].footprint_bytes = 30 << 20;
    rows[2].has_usage = 1;
    rows[2].resident_bytes = 100 << 20;

    const gpu = std.mem.zeroes(MacGpuDeviceInfo);
    var primary = try macSnapshot(t.allocator, &rows, gpu, 11, null);
    defer primary.deinit(t.allocator);
    try t.expectEqual(MemoryMetric.physical_footprint, primary.memory_metric);
    try t.expectEqual(@as(?u64, 42 << 20), primary.processes[0].memory_bytes);
    try t.expectEqual(@as(?u64, 70 << 20), primary.processes[1].resident_bytes);
    try t.expect(primary.processes[2].memory_bytes == null);
    try t.expectEqual(@as(?u64, 100 << 20), primary.processes[2].resident_bytes);
    try t.expect(primary.processes[3].resident_bytes == null);
    try t.expectEqual(@as(?u64, 0), primary.processes[2].cpu_time_ns);
    try t.expect(primary.processes[3].cpu_time_ns == null);

    rows[1].footprint_bytes = 0;
    var fallback = try macSnapshot(t.allocator, &rows, gpu, 11, null);
    defer fallback.deinit(t.allocator);
    try t.expectEqual(MemoryMetric.rss, fallback.memory_metric);
    try t.expectEqual(@as(?u64, 80 << 20), fallback.processes[0].memory_bytes);
    try t.expectEqual(@as(?u64, 100 << 20), fallback.processes[2].memory_bytes);
    try t.expect(fallback.processes[3].memory_bytes == null);
}

test "Windows memory excludes shared pages and commit, including a zero private working set" {
    const t = std.testing;
    var counters = std.mem.zeroes(PROCESS_MEMORY_COUNTERS_EX2);
    counters.base.cb = @sizeOf(PROCESS_MEMORY_COUNTERS_EX2);
    counters.base.WorkingSetSize = 145 << 20;
    counters.PrivateUsage = 141 << 20;
    counters.PrivateWorkingSetSize = 57 << 20;
    counters.SharedCommitUsage = 30 << 20;
    const gui = WinMemory.fromCounters(&counters);
    const metric = gui.availableMetric();
    try t.expectEqual(MemoryMetric.private_working_set, metric);
    try t.expectEqual(@as(?u64, 57 << 20), gui.bytes(metric));
    try t.expectEqual(@as(u64, 145 << 20), gui.working_set.?);

    counters.PrivateWorkingSetSize = 0;
    const child = WinMemory.fromCounters(&counters);
    try t.expectEqual(metric, child.availableMetric());
    try t.expectEqual(@as(?u64, 0), child.bytes(metric));
}

test "Windows legacy counters only contribute to a full working set snapshot" {
    const t = std.testing;
    var counters = std.mem.zeroes(PROCESS_MEMORY_COUNTERS_EX2);
    counters.base.WorkingSetSize = 32 << 20;
    counters.PrivateWorkingSetSize = 17 << 20;
    for ([_]u32{ @sizeOf(PROCESS_MEMORY_COUNTERS), @offsetOf(PROCESS_MEMORY_COUNTERS_EX2, "PrivateWorkingSetSize") }) |size| {
        counters.base.cb = size;
        const legacy = WinMemory.fromCounters(&counters);
        try t.expectEqual(MemoryMetric.working_set, legacy.availableMetric());
        try t.expectEqual(@as(?u64, 32 << 20), legacy.bytes(.working_set));
        try t.expect(legacy.bytes(.private_working_set) == null);
    }
    counters.base.cb = 0;
    const missing = WinMemory.fromCounters(&counters);
    try t.expect(missing.bytes(.working_set) == null);
    try t.expect(missing.bytes(.private_working_set) == null);
}

test "macOS GPU metadata is optional and the snapshot owns a reported device name" {
    const t = std.testing;
    var gpu = std.mem.zeroes(MacGpuDeviceInfo);
    gpu.utilization_pct = -1;
    var missing = try macSnapshot(t.allocator, &.{}, gpu, 1, null);
    defer missing.deinit(t.allocator);
    try t.expectEqualStrings("", missing.device_gpu_name);
    try t.expect(missing.device_gpu_percent == null);
    try t.expectEqual(0, missing.device_gpu_mem_bytes);

    const model = "Apple GPU";
    @memcpy(gpu.name[0..model.len], model);
    gpu.utilization_pct = 0;
    gpu.in_use_mem_bytes = 64 << 20;
    var idle = try macSnapshot(t.allocator, &.{}, gpu, 1, null);
    defer idle.deinit(t.allocator);
    @memset(&gpu.name, 0);
    try t.expectEqualStrings(model, idle.device_gpu_name);
    try t.expectEqual(@as(?f32, 0), idle.device_gpu_percent);
    try t.expectEqual(64 << 20, idle.device_gpu_mem_bytes);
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
    var total: u64 = 0;
    for (first.processes, 0..) |proc, index| {
        for (first.processes[0..index]) |other| try std.testing.expect(other.pid != proc.pid);
        total +|= proc.memory_bytes orelse 0;
        if (proc.pid == self_pid) {
            found_self = true;
            try std.testing.expectEqual(Role.gui, proc.role);
            const bytes = proc.memory_bytes orelse return error.MissingMemorySample;
            try std.testing.expect(bytes > 0);
            try std.testing.expectEqual(proc.gpu_mem_bytes, first.self_gpu_mem_bytes);
            const resident = proc.resident_bytes orelse return error.MissingResidentSize;
            switch (first.memory_metric) {
                .private_working_set => try std.testing.expect(builtin.os.tag == .windows and bytes <= resident),
                .working_set, .rss => try std.testing.expectEqual(resident, bytes),
                .physical_footprint => try std.testing.expect(builtin.os.tag == .macos),
                .pss => try std.testing.expect(builtin.os.tag == .linux),
                .platform_default => return error.MissingMemoryMetric,
            }
        }
    }
    try std.testing.expect(found_self);
    try std.testing.expectEqual(total, first.total_memory_bytes.?);
    // IOAccelerator may expose no model on a virtual Mac. Its absence
    // must not suppress process memory or CPU sampling.
    if (builtin.os.tag == .macos) try std.testing.expect(std.unicode.utf8ValidateSlice(first.device_gpu_name));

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
    if (builtin.os.tag == .macos) {
        try std.testing.expectEqualStrings(first.device_gpu_name, second.device_gpu_name);
    }
    if (builtin.os.tag == .windows and first.device_gpu_name.len > 0) {
        try std.testing.expectEqualStrings(first.device_gpu_name, second.device_gpu_name);
        try std.testing.expect(second.device_gpu_percent != null);
        try std.testing.expect(second.device_gpu_percent.? >= 0 and second.device_gpu_percent.? <= 100.0);
    }
}

test "Windows adapter alias deduplication rejects virtual display duplicates while keeping distinct GPUs" {
    const base = WinGpuAdapter{
        .luid = .{ .LowPart = 69930, .HighPart = 0 },
        .vendor_id = 0x10de,
        .device_id = 0x2f04,
        .subsys_id = 0x15017377,
        .revision = 0xa1,
        .dedicated_vram_limit = 12 * 1024 * 1024 * 1024,
        .nb_segments = 3,
        .node_count = 14,
        .dedicated_seg_mask = 0b10,
        .device_vram_bytes = 7 * 1024 * 1024 * 1024,
        .rt0 = 89_214_291_115,
    };
    var alias = base;
    alias.luid.LowPart = 133852;
    alias.rt0 = base.rt0 + 2_123;
    try std.testing.expect(isDuplicateAdapterAlias(base, alias));

    var second_card = base;
    second_card.luid.LowPart = 200001;
    second_card.rt0 = 12_000_000;
    try std.testing.expect(!isDuplicateAdapterAlias(base, second_card));

    var igpu = base;
    igpu.luid.LowPart = 83691;
    igpu.vendor_id = 0x1002;
    igpu.device_id = 0x13c0;
    try std.testing.expect(!isDuplicateAdapterAlias(base, igpu));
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
