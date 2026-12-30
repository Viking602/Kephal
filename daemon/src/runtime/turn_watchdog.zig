//! Unified Post-Reply Turn Stall Watchdog for all 6 Kephal live agent runtimes
//! (`agy`, `codex`, `claude`, `opencode`, `pi`, `dim`).
//!
//! Problem solved:
//!   An agent runtime can finish streaming its final reply text and then hang forever
//!   waiting on an orphaned non-daemon background shell command (e.g., `rg` without a
//!   path blocking on non-TTY pipe stdin), a wedged post-turn hook, or a dropped
//!   terminal protocol frame (`session/prompt`, `turn/completed`, `result`,
//!   `session.execution.succeeded`, `agent_end`, `turn/end`).
//!
//! Safeguards for active work:
//!   1. Only activates after the agent has already streamed assistant reply text
//!      (`last_phase == .assistant_reply`, `reply_bytes > 0`) with no subsequent
//!      new tool start or reasoning step.
//!   2. Never activates while any non-command tool (subagent, schedule timer, MCP,
//!      file op, ask_user), pending approval/ask card, Kephal delegated subagent,
//!      or mid-turn steer is active.
//!   3. Samples descendant OS process trees without spawning subprocesses (Win32
//!      Toolhelp32 + GetProcessTimes, Linux `/proc`, macOS `proc_listchildpids` +
//!      `proc_pid_rusage`): any child spawn/exit or >=50ms CPU progress resets the
//!      silence timer, including work spread across multiple polling intervals.
//!   4. For AGY, additionally tails `transcript.jsonl` (replacing the former
//!      usage-only tailer): requires the latest step to be a no-tool
//!      `PLANNER_RESPONSE DONE` with zero non-command background tasks (`schedule` /
//!      subagents), and checks active `task-*.log` size & mtime for growth.
//!   5. Progressive hybrid UX:
//!      - Interactive human turns: first publishes a native Kephal interactive card
//!        (`item/tool/requestUserInput`) offering "Finish turn & keep reply" or
//!        "Keep waiting" (which suppresses auto-settle for this reply). If the
//!        runtime wakes up on its own, the card is auto-dismissed immediately.
//!      - Unattended turns (Bot / DAG / subagent) or after the interactive grace
//!        period expires with zero progress across every signal: sends the runtime's
//!        graceful interrupt/cancel signal (falling back to process-tree termination
//!        if wedged), marks lingering hung tools `interrupted`, emits a visible
//!        `diagnostic` warning banner, and settles the turn cleanly as `completed`.
const std = @import("std");
const agy_transcript = @import("agy_transcript.zig");
const builtin = @import("builtin");
const shared = @import("shared");
const core = @import("core.zig");
const thread_lock = @import("thread_lock.zig");
const warm_pool = @import("warm_pool.zig");
const Allocator = std.mem.Allocator;

pub const default_poll_interval_ms: i64 = 2_000;
// Quiet commands can spend minutes waiting on builds, networks, or timers.
pub const default_cmd_prompt_ms: i64 = 5 * 60_000;
pub const default_no_tool_prompt_ms: i64 = 90_000;
pub const default_grace_ms: i64 = 2 * 60_000;
pub const default_no_tool_grace_ms: i64 = 90_000;
pub const default_cancel_wait_ms: i64 = 3_000;

pub const WatchdogConfig = struct {
    disabled: bool = false,
    poll_interval_ms: i64 = default_poll_interval_ms,
    cmd_prompt_ms: i64 = default_cmd_prompt_ms,
    no_tool_prompt_ms: i64 = default_no_tool_prompt_ms,
    grace_ms: i64 = default_grace_ms,
    no_tool_grace_ms: i64 = default_no_tool_grace_ms,
    cancel_wait_ms: i64 = default_cancel_wait_ms,

    pub fn fromEnv(a: Allocator) WatchdogConfig {
        var cfg: WatchdogConfig = .{};
        if (readEnvFlag(a, "KEPHAL_TURN_WATCHDOG_DISABLE") or readEnvFlag(a, "KEPHAL_AGY_WATCHDOG_DISABLE")) {
            cfg.disabled = true;
            return cfg;
        }
        if (readEnvInt(a, "KEPHAL_TURN_WATCHDOG_POLL_MS") orelse readEnvInt(a, "KEPHAL_AGY_WATCHDOG_POLL_MS")) |v| {
            cfg.poll_interval_ms = std.math.clamp(v, 20, 60_000);
        }
        if (readEnvInt(a, "KEPHAL_TURN_WATCHDOG_PROMPT_MS") orelse readEnvInt(a, "KEPHAL_AGY_WATCHDOG_PROMPT_MS")) |v| {
            cfg.cmd_prompt_ms = std.math.clamp(v, 50, 3_600_000);
        }
        if (readEnvInt(a, "KEPHAL_TURN_WATCHDOG_NO_TOOL_PROMPT_MS")) |v| {
            cfg.no_tool_prompt_ms = std.math.clamp(v, 50, 3_600_000);
        }
        if (readEnvInt(a, "KEPHAL_TURN_WATCHDOG_GRACE_MS") orelse readEnvInt(a, "KEPHAL_AGY_WATCHDOG_GRACE_MS")) |v| {
            cfg.grace_ms = std.math.clamp(v, 50, 3_600_000);
            cfg.no_tool_grace_ms = cfg.grace_ms;
        }
        if (readEnvInt(a, "KEPHAL_TURN_WATCHDOG_CANCEL_WAIT_MS") orelse readEnvInt(a, "KEPHAL_AGY_WATCHDOG_CANCEL_WAIT_MS")) |v| {
            cfg.cancel_wait_ms = std.math.clamp(v, 50, 30_000);
        }
        return cfg;
    }
};

fn readEnvAlloc(a: Allocator, name: []const u8) ?[]u8 {
    if (builtin.os.tag == .windows) {
        const wname = std.unicode.utf8ToUtf16LeAllocZ(a, name) catch return null;
        defer a.free(wname);
        var buf: [256]u16 = undefined;
        const n = WinProcApi.GetEnvironmentVariableW(wname.ptr, &buf, buf.len);
        if (n == 0 or n >= buf.len) return null;
        return std.unicode.utf16LeToUtf8Alloc(a, buf[0..n]) catch null;
    } else {
        const cname = a.dupeSentinel(u8, name, 0) catch return null;
        defer a.free(cname);
        const val = std.c.getenv(cname.ptr) orelse return null;
        return a.dupe(u8, std.mem.span(val)) catch null;
    }
}

fn readEnvFlag(a: Allocator, name: []const u8) bool {
    const val = readEnvAlloc(a, name) orelse return false;
    defer a.free(val);
    const trimmed = std.mem.trim(u8, val, " \t\r\n");
    return std.mem.eql(u8, trimmed, "1") or std.ascii.eqlIgnoreCase(trimmed, "true") or std.ascii.eqlIgnoreCase(trimmed, "yes");
}

fn readEnvInt(a: Allocator, name: []const u8) ?i64 {
    const val = readEnvAlloc(a, name) orelse return null;
    defer a.free(val);
    return std.fmt.parseInt(i64, std.mem.trim(u8, val, " \t\r\n"), 10) catch null;
}

/// Classify whether a tool title / name represents a shell / command execution tool
/// across all 6 Kephal runtimes (`run_command`, `Bash`, `Shell`, `exec_command`, etc.).
/// Non-command tools (`schedule`, `invoke_subagent`, `Task`, `Agent`, MCP tools, etc.)
/// return `false` and block stall settlement while open.
pub fn isCommandToolTitle(raw_title: []const u8) bool {
    const trimmed = std.mem.trim(u8, raw_title, " \t\r\n");
    if (trimmed.len == 0) return false;
    // Split optional "prefix · detail" or "prefix: detail" header produced by adapters.
    var head = trimmed;
    if (std.mem.indexOf(u8, head, " \xc2\xb7 ")) |idx| {
        head = std.mem.trim(u8, head[0..idx], " \t");
    } else if (std.mem.indexOfScalar(u8, head, ':')) |idx| {
        head = std.mem.trim(u8, head[0..idx], " \t");
    }
    const exact = [_][]const u8{
        "run_command",
        "shell",
        "bash",
        "exec_command",
        "command",
        "execute",
        "terminal",
        "powershell",
        "pwsh",
        "cmd",
        "sh",
        "zsh",
        "exec",
        "local_shell",
        "shell_command",
        "commandexecution",
        "command_execution",
    };
    for (exact) |name| {
        if (std.ascii.eqlIgnoreCase(head, name)) return true;
    }
    return false;
}

pub const OpenToolsSummary = struct {
    command_count: usize = 0,
    other_count: usize = 0,
    sample_command: []const u8 = "",
};

// ---------------------------------------------------------------------------
// Cross-platform zero-fork descendant OS process tree CPU/PID sampler
// ---------------------------------------------------------------------------

pub const ProcTreeSample = struct {
    available: bool = false,
    descendant_count: usize = 0,
    pid_hash: u64 = 0,
    cpu_units: u64 = 0,
    /// Minimum increase in `cpu_units` considered genuine active CPU work (~50ms).
    min_active_delta: u64 = 1,
};

pub fn hasProcTreeActivity(prev: ProcTreeSample, curr: ProcTreeSample) bool {
    if (!prev.available or !curr.available) return false;
    if (prev.descendant_count != curr.descendant_count or prev.pid_hash != curr.pid_hash) return true;
    if (curr.cpu_units > prev.cpu_units and (curr.cpu_units - prev.cpu_units) >= curr.min_active_delta) return true;
    return false;
}

/// Retain the baseline across small CPU increments. Comparing only adjacent
/// samples loses all progress from processes using less than 50ms per poll.
fn observeProcesses(baseline: *ProcTreeSample, sample: ProcTreeSample) bool {
    const active = hasProcTreeActivity(baseline.*, sample);
    if (active or !baseline.available or !sample.available or sample.cpu_units < baseline.cpu_units)
        baseline.* = sample;
    return active;
}

fn mixPidHash(acc: u64, pid: u64, start_tag: u64) u64 {
    var x = pid *% 0x9e3779b97f4a7c15 ^ (start_tag *% 0xbf58476d1ce4e5b9);
    x ^= x >> 30;
    x *%= 0x94d049bb133111eb;
    x ^= x >> 31;
    // Addition is order-independent across snapshots.
    return acc +% x;
}

const WinProcApi = if (builtin.os.tag == .windows) struct {
    const TH32CS_SNAPPROCESS: u32 = 0x0000_0002;
    const PROCESS_QUERY_LIMITED_INFORMATION: u32 = 0x1000;
    const INVALID_HANDLE: usize = std.math.maxInt(usize);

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

    const FILETIME = extern struct {
        dwLowDateTime: u32,
        dwHighDateTime: u32,

        fn toU64(self: @This()) u64 {
            return (@as(u64, self.dwHighDateTime) << 32) | self.dwLowDateTime;
        }
    };

    extern "kernel32" fn GetEnvironmentVariableW(lpName: [*:0]const u16, lpBuffer: [*]u16, nSize: u32) callconv(.winapi) u32;
    extern "kernel32" fn GetProcessId(Process: std.os.windows.HANDLE) callconv(.winapi) u32;
    extern "kernel32" fn CreateToolhelp32Snapshot(dwFlags: u32, th32ProcessID: u32) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn Process32FirstW(hSnapshot: *anyopaque, lppe: *PROCESSENTRY32W) callconv(.winapi) i32;
    extern "kernel32" fn Process32NextW(hSnapshot: *anyopaque, lppe: *PROCESSENTRY32W) callconv(.winapi) i32;
    extern "kernel32" fn OpenProcess(dwDesiredAccess: u32, bInheritHandle: i32, dwProcessId: u32) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn GetProcessTimes(hProcess: *anyopaque, lpCreationTime: *FILETIME, lpExitTime: *FILETIME, lpKernelTime: *FILETIME, lpUserTime: *FILETIME) callconv(.winapi) i32;
    extern "kernel32" fn CloseHandle(hObject: *anyopaque) callconv(.winapi) i32;
} else struct {};

const MacProcApi = if (builtin.os.tag == .macos) struct {
    const RUSAGE_INFO_V0: c_int = 0;

    // Frozen XNU ABI (`bsd/sys/resource.h`, sizeof == 96).
    const RusageInfoV0 = extern struct {
        ri_uuid: [16]u8 = @splat(0),
        ri_user_time: u64 = 0,
        ri_system_time: u64 = 0,
        ri_pkg_idle_wkups: u64 = 0,
        ri_interrupt_wkups: u64 = 0,
        ri_pageins: u64 = 0,
        ri_wired_size: u64 = 0,
        ri_resident_size: u64 = 0,
        ri_phys_footprint: u64 = 0,
        ri_proc_start_abstime: u64 = 0,
        ri_proc_exit_abstime: u64 = 0,
    };

    comptime {
        if (@sizeOf(RusageInfoV0) != 96) @compileError("rusage_info_v0 ABI size mismatch");
    }

    extern "c" fn proc_listchildpids(ppid: c_int, buffer: ?*anyopaque, buffersize: c_int) c_int;
    extern "c" fn proc_pid_rusage(pid: c_int, flavor: c_int, buffer: *anyopaque) c_int;
} else struct {};

pub fn sampleDescendantProcessTree(child_id: std.process.Child.Id) ProcTreeSample {
    if (builtin.os.tag == .windows) {
        return sampleWindowsDescendants(child_id);
    } else if (builtin.os.tag == .linux) {
        return sampleLinuxDescendants(child_id);
    } else if (builtin.os.tag == .macos) {
        return sampleMacosDescendants(child_id);
    }
    return .{};
}

fn sampleWindowsDescendants(child_handle: std.process.Child.Id) ProcTreeSample {
    if (builtin.os.tag != .windows) return .{};
    const root_pid = WinProcApi.GetProcessId(child_handle);
    if (root_pid == 0) return .{};

    const snap = WinProcApi.CreateToolhelp32Snapshot(WinProcApi.TH32CS_SNAPPROCESS, 0) orelse return .{};
    if (@intFromPtr(snap) == WinProcApi.INVALID_HANDLE) return .{};
    defer _ = WinProcApi.CloseHandle(snap);

    const Proc = struct { pid: u32, ppid: u32, depth: u8 = 0 };
    const a = std.heap.page_allocator;
    var procs: std.ArrayListUnmanaged(Proc) = .empty;
    defer procs.deinit(a);

    var pe: WinProcApi.PROCESSENTRY32W = std.mem.zeroes(WinProcApi.PROCESSENTRY32W);
    pe.dwSize = @sizeOf(WinProcApi.PROCESSENTRY32W);
    var ok = WinProcApi.Process32FirstW(snap, &pe);
    while (ok != 0) : (ok = WinProcApi.Process32NextW(snap, &pe)) {
        procs.append(a, .{
            .pid = pe.th32ProcessID,
            .ppid = pe.th32ParentProcessID,
            .depth = if (pe.th32ProcessID == root_pid) 1 else 0,
        }) catch break;
    }

    var cur_depth: u8 = 1;
    while (cur_depth < 16) : (cur_depth += 1) {
        var expanded = false;
        for (procs.items) |*p| {
            if (p.depth != 0 or p.ppid == 0) continue;
            for (procs.items) |parent| {
                if (parent.pid == p.ppid and parent.depth == cur_depth) {
                    p.depth = cur_depth + 1;
                    expanded = true;
                    break;
                }
            }
        }
        if (!expanded) break;
    }

    var out: ProcTreeSample = .{
        .available = true,
        .min_active_delta = 500_000, // 50ms in 100ns FILETIME ticks
    };
    for (procs.items) |p| {
        if (p.depth <= 1) continue;
        out.descendant_count += 1;
        var start_tag: u64 = 0;
        if (WinProcApi.OpenProcess(WinProcApi.PROCESS_QUERY_LIMITED_INFORMATION, 0, p.pid)) |h| {
            defer _ = WinProcApi.CloseHandle(h);
            var ct: WinProcApi.FILETIME = undefined;
            var et: WinProcApi.FILETIME = undefined;
            var kt: WinProcApi.FILETIME = undefined;
            var ut: WinProcApi.FILETIME = undefined;
            if (WinProcApi.GetProcessTimes(h, &ct, &et, &kt, &ut) != 0) {
                start_tag = ct.toU64();
                out.cpu_units +|= kt.toU64() +| ut.toU64();
            }
        }
        out.pid_hash = mixPidHash(out.pid_hash, p.pid, start_tag);
    }
    return out;
}

fn sampleLinuxDescendants(child_pid: std.process.Child.Id) ProcTreeSample {
    if (builtin.os.tag != .linux) return .{};
    if (child_pid <= 0) return .{};
    const root_pid: i32 = @intCast(child_pid);

    const io = std.Io.Threaded.global_single_threaded.io();
    var proc_dir = std.Io.Dir.cwd().openDir(io, "/proc", .{ .iterate = true }) catch return .{};
    defer proc_dir.close(io);

    const Proc = struct { pid: i32, ppid: i32, cpu: u64, start: u64, depth: u8 = 0 };
    const a = std.heap.page_allocator;
    var procs: std.ArrayListUnmanaged(Proc) = .empty;
    defer procs.deinit(a);

    var it = proc_dir.iterate();
    while (it.next(io) catch null) |ent| {
        if (ent.kind != .directory) continue;
        const pid = std.fmt.parseInt(i32, ent.name, 10) catch continue;
        if (pid <= 0) continue;
        var path_buf: [64]u8 = undefined;
        const path = std.fmt.bufPrint(&path_buf, "/proc/{d}/stat", .{pid}) catch continue;
        const f = std.Io.Dir.cwd().openFile(io, path, .{}) catch continue;
        defer f.close(io);
        var raw: [1024]u8 = undefined;
        const got = f.readPositionalAll(io, &raw, 0) catch continue;
        const parsed = parseLinuxProcStat(raw[0..got]) orelse continue;
        procs.append(a, .{
            .pid = pid,
            .ppid = parsed.ppid,
            .cpu = parsed.cpu_ticks,
            .start = parsed.start_time,
            .depth = if (pid == root_pid) 1 else 0,
        }) catch break;
    }

    var cur_depth: u8 = 1;
    while (cur_depth < 16) : (cur_depth += 1) {
        var expanded = false;
        for (procs.items) |*p| {
            if (p.depth != 0 or p.ppid <= 0) continue;
            for (procs.items) |parent| {
                if (parent.pid == p.ppid and parent.depth == cur_depth) {
                    p.depth = cur_depth + 1;
                    expanded = true;
                    break;
                }
            }
        }
        if (!expanded) break;
    }

    var out: ProcTreeSample = .{
        .available = true,
        .min_active_delta = 5, // ~50ms at standard 100 Hz USER_HZ
    };
    for (procs.items) |p| {
        if (p.depth <= 1) continue;
        out.descendant_count += 1;
        out.cpu_units +|= p.cpu;
        out.pid_hash = mixPidHash(out.pid_hash, @intCast(p.pid), p.start);
    }
    return out;
}

const LinuxStatFields = struct { ppid: i32, cpu_ticks: u64, start_time: u64 };

fn parseLinuxProcStat(raw: []const u8) ?LinuxStatFields {
    // Format: `<pid> (<comm>) <state> <ppid> ... <utime:14> <stime:15> ... <starttime:22>`
    // Comm can contain spaces and parentheses, so locate the LAST ')'.
    const rparen = std.mem.lastIndexOfScalar(u8, raw, ')') orelse return null;
    if (rparen + 2 >= raw.len) return null;
    var tok = std.mem.tokenizeScalar(u8, raw[rparen + 1 ..], ' ');
    // Field 3 (state) is tok 0, field 4 (ppid) is tok 1,
    // field 14 (utime) is tok 11, field 15 (stime) is tok 12, field 22 (starttime) is tok 19.
    var ppid: i32 = 0;
    var utime: u64 = 0;
    var stime: u64 = 0;
    var start_time: u64 = 0;
    var idx: usize = 0;
    while (tok.next()) |part| : (idx += 1) {
        switch (idx) {
            1 => ppid = std.fmt.parseInt(i32, part, 10) catch return null,
            11 => utime = std.fmt.parseInt(u64, part, 10) catch 0,
            12 => stime = std.fmt.parseInt(u64, part, 10) catch 0,
            19 => {
                start_time = std.fmt.parseInt(u64, part, 10) catch 0;
                return .{ .ppid = ppid, .cpu_ticks = utime +| stime, .start_time = start_time };
            },
            else => {},
        }
    }
    return null;
}

fn sampleMacosDescendants(child_pid: std.process.Child.Id) ProcTreeSample {
    if (builtin.os.tag != .macos) return .{};
    if (child_pid <= 0) return .{};

    const a = std.heap.page_allocator;
    var queue: std.ArrayListUnmanaged(c_int) = .empty;
    defer queue.deinit(a);
    var seen: std.AutoHashMapUnmanaged(c_int, void) = .empty;
    defer seen.deinit(a);

    const root: c_int = @intCast(child_pid);
    queue.append(a, root) catch return .{};
    seen.put(a, root, {}) catch return .{};

    var out: ProcTreeSample = .{
        .available = true,
        // ~50ms in mach_absolute_time units (24 MHz on arm64, 1 GHz on x86_64).
        .min_active_delta = if (builtin.cpu.arch == .aarch64) 1_200_000 else 50_000_000,
    };

    var head: usize = 0;
    var child_buf: [256]c_int = undefined;
    while (head < queue.items.len and queue.items.len < 512) : (head += 1) {
        const cur = queue.items[head];
        // Buffer capacity is in bytes, but the return value counts PIDs.
        const n = MacProcApi.proc_listchildpids(cur, &child_buf, @sizeOf(@TypeOf(child_buf)));
        if (n <= 0) continue;
        const count: usize = @min(@as(usize, @intCast(n)), child_buf.len);
        for (child_buf[0..count]) |cpid| {
            if (cpid <= 0 or seen.contains(cpid)) continue;
            seen.put(a, cpid, {}) catch break;
            queue.append(a, cpid) catch break;
            out.descendant_count += 1;
            var ri: MacProcApi.RusageInfoV0 = .{};
            if (MacProcApi.proc_pid_rusage(cpid, MacProcApi.RUSAGE_INFO_V0, &ri) == 0) {
                out.cpu_units +|= ri.ri_user_time +| ri.ri_system_time;
                out.pid_hash = mixPidHash(out.pid_hash, @intCast(cpid), ri.ri_proc_start_abstime);
            } else {
                out.pid_hash = mixPidHash(out.pid_hash, @intCast(cpid), 0);
            }
        }
    }
    return out;
}

// ---------------------------------------------------------------------------
// AGY transcript.jsonl tracker (usage + final reply + background task logs)
// ---------------------------------------------------------------------------

pub fn isSafeAgySessionId(sid: []const u8) bool {
    if (sid.len == 0 or sid.len > 128) return false;
    for (sid) |ch| {
        if (ch == '/' or ch == '\\' or ch == 0) return false;
    }
    return std.mem.indexOf(u8, sid, "..") == null;
}

pub const AgySubagentEvent = struct {
    pub const Kind = enum { started, completed };

    kind: Kind,
    conversation_id: []u8,
    log_uri: []u8 = &.{},
    role: []u8 = &.{},
    type_name: []u8 = &.{},
    prompt: []u8 = &.{},
    model: []u8 = &.{},
    summary: []u8 = &.{},
    timestamp: []u8 = &.{},

    pub fn deinit(self: *AgySubagentEvent, a: Allocator) void {
        if (self.conversation_id.len > 0) a.free(self.conversation_id);
        if (self.log_uri.len > 0) a.free(self.log_uri);
        if (self.role.len > 0) a.free(self.role);
        if (self.type_name.len > 0) a.free(self.type_name);
        if (self.prompt.len > 0) a.free(self.prompt);
        if (self.model.len > 0) a.free(self.model);
        if (self.summary.len > 0) a.free(self.summary);
        if (self.timestamp.len > 0) a.free(self.timestamp);
        self.* = .{ .kind = .started, .conversation_id = &.{} };
    }

    fn clone(self: *const AgySubagentEvent, a: Allocator) !AgySubagentEvent {
        var out: AgySubagentEvent = .{
            .kind = self.kind,
            .conversation_id = try a.dupe(u8, self.conversation_id),
        };
        errdefer out.deinit(a);
        if (self.log_uri.len > 0) out.log_uri = try a.dupe(u8, self.log_uri);
        if (self.role.len > 0) out.role = try a.dupe(u8, self.role);
        if (self.type_name.len > 0) out.type_name = try a.dupe(u8, self.type_name);
        if (self.prompt.len > 0) out.prompt = try a.dupe(u8, self.prompt);
        if (self.model.len > 0) out.model = try a.dupe(u8, self.model);
        if (self.summary.len > 0) out.summary = try a.dupe(u8, self.summary);
        if (self.timestamp.len > 0) out.timestamp = try a.dupe(u8, self.timestamp);
        return out;
    }
};

pub const AgyTranscriptTracker = struct {
    a: Allocator,
    path: []u8 = &.{},
    offset: u64 = 0,
    carry: std.ArrayList(u8) = .empty,

    // Real-time cumulative turn token usage.
    live_input: i64 = 0,
    live_output: i64 = 0,
    live_cache_read: i64 = 0,
    live_context: i64 = 0,
    usage_dirty: bool = false,

    // Stall-detection step and background task state.
    has_seen_lines: bool = false,
    last_step_index: i64 = -1,
    last_step_is_final_reply: bool = false,
    last_final_reply_step: i64 = -1,
    active_bg_commands: std.StringHashMapUnmanaged(BgCommand) = .empty,
    active_bg_other: std.StringHashMapUnmanaged(BgOther) = .empty,
    active_subagents: std.StringHashMapUnmanaged(void) = .empty,
    pending_spawns: std.ArrayList(PendingSpawn) = .empty,
    next_result: usize = 0,
    subagent_events: std.ArrayList(AgySubagentEvent) = .empty,

    const PendingSpawn = struct {
        ordinal: usize,
        role: []u8 = &.{},
        type_name: []u8 = &.{},
        prompt: []u8 = &.{},
        model: []u8 = &.{},

        fn deinit(self: *PendingSpawn, a: Allocator) void {
            if (self.role.len > 0) a.free(self.role);
            if (self.type_name.len > 0) a.free(self.type_name);
            if (self.prompt.len > 0) a.free(self.prompt);
            if (self.model.len > 0) a.free(self.model);
            self.* = .{ .ordinal = 0 };
        }
    };

    const BgCommand = struct {
        description: []u8 = &.{},
        log_path: []u8 = &.{},
        last_log_size: u64 = 0,
        last_log_mtime_ns: i128 = 0,
        log_stat_seeded: bool = false,

        fn deinit(self: *BgCommand, a: Allocator) void {
            if (self.description.len > 0) a.free(self.description);
            if (self.log_path.len > 0) a.free(self.log_path);
            self.* = .{};
        }
    };

    const BgOther = struct {
        is_cron: bool = false,
    };

    const StepLine = struct {
        step_index: i64 = -1,
        type: ?[]const u8 = null,
        status: ?[]const u8 = null,
        created_at: ?[]const u8 = null,
        content: ?[]const u8 = null,
        input_tokens: ?i64 = null,
        cache_read_tokens: ?i64 = null,
        output_tokens: ?i64 = null,
        tool_calls: ?[]const std.json.Value = null,
    };

    pub const PollResult = struct {
        grew: bool = false,
        usage: ?core.TurnEvent = null,
    };

    pub fn deinit(self: *AgyTranscriptTracker) void {
        self.clearMaps();
        self.active_bg_commands.deinit(self.a);
        self.active_bg_other.deinit(self.a);
        self.active_subagents.deinit(self.a);
        self.pending_spawns.deinit(self.a);
        self.subagent_events.deinit(self.a);
        if (self.path.len > 0) self.a.free(self.path);
        self.carry.deinit(self.a);
        self.* = .{ .a = self.a };
    }

    fn clearMaps(self: *AgyTranscriptTracker) void {
        var cit = self.active_bg_commands.iterator();
        while (cit.next()) |kv| {
            self.a.free(kv.key_ptr.*);
            kv.value_ptr.deinit(self.a);
        }
        self.active_bg_commands.clearRetainingCapacity();
        var oit = self.active_bg_other.keyIterator();
        while (oit.next()) |k| self.a.free(k.*);
        self.active_bg_other.clearRetainingCapacity();
        var sit = self.active_subagents.keyIterator();
        while (sit.next()) |k| self.a.free(k.*);
        self.active_subagents.clearRetainingCapacity();
        self.clearPendingSpawns();
        for (self.subagent_events.items) |*ev| ev.deinit(self.a);
        self.subagent_events.clearRetainingCapacity();
    }

    fn clearPendingSpawns(self: *AgyTranscriptTracker) void {
        for (self.pending_spawns.items) |*ps| ps.deinit(self.a);
        self.pending_spawns.clearRetainingCapacity();
        self.next_result = 0;
    }

    pub fn drainSubagentEvents(self: *AgyTranscriptTracker, dst_a: Allocator, out: *std.ArrayList(AgySubagentEvent)) void {
        if (self.subagent_events.items.len == 0) return;
        out.ensureUnusedCapacity(dst_a, self.subagent_events.items.len) catch return;
        if (self.a.ptr == dst_a.ptr and self.a.vtable == dst_a.vtable) {
            out.appendSliceAssumeCapacity(self.subagent_events.items);
        } else {
            for (self.subagent_events.items) |*ev| {
                if (ev.clone(dst_a)) |cloned| out.appendAssumeCapacity(cloned) else |_| {}
                ev.deinit(self.a);
            }
        }
        self.subagent_events.clearRetainingCapacity();
    }

    pub fn beginTurn(self: *AgyTranscriptTracker, io: std.Io, brain_dir: []const u8, session_id: []const u8) void {
        if (self.path.len > 0) {
            self.a.free(self.path);
            self.path = &.{};
        }
        self.carry.clearRetainingCapacity();
        self.clearMaps();
        self.offset = 0;
        self.live_input = 0;
        self.live_output = 0;
        self.live_cache_read = 0;
        self.live_context = 0;
        self.usage_dirty = false;
        self.has_seen_lines = false;
        self.last_step_index = -1;
        self.last_step_is_final_reply = false;
        self.last_final_reply_step = -1;
        if (brain_dir.len == 0 or !isSafeAgySessionId(session_id)) return;
        self.path = std.fs.path.join(self.a, &.{ brain_dir, session_id, ".system_generated", "logs", "transcript.jsonl" }) catch return;
        if (std.Io.Dir.cwd().statFile(io, self.path, .{})) |st| {
            self.offset = st.size;
        } else |_| {
            self.offset = 0;
        }
    }

    pub fn parseLine(self: *AgyTranscriptTracker, raw_line: []const u8) bool {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (line.len == 0 or line[0] != '{') return false;
        const parsed = std.json.parseFromSlice(StepLine, self.a, line, .{ .ignore_unknown_fields = true }) catch return false;
        defer parsed.deinit();

        const typ = parsed.value.type orelse "";
        const status = parsed.value.status orelse "";
        const created_at = parsed.value.created_at orelse "";
        const content = parsed.value.content orelse "";

        self.has_seen_lines = true;
        if (parsed.value.step_index >= 0) self.last_step_index = parsed.value.step_index;

        var usage_updated = false;
        if (std.mem.eql(u8, typ, "PLANNER_RESPONSE")) {
            const inp = @max(0, parsed.value.input_tokens orelse 0);
            const cr = @max(0, parsed.value.cache_read_tokens orelse 0);
            const out_t = @max(0, parsed.value.output_tokens orelse 0);
            if (inp > 0 or cr > 0 or out_t > 0) {
                self.live_input +|= inp;
                self.live_cache_read +|= cr;
                self.live_output +|= out_t;
                if (inp +| cr > 0) self.live_context = inp +| cr;
                self.usage_dirty = true;
                usage_updated = true;
            }
            self.clearPendingSpawns();
            if (parsed.value.tool_calls) |calls| {
                self.recordPlannerToolCalls(calls);
            }
            const has_tools = if (parsed.value.tool_calls) |tc| tc.len > 0 else false;
            const has_text = std.mem.trim(u8, content, " \t\r\n").len > 0;
            if (std.mem.eql(u8, status, "DONE") and !has_tools and has_text) {
                self.last_step_is_final_reply = true;
                self.last_final_reply_step = if (parsed.value.step_index >= 0) parsed.value.step_index else self.last_final_reply_step + 1;
            } else {
                self.last_step_is_final_reply = false;
            }
        } else {
            self.last_step_is_final_reply = false;
            if (std.mem.eql(u8, typ, "GENERIC")) {
                if (std.mem.eql(u8, status, "RUNNING")) {
                    self.recordRunningBackgroundTask(content);
                } else {
                    self.recordCancelledBackgroundTask(content);
                }
                self.recordSubagentSpawnOutput(content, created_at);
            } else if (std.mem.eql(u8, typ, "SYSTEM_MESSAGE")) {
                self.recordSystemMessageTaskEvent(content, created_at);
            }
        }
        return usage_updated;
    }

    fn unwrapJsonArgAlloc(a: Allocator, v_opt: ?std.json.Value) []u8 {
        const v = v_opt orelse return &.{};
        if (v != .string or v.string.len == 0) return &.{};
        const raw = std.mem.trim(u8, v.string, " \t\r\n");
        if (raw.len >= 2 and raw[0] == '"') {
            if (std.json.parseFromSlice([]const u8, a, raw, .{})) |p| {
                defer p.deinit();
                return a.dupe(u8, p.value) catch &.{};
            } else |_| {}
        }
        return a.dupe(u8, raw) catch &.{};
    }

    fn recordPlannerToolCalls(self: *AgyTranscriptTracker, calls: []const std.json.Value) void {
        for (calls, 0..) |cv, ordinal| {
            if (cv != .object) continue;
            const name_v = cv.object.get("name") orelse continue;
            if (name_v != .string) continue;
            const args_obj = if (cv.object.get("args")) |av| (if (av == .object) av.object else null) else null;
            if (std.mem.eql(u8, name_v.string, "invoke_subagent")) {
                var ps: PendingSpawn = .{ .ordinal = ordinal };
                if (args_obj) |ao| {
                    ps.role = unwrapJsonArgAlloc(self.a, ao.get("Role"));
                    ps.type_name = unwrapJsonArgAlloc(self.a, ao.get("TypeName"));
                    ps.prompt = unwrapJsonArgAlloc(self.a, ao.get("Prompt"));
                    ps.model = unwrapJsonArgAlloc(self.a, ao.get("Model"));
                }
                self.pending_spawns.append(self.a, ps) catch ps.deinit(self.a);
            } else if (std.mem.eql(u8, name_v.string, "manage_subagents")) {
                if (args_obj) |ao| {
                    const act = unwrapJsonArgAlloc(self.a, ao.get("Action"));
                    defer if (act.len > 0) self.a.free(act);
                    if (std.ascii.eqlIgnoreCase(act, "kill")) {
                        if (ao.get("ConversationIds")) |ids_v| {
                            if (ids_v == .string) {
                                if (std.json.parseFromSlice([]const []const u8, self.a, ids_v.string, .{})) |p| {
                                    defer p.deinit();
                                    for (p.value) |cid| self.removeSubagent(cid);
                                } else |_| {}
                            } else if (ids_v == .array) {
                                for (ids_v.array.items) |it| {
                                    if (it == .string) self.removeSubagent(it.string);
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    fn recordSubagentSpawnOutput(self: *AgyTranscriptTracker, content: []const u8, created_at: []const u8) void {
        // GENERIC rows are ordered like the preceding planner calls. An
        // unrelated shell result can contain JSON with a conversationId.
        if (self.pending_spawns.items.len == 0) return;
        defer self.next_result += 1;
        if (self.pending_spawns.items[0].ordinal != self.next_result) return;
        var ps = self.pending_spawns.orderedRemove(0);
        defer ps.deinit(self.a);
        const parsed = (agy_transcript.spawn(self.a, content) catch return) orelse return;
        defer parsed.deinit();
        const cid = std.mem.trim(u8, parsed.value.conversationId, " \t\r\n");
        if (!isSafeAgySessionId(cid) or self.active_subagents.contains(cid)) return;
        self.subagent_events.ensureUnusedCapacity(self.a, 1) catch return;
        self.active_subagents.ensureUnusedCapacity(self.a, 1) catch return;
        const key = self.a.dupe(u8, cid) catch return;
        const copy = self.a.dupe(u8, cid) catch {
            self.a.free(key);
            return;
        };
        self.active_subagents.putAssumeCapacity(key, {});
        self.subagent_events.appendAssumeCapacity(.{
            .kind = .started,
            .conversation_id = copy,
            .log_uri = self.a.dupe(u8, parsed.value.logAbsoluteUri) catch &.{},
            .timestamp = self.a.dupe(u8, created_at) catch &.{},
            .role = ps.role,
            .type_name = ps.type_name,
            .prompt = ps.prompt,
            .model = ps.model,
        });
        ps = .{ .ordinal = 0 };
    }

    fn removeSubagent(self: *AgyTranscriptTracker, cid: []const u8) void {
        if (self.active_subagents.fetchRemove(cid)) |kv| {
            self.a.free(kv.key);
        }
    }

    fn recordRunningBackgroundTask(self: *AgyTranscriptTracker, content: []const u8) void {
        const id_marker = "Tool is running as a background task with task id: ";
        const tid = extractLineValue(content, id_marker) orelse return;
        if (tid.len == 0) return;

        const desc = extractLineValue(content, "Task Description: ") orelse "";
        const log_uri = extractLineValue(content, "Task logs are available at: ");
        if (log_uri) |uri| {
            const path: []u8 = decodeFileUriAlloc(self.a, uri) orelse &.{};
            const desc_copy: []u8 = if (desc.len > 0) (self.a.dupe(u8, clipUtf8(desc, 160)) catch &.{}) else &.{};
            const gop = self.active_bg_commands.getOrPut(self.a, tid) catch {
                if (path.len > 0) self.a.free(path);
                if (desc_copy.len > 0) self.a.free(desc_copy);
                return;
            };
            if (gop.found_existing) {
                gop.value_ptr.deinit(self.a);
            } else {
                gop.key_ptr.* = self.a.dupe(u8, tid) catch {
                    _ = self.active_bg_commands.remove(tid);
                    if (path.len > 0) self.a.free(path);
                    if (desc_copy.len > 0) self.a.free(desc_copy);
                    return;
                };
            }
            gop.value_ptr.* = .{ .description = desc_copy, .log_path = path };
        } else {
            // Non-command background task (e.g. `schedule` timer/cron or `invoke_subagent`).
            const is_cron = std.mem.startsWith(u8, desc, "Cron:");
            const gop = self.active_bg_other.getOrPut(self.a, tid) catch return;
            if (!gop.found_existing) {
                gop.key_ptr.* = self.a.dupe(u8, tid) catch {
                    _ = self.active_bg_other.remove(tid);
                    return;
                };
            }
            gop.value_ptr.* = .{ .is_cron = is_cron };
        }
    }

    fn recordCancelledBackgroundTask(self: *AgyTranscriptTracker, content: []const u8) void {
        // Matches: `Task "<task_id>" cancelled.` / `killed` / `stopped`
        const prefix = "Task \"";
        var pos: usize = 0;
        while (std.mem.indexOfPos(u8, content, pos, prefix)) |idx| {
            const start = idx + prefix.len;
            const end_q = std.mem.indexOfScalarPos(u8, content, start, '"') orelse break;
            const tid = content[start..end_q];
            const tail = content[end_q + 1 .. @min(content.len, end_q + 32)];
            if (std.ascii.findIgnoreCase(tail, "cancel") != null or std.ascii.findIgnoreCase(tail, "kill") != null or std.ascii.findIgnoreCase(tail, "stop") != null) {
                self.removeTask(tid);
            }
            pos = end_q + 1;
        }
    }

    fn recordSystemMessageTaskEvent(self: *AgyTranscriptTracker, content: []const u8, created_at: []const u8) void {
        // Ignore progress notifications ("is still running") so a NotificationTimeoutSeconds
        // ping never prematurely clears an active command.
        const still_running = std.ascii.findIgnoreCase(content, "still running") != null;
        const cmd_terminal = !still_running and (std.ascii.findIgnoreCase(content, "finished") != null or
            std.ascii.findIgnoreCase(content, "exited") != null or
            std.ascii.findIgnoreCase(content, "cancelled") != null or
            std.ascii.findIgnoreCase(content, "canceled") != null or
            std.ascii.findIgnoreCase(content, "terminated") != null or
            std.ascii.findIgnoreCase(content, "completed") != null or
            std.ascii.findIgnoreCase(content, "failed") != null);

        if (agy_transcript.message(content)) |message| {
            const sender_id = message.sender;
            if (cmd_terminal) self.removeCommandTask(sender_id);
            if (!still_running) {
                if (self.active_bg_other.get(sender_id)) |info| {
                    if (!info.is_cron) self.removeOtherTask(sender_id);
                }
                if (self.active_subagents.contains(sender_id)) {
                    self.removeSubagent(sender_id);
                    var ev: AgySubagentEvent = .{
                        .kind = .completed,
                        .conversation_id = self.a.dupe(u8, sender_id) catch return,
                    };
                    const msg = message.content;
                    if (msg.len > 0) ev.summary = self.a.dupe(u8, clipUtf8(msg, 8192)) catch &.{};
                    if (created_at.len > 0) ev.timestamp = self.a.dupe(u8, created_at) catch &.{};
                    self.subagent_events.append(self.a, ev) catch ev.deinit(self.a);
                }
            }
        }
        // Also parse `Task id "<task_id>" finished` in case sender format changes.
        const marker = "Task id \"";
        if (std.mem.indexOf(u8, content, marker)) |idx| {
            const start = idx + marker.len;
            if (std.mem.indexOfScalarPos(u8, content, start, '"')) |end_q| {
                const tid = content[start..end_q];
                if (cmd_terminal) self.removeCommandTask(tid);
                if (!still_running) self.removeOtherTask(tid);
            }
        }
    }

    fn removeCommandTask(self: *AgyTranscriptTracker, tid: []const u8) void {
        if (self.active_bg_commands.fetchRemove(tid)) |kv| {
            self.a.free(kv.key);
            var val = kv.value;
            val.deinit(self.a);
        }
    }

    fn removeOtherTask(self: *AgyTranscriptTracker, tid: []const u8) void {
        if (self.active_bg_other.fetchRemove(tid)) |kv| {
            self.a.free(kv.key);
        }
    }

    fn removeTask(self: *AgyTranscriptTracker, tid: []const u8) void {
        self.removeCommandTask(tid);
        self.removeOtherTask(tid);
    }

    pub fn poll(self: *AgyTranscriptTracker, io: std.Io, include_context: bool) PollResult {
        return self.pollInternal(io, include_context, true);
    }

    pub fn pollStateOnly(self: *AgyTranscriptTracker, io: std.Io) bool {
        return self.pollInternal(io, false, false).grew;
    }

    fn pollInternal(self: *AgyTranscriptTracker, io: std.Io, include_context: bool, consume_usage: bool) PollResult {
        var res: PollResult = .{};
        if (self.path.len == 0) return res;
        const file = std.Io.Dir.cwd().openFile(io, self.path, .{}) catch return res;
        defer file.close(io);
        const st = file.stat(io) catch return res;
        if (st.size < self.offset) {
            self.offset = 0;
            self.carry.clearRetainingCapacity();
        }
        if (st.size > self.offset) {
            const unread = st.size - self.offset;
            const to_read: usize = @intCast(@min(unread, @as(u64, 4 * 1024 * 1024)));
            const chunk = self.a.alloc(u8, to_read) catch return res;
            defer self.a.free(chunk);
            const got = file.readPositionalAll(io, chunk, self.offset) catch return res;
            if (got > 0) {
                self.offset += got;
                res.grew = true;

                var start: usize = 0;
                const data = chunk[0..got];
                while (start < data.len) {
                    if (std.mem.indexOfScalarPos(u8, data, start, '\n')) |nl| {
                        const piece = data[start..nl];
                        if (self.carry.items.len > 0) {
                            if (self.carry.items.len + piece.len <= 2 * 1024 * 1024) {
                                self.carry.appendSlice(self.a, piece) catch {};
                                _ = self.parseLine(self.carry.items);
                            }
                            self.carry.clearRetainingCapacity();
                        } else {
                            _ = self.parseLine(piece);
                        }
                        start = nl + 1;
                    } else {
                        const tail = data[start..];
                        if (self.carry.items.len + tail.len <= 2 * 1024 * 1024) {
                            self.carry.appendSlice(self.a, tail) catch {};
                        } else {
                            self.carry.clearRetainingCapacity();
                        }
                        break;
                    }
                }
            }
        }
        if (consume_usage and self.usage_dirty) {
            const total = self.live_input +| self.live_cache_read +| self.live_output;
            if (total > 0) {
                self.usage_dirty = false;
                res.usage = .{
                    .kind = .usage,
                    .input_tokens = self.live_input,
                    .output_tokens = self.live_output,
                    .cache_read_tokens = self.live_cache_read,
                    .cache_write_tokens = 0,
                    .total_tokens = total,
                    .cache_known = true,
                    .context_tokens = if (include_context) self.live_context else 0,
                };
            }
        }
        return res;
    }

    /// Returns true if ANY active background command task log changed size or mtime since last check.
    pub fn checkTaskLogsActivity(self: *AgyTranscriptTracker, io: std.Io) bool {
        var active = false;
        var it = self.active_bg_commands.valueIterator();
        while (it.next()) |cmd| {
            if (cmd.log_path.len == 0) continue;
            const st = std.Io.Dir.cwd().statFile(io, cmd.log_path, .{}) catch continue;
            const mtime_ns: i128 = st.mtime.nanoseconds;
            if (!cmd.log_stat_seeded) {
                cmd.last_log_size = st.size;
                cmd.last_log_mtime_ns = mtime_ns;
                cmd.log_stat_seeded = true;
            } else if (st.size != cmd.last_log_size or mtime_ns != cmd.last_log_mtime_ns) {
                cmd.last_log_size = st.size;
                cmd.last_log_mtime_ns = mtime_ns;
                active = true;
            }
        }
        return active;
    }

    pub fn sampleCommandDescription(self: *const AgyTranscriptTracker) []const u8 {
        var it = self.active_bg_commands.valueIterator();
        while (it.next()) |cmd| {
            if (cmd.description.len > 0) return cmd.description;
        }
        return "";
    }
};

fn extractLineValue(content: []const u8, marker: []const u8) ?[]const u8 {
    const idx = std.mem.indexOf(u8, content, marker) orelse return null;
    const start = idx + marker.len;
    const end = std.mem.indexOfAnyPos(u8, content, start, "\r\n") orelse content.len;
    const val = std.mem.trim(u8, content[start..end], " \t");
    return if (val.len > 0) val else null;
}

fn hexVal(ch: u8) ?u8 {
    return switch (ch) {
        '0'...'9' => ch - '0',
        'a'...'f' => ch - 'a' + 10,
        'A'...'F' => ch - 'A' + 10,
        else => null,
    };
}

pub fn decodeFileUriAlloc(a: Allocator, uri: []const u8) ?[]u8 {
    const trimmed = std.mem.trim(u8, uri, " \t\r\n");
    var raw = trimmed;
    if (std.mem.startsWith(u8, raw, "file:///")) {
        const rest = raw["file:///".len..];
        // Windows drive path: `file:///C:/...` -> `C:/...`; POSIX: `file:///home/...` -> `/home/...`.
        raw = if (rest.len >= 2 and rest[1] == ':') rest else raw["file://".len..];
    } else if (std.mem.startsWith(u8, raw, "file://")) {
        raw = raw["file://".len..];
    }
    if (raw.len == 0) return null;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] == '%' and i + 2 < raw.len) {
            if (hexVal(raw[i + 1])) |hi| {
                if (hexVal(raw[i + 2])) |lo| {
                    out.append(a, (hi << 4) | lo) catch return null;
                    i += 3;
                    continue;
                }
            }
        }
        out.append(a, raw[i]) catch return null;
        i += 1;
    }
    return out.toOwnedSlice(a) catch null;
}

fn clipUtf8(s: []const u8, max_len: usize) []const u8 {
    if (s.len <= max_len) return s;
    var end = max_len;
    while (end > 0 and (s[end] & 0xc0) == 0x80) end -= 1;
    return std.mem.trim(u8, s[0..end], " \t\r\n");
}

// ---------------------------------------------------------------------------
// Unified TurnStallWatchdog
// ---------------------------------------------------------------------------

pub const HostHooks = struct {
    ctx: *anyopaque,
    is_cancelled: *const fn (*anyopaque) bool,
    is_steer_busy: *const fn (*anyopaque) bool,
    has_external_blocker: *const fn (*anyopaque, exclude_card_id: []const u8) bool,
    get_child_pid: *const fn (*anyopaque) ?std.process.Child.Id,
    publish_card: *const fn (*anyopaque, card_id: []const u8, summary_json: []const u8, digest: []const u8, expires_at: []const u8, state: []const u8, decision: []const u8) void,
    graceful_interrupt: *const fn (*anyopaque) bool,
};

pub const TurnStallWatchdog = struct {
    a: Allocator,
    io: std.Io,
    runtime: []const u8,
    interactive: bool,
    is_zh: bool,
    cfg: WatchdogConfig,
    hooks: ?HostHooks = null,

    mu: std.Io.Mutex = .init,
    cv: std.Io.Condition = .init,
    thread: ?std.Thread = null,
    stopping: bool = false,

    // Atomic fast-path flags readable without taking `mu`.
    settled: std.atomic.Value(bool) = .init(false),

    // Guarded by `mu`:
    activity_seq: u64 = 0,
    last_phase: enum { initial, working, assistant_reply } = .initial,
    reply_gen: u64 = 0,
    reply_bytes: usize = 0,
    suppressed_reply_gen: u64 = 0,
    suppressed_agy_step: i64 = -1,
    open_command_tools: usize = 0,
    open_other_tools: usize = 0,
    sample_command: []u8 = &.{},
    diagnostic_msg: []u8 = &.{},

    // Active interactive prompt card id (so `stop()` can wake `AskHub.take` immediately).
    active_card_id: [16]u8 = @splat(0),
    active_card_open: bool = false,

    // Optional runtime-specific interrupt callback (e.g. OpenCode HTTP `/interrupt`),
    // synchronized by `extra_interrupt_mu` so callers can safely clear it before freeing context.
    extra_interrupt_mu: std.Io.Mutex = .init,
    extra_interrupt_ctx: ?*anyopaque = null,
    extra_interrupt_fn: ?*const fn (*anyopaque) bool = null,

    // AGY-specific transcript tracker (no-op unless `beginAgyTurn` is called).
    agy_tracker: AgyTranscriptTracker,
    agy_mode: bool = false,

    pub fn init(a: Allocator, io: std.Io, runtime: []const u8, interactive: bool, is_zh: bool, cfg: WatchdogConfig) TurnStallWatchdog {
        return .{
            .a = a,
            .io = io,
            .runtime = runtime,
            .interactive = interactive,
            .is_zh = is_zh,
            .cfg = cfg,
            .agy_tracker = .{ .a = a },
            .agy_mode = std.ascii.eqlIgnoreCase(runtime, "agy"),
        };
    }

    pub fn deinit(self: *TurnStallWatchdog) void {
        self.stop();
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        self.agy_tracker.deinit();
        if (self.sample_command.len > 0) self.a.free(self.sample_command);
        if (self.diagnostic_msg.len > 0) self.a.free(self.diagnostic_msg);
        self.sample_command = &.{};
        self.diagnostic_msg = &.{};
    }

    pub fn start(self: *TurnStallWatchdog, hooks: HostHooks) void {
        if (self.cfg.disabled) return;
        self.mu.lockUncancelable(self.io);
        if (self.thread != null or self.stopping) {
            self.mu.unlock(self.io);
            return;
        }
        self.hooks = hooks;
        self.mu.unlock(self.io);
        self.thread = std.Thread.spawn(shared.worker_thread, threadMain, .{self}) catch null;
    }

    pub fn stop(self: *TurnStallWatchdog) void {
        var dismiss_id: [16]u8 = undefined;
        var has_card = false;
        self.mu.lockUncancelable(self.io);
        self.stopping = true;
        if (self.active_card_open) {
            dismiss_id = self.active_card_id;
            has_card = true;
        }
        self.cv.broadcast(self.io);
        const th = self.thread;
        self.thread = null;
        self.mu.unlock(self.io);

        if (has_card) {
            _ = warm_pool.runtime_asks.resolve(std.heap.page_allocator, &dismiss_id, "__watchdog_dismiss__") catch {};
        }
        if (th) |t| t.join();
    }

    pub fn isSettled(self: *const TurnStallWatchdog) bool {
        return self.settled.load(.acquire);
    }

    pub fn setExtraInterrupt(self: *TurnStallWatchdog, ctx: ?*anyopaque, f: ?*const fn (*anyopaque) bool) void {
        self.extra_interrupt_mu.lockUncancelable(self.io);
        defer self.extra_interrupt_mu.unlock(self.io);
        self.extra_interrupt_ctx = ctx;
        self.extra_interrupt_fn = f;
    }

    pub fn beginAgyTurn(self: *TurnStallWatchdog, brain_dir: []const u8, session_id: []const u8) void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        self.agy_mode = true;
        self.agy_tracker.beginTurn(self.io, brain_dir, session_id);
        self.touchActivityLocked();
    }

    pub fn pollAgyUsage(self: *TurnStallWatchdog, include_context: bool) ?core.TurnEvent {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const res = self.agy_tracker.poll(self.io, include_context);
        if (res.grew) self.touchActivityLocked();
        return res.usage;
    }

    pub fn drainAgySubagentEvents(self: *TurnStallWatchdog, dst_a: Allocator, out: *std.ArrayList(AgySubagentEvent)) void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        self.agy_tracker.drainSubagentEvents(dst_a, out);
    }

    pub fn noteActivity(self: *TurnStallWatchdog) void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        self.touchActivityLocked();
    }

    pub fn noteReplyDelta(self: *TurnStallWatchdog, text: []const u8) void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        self.touchActivityLocked();
        if (std.mem.trim(u8, text, " \t\r\n").len > 0) {
            if (self.last_phase != .assistant_reply) self.reply_gen += 1;
            self.last_phase = .assistant_reply;
            self.reply_bytes +|= text.len;
        }
    }

    pub fn noteReplyEnd(self: *TurnStallWatchdog, total_text_bytes: usize) void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        self.touchActivityLocked();
        if (total_text_bytes > 0) {
            if (self.last_phase != .assistant_reply) self.reply_gen += 1;
            self.last_phase = .assistant_reply;
            self.reply_bytes = @max(self.reply_bytes, total_text_bytes);
        }
    }

    pub fn noteWorkingEvent(self: *TurnStallWatchdog) void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        self.last_phase = .working;
        self.touchActivityLocked();
    }

    pub fn syncOpenTools(self: *TurnStallWatchdog, summary: OpenToolsSummary) void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        self.open_command_tools = summary.command_count;
        self.open_other_tools = summary.other_count;
        if (summary.sample_command.len > 0) {
            const clipped = clipUtf8(summary.sample_command, 160);
            if (!std.mem.eql(u8, self.sample_command, clipped)) {
                if (self.a.dupe(u8, clipped)) |copy| {
                    if (self.sample_command.len > 0) self.a.free(self.sample_command);
                    self.sample_command = copy;
                } else |_| {}
            }
        } else if (summary.command_count == 0 and self.sample_command.len > 0) {
            self.a.free(self.sample_command);
            self.sample_command = &.{};
        }
        self.touchActivityLocked();
    }

    pub fn copyDiagnosticAlloc(self: *TurnStallWatchdog, out_a: Allocator) []u8 {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (self.diagnostic_msg.len == 0) return &.{};
        return out_a.dupe(u8, self.diagnostic_msg) catch &.{};
    }

    fn touchActivityLocked(self: *TurnStallWatchdog) void {
        self.activity_seq +%= 1;
        if (self.active_card_open) {
            const id = self.active_card_id;
            _ = warm_pool.runtime_asks.resolve(std.heap.page_allocator, &id, "__watchdog_activity__") catch {};
        }
    }

    const StallCandidate = struct {
        prompt_ms: i64,
        grace_ms: i64,
        reply_gen: u64,
        agy_step: i64,
        has_hung_command: bool,
        command_preview: []u8,
    };

    /// Evaluate whether the turn is currently in a post-reply stall-eligible state.
    /// Caller holds `self.mu`. Returns null if the turn is actively working or waiting on
    /// any non-command tool / subagent / schedule timer / steer / user prompt.
    fn evaluateCandidateLocked(self: *TurnStallWatchdog) ?StallCandidate {
        if (self.stopping or self.settled.load(.acquire)) return null;
        if (self.reply_bytes == 0 or self.last_phase != .assistant_reply) return null;
        if (self.open_other_tools > 0) return null;
        if (self.suppressed_reply_gen != 0 and self.suppressed_reply_gen == self.reply_gen) return null;

        if (self.agy_mode) {
            // For AGY, require ground-truth transcript confirmation when available.
            if (self.agy_tracker.path.len > 0) {
                if (!self.agy_tracker.last_step_is_final_reply) return null;
                if (self.agy_tracker.active_bg_other.count() > 0 or self.agy_tracker.active_subagents.count() > 0) return null;
                if (self.suppressed_agy_step >= 0 and self.suppressed_agy_step == self.agy_tracker.last_final_reply_step) return null;
            }
            const has_cmd = self.open_command_tools > 0 or self.agy_tracker.active_bg_commands.count() > 0;
            const raw_preview = blk: {
                const td = self.agy_tracker.sampleCommandDescription();
                if (td.len > 0) break :blk td;
                break :blk self.sample_command;
            };
            const preview: []u8 = if (raw_preview.len > 0) (self.a.dupe(u8, clipUtf8(raw_preview, 140)) catch &.{}) else &.{};
            return .{
                .prompt_ms = if (has_cmd) self.cfg.cmd_prompt_ms else self.cfg.no_tool_prompt_ms,
                .grace_ms = if (has_cmd) self.cfg.grace_ms else self.cfg.no_tool_grace_ms,
                .reply_gen = self.reply_gen,
                .agy_step = self.agy_tracker.last_final_reply_step,
                .has_hung_command = has_cmd,
                .command_preview = preview,
            };
        }

        const has_cmd = self.open_command_tools > 0;
        const preview: []u8 = if (self.sample_command.len > 0) (self.a.dupe(u8, clipUtf8(self.sample_command, 140)) catch &.{}) else &.{};
        return .{
            .prompt_ms = if (has_cmd) self.cfg.cmd_prompt_ms else self.cfg.no_tool_prompt_ms,
            .grace_ms = if (has_cmd) self.cfg.grace_ms else self.cfg.no_tool_grace_ms,
            .reply_gen = self.reply_gen,
            .agy_step = -1,
            .has_hung_command = has_cmd,
            .command_preview = preview,
        };
    }

    fn threadMain(self: *TurnStallWatchdog) void {
        const hooks = self.hooks orelse return;
        var prev_proc: ProcTreeSample = .{};
        var stagnant_since_ms: ?i64 = null;
        var seen_activity_seq: u64 = 0;

        while (true) {
            self.mu.lockUncancelable(self.io);
            if (self.stopping or self.settled.load(.acquire)) {
                self.mu.unlock(self.io);
                return;
            }
            const wait_ms = self.cfg.poll_interval_ms;
            self.cv.waitTimeout(self.io, &self.mu, .{
                .duration = .{ .raw = .fromMilliseconds(wait_ms), .clock = .awake },
            }) catch {};
            if (self.stopping or self.settled.load(.acquire)) {
                self.mu.unlock(self.io);
                return;
            }
            // Poll AGY transcript & task logs under lock so transcript updates are immediately visible
            // without consuming pending token-usage telemetry owed to `runAgyLive`.
            var agy_active = false;
            if (self.agy_mode and self.agy_tracker.path.len > 0) {
                if (self.agy_tracker.pollStateOnly(self.io)) {
                    self.touchActivityLocked();
                    agy_active = true;
                }
                if (self.agy_tracker.checkTaskLogsActivity(self.io)) {
                    self.touchActivityLocked();
                    agy_active = true;
                }
            }
            const cur_seq = self.activity_seq;
            var cand_opt = self.evaluateCandidateLocked();
            self.mu.unlock(self.io);

            defer if (cand_opt) |*c| {
                if (c.command_preview.len > 0) {
                    self.mu.lockUncancelable(self.io);
                    self.a.free(c.command_preview);
                    self.mu.unlock(self.io);
                }
            };

            if (hooks.is_cancelled(hooks.ctx)) return;

            // Sample descendant process tree outside mutex (never blocks LiveSink).
            var proc_active = false;
            if (hooks.get_child_pid(hooks.ctx)) |pid| {
                proc_active = observeProcesses(&prev_proc, sampleDescendantProcessTree(pid));
            } else {
                prev_proc = .{};
            }

            if (agy_active or proc_active or cur_seq != seen_activity_seq or hooks.is_steer_busy(hooks.ctx) or hooks.has_external_blocker(hooks.ctx, "")) {
                seen_activity_seq = cur_seq;
                stagnant_since_ms = null;
                continue;
            }

            const cand = cand_opt orelse {
                stagnant_since_ms = null;
                continue;
            };

            const now = std.Io.Clock.awake.now(self.io).toMilliseconds();
            // Count continuous eligible silence only. A build, approval or
            // child task can remain active long after the last text delta.
            if (stagnant_since_ms == null) stagnant_since_ms = now;
            if (now - stagnant_since_ms.? < cand.prompt_ms) continue;

            const action = if (self.interactive)
                self.runInteractivePrompt(hooks, &cand, &prev_proc, cur_seq)
            else
                PromptOutcome.settle;
            stagnant_since_ms = null;
            switch (action) {
                .settle => {
                    // Activity can arrive while the card closes, including at
                    // the exact instant the grace period expires.
                    if (hooks.is_steer_busy(hooks.ctx) or hooks.has_external_blocker(hooks.ctx, "")) continue;
                    if (hooks.get_child_pid(hooks.ctx)) |pid| {
                        if (observeProcesses(&prev_proc, sampleDescendantProcessTree(pid))) continue;
                    }
                    if (!self.trySettle(hooks, &cand, cur_seq)) continue;
                    self.interruptRuntime(hooks);
                    return;
                },
                .keep_waiting => {
                    self.mu.lockUncancelable(self.io);
                    self.suppressed_reply_gen = cand.reply_gen;
                    if (cand.agy_step >= 0) self.suppressed_agy_step = cand.agy_step;
                    self.mu.unlock(self.io);
                },
                .activity_resumed => continue,
                .abort => return,
            }
        }
    }

    const PromptOutcome = enum { settle, keep_waiting, activity_resumed, abort };

    fn runInteractivePrompt(
        self: *TurnStallWatchdog,
        hooks: HostHooks,
        cand: *const StallCandidate,
        prev_proc: *ProcTreeSample,
        start_seq: u64,
    ) PromptOutcome {
        var id_raw: [8]u8 = undefined;
        self.io.randomSecure(&id_raw) catch @memset(&id_raw, 0x57);
        const card_id = std.fmt.bytesToHex(id_raw, .lower);

        const gate_a = std.heap.page_allocator;
        const sum_json = buildPromptSummaryJsonAlloc(gate_a, self.runtime, self.is_zh, cand.has_hung_command, cand.command_preview, cand.prompt_ms, cand.grace_ms) catch return .keep_waiting;
        defer gate_a.free(sum_json);

        var h: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(sum_json, &h, .{});
        const digest = std.fmt.bytesToHex(h, .lower);

        var exp_buf: [32]u8 = undefined;
        const expires_at = formatExpiresAtBuf(self.io, &exp_buf, @max(@as(i64, 5), @divTrunc(cand.grace_ms + 999, 1000)));

        warm_pool.runtime_asks.open(gate_a, &card_id) catch return .keep_waiting;

        self.mu.lockUncancelable(self.io);
        if (self.stopping) {
            self.mu.unlock(self.io);
            _ = warm_pool.runtime_asks.remove(gate_a, &card_id);
            return .abort;
        }
        if (self.activity_seq != start_seq) {
            self.mu.unlock(self.io);
            _ = warm_pool.runtime_asks.remove(gate_a, &card_id);
            return .activity_resumed;
        }
        self.active_card_id = card_id;
        self.active_card_open = true;
        self.mu.unlock(self.io);

        hooks.publish_card(hooks.ctx, &card_id, sum_json, &digest, expires_at, "pending", "");

        defer {
            self.mu.lockUncancelable(self.io);
            self.active_card_open = false;
            self.mu.unlock(self.io);
        }

        const deadline = std.Io.Clock.awake.now(self.io).toMilliseconds() + cand.grace_ms;
        var last_probe_ms = std.Io.Clock.awake.now(self.io).toMilliseconds();
        var decision: ?[]u8 = null;
        var outcome: PromptOutcome = .settle;
        var final_state: []const u8 = "expired";

        while (true) {
            const now = std.Io.Clock.awake.now(self.io).toMilliseconds();
            const remaining = deadline - now;
            if (remaining <= 0) {
                outcome = .settle;
                final_state = "expired";
                break;
            }
            if (warm_pool.runtime_asks.take(gate_a, &card_id, @min(remaining, 250))) |dec| {
                if (std.mem.eql(u8, dec, "__watchdog_dismiss__")) {
                    gate_a.free(dec);
                    outcome = .abort;
                    final_state = "cancelled";
                    break;
                }
                if (std.mem.eql(u8, dec, "__watchdog_activity__")) {
                    gate_a.free(dec);
                    outcome = .activity_resumed;
                    final_state = "expired";
                    break;
                }
                decision = dec;
                final_state = "resolved";
                outcome = classifyPromptDecision(dec);
                break;
            }
            if (hooks.is_cancelled(hooks.ctx)) {
                outcome = .abort;
                final_state = "cancelled";
                break;
            }
            self.mu.lockUncancelable(self.io);
            const stop_now = self.stopping;
            const seq_changed = self.activity_seq != start_seq;
            var agy_grew = false;
            if (!stop_now and !seq_changed and self.agy_mode and self.agy_tracker.path.len > 0) {
                if (self.agy_tracker.pollStateOnly(self.io) or self.agy_tracker.checkTaskLogsActivity(self.io)) {
                    self.touchActivityLocked();
                    agy_grew = true;
                }
            }
            self.mu.unlock(self.io);

            if (stop_now) {
                outcome = .abort;
                final_state = "cancelled";
                break;
            }
            if (seq_changed or agy_grew or hooks.is_steer_busy(hooks.ctx) or hooks.has_external_blocker(hooks.ctx, &card_id)) {
                outcome = .activity_resumed;
                final_state = "expired";
                break;
            }
            const probe_now = std.Io.Clock.awake.now(self.io).toMilliseconds();
            if (probe_now - last_probe_ms >= @min(self.cfg.poll_interval_ms, 1000)) {
                last_probe_ms = probe_now;
                if (hooks.get_child_pid(hooks.ctx)) |pid| {
                    if (observeProcesses(prev_proc, sampleDescendantProcessTree(pid))) {
                        outcome = .activity_resumed;
                        final_state = "expired";
                        break;
                    }
                }
            }
        }

        if (decision == null and !warm_pool.runtime_asks.remove(gate_a, &card_id)) {
            if (warm_pool.runtime_asks.take(gate_a, &card_id, 0)) |late| {
                if (std.mem.eql(u8, late, "__watchdog_dismiss__") or std.mem.eql(u8, late, "__watchdog_activity__")) {
                    gate_a.free(late);
                } else {
                    decision = late;
                    final_state = "resolved";
                    outcome = classifyPromptDecision(late);
                }
            }
        }
        defer if (decision) |d| gate_a.free(d);
        hooks.publish_card(hooks.ctx, &card_id, sum_json, &digest, expires_at, final_state, decision orelse "");
        return outcome;
    }

    /// Commit only while the candidate is still current.
    fn trySettle(self: *TurnStallWatchdog, hooks: HostHooks, cand: *const StallCandidate, seq: u64) bool {
        if (hooks.is_cancelled(hooks.ctx)) return false;
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (self.stopping or self.activity_seq != seq) return false;
        if (self.agy_mode and self.agy_tracker.path.len > 0 and
            (self.agy_tracker.pollStateOnly(self.io) or self.agy_tracker.checkTaskLogsActivity(self.io))) return false;
        const msg: []u8 = buildDiagnosticMessageAlloc(self.a, self.runtime, self.is_zh, cand.has_hung_command, cand.command_preview) catch &.{};
        if (self.diagnostic_msg.len > 0) self.a.free(self.diagnostic_msg);
        self.diagnostic_msg = msg;
        // Commit under the same lock as the final activity check so a cancel
        // frame is classified as recovery, never as a new turn failure.
        self.settled.store(true, .release);
        return true;
    }

    fn interruptRuntime(self: *TurnStallWatchdog, hooks: HostHooks) void {
        _ = hooks.graceful_interrupt(hooks.ctx);
        {
            self.extra_interrupt_mu.lockUncancelable(self.io);
            defer self.extra_interrupt_mu.unlock(self.io);
            if (self.extra_interrupt_fn) |ef| if (self.extra_interrupt_ctx) |ec| {
                _ = ef(ec);
            };
        }

        // Wait briefly for the runtime to respond cleanly before terminating its process tree.
        const deadline = std.Io.Clock.awake.now(self.io).toMilliseconds() + self.cfg.cancel_wait_ms;
        while (true) {
            const now = std.Io.Clock.awake.now(self.io).toMilliseconds();
            const rem = deadline - now;
            if (rem <= 0) break;
            self.mu.lockUncancelable(self.io);
            if (self.stopping) {
                self.mu.unlock(self.io);
                return;
            }
            self.cv.waitTimeout(self.io, &self.mu, .{
                .duration = .{ .raw = .fromMilliseconds(@min(rem, 100)), .clock = .awake },
            }) catch {};
            const done = self.stopping;
            self.mu.unlock(self.io);
            if (done) return;
        }

        if (hooks.is_cancelled(hooks.ctx)) return;
        if (hooks.get_child_pid(hooks.ctx)) |pid| {
            thread_lock.terminateChild(pid, false);
            // If soft terminate did not unblock within 1s, force-kill the process tree.
            const force_deadline = std.Io.Clock.awake.now(self.io).toMilliseconds() + 1000;
            while (std.Io.Clock.awake.now(self.io).toMilliseconds() < force_deadline) {
                self.mu.lockUncancelable(self.io);
                const done = self.stopping;
                if (!done) {
                    self.cv.waitTimeout(self.io, &self.mu, .{
                        .duration = .{ .raw = .fromMilliseconds(50), .clock = .awake },
                    }) catch {};
                }
                self.mu.unlock(self.io);
                if (done) return;
            }
            thread_lock.terminateChild(pid, true);
        }
    }
};

fn classifyPromptDecision(dec: []const u8) TurnStallWatchdog.PromptOutcome {
    const trimmed = std.mem.trim(u8, dec, " \t\r\n");
    if (trimmed.len == 0 or std.ascii.eqlIgnoreCase(trimmed, "decline") or std.ascii.eqlIgnoreCase(trimmed, "cancel") or std.ascii.eqlIgnoreCase(trimmed, "skip")) {
        return .keep_waiting;
    }
    if (std.ascii.findIgnoreCase(trimmed, "keep waiting") != null or std.mem.indexOf(u8, trimmed, "继续等待") != null) {
        return .keep_waiting;
    }
    if (std.ascii.findIgnoreCase(trimmed, "finish") != null or std.mem.indexOf(u8, trimmed, "立即完成") != null) {
        return .settle;
    }
    // Any unrecognized custom reply / dismissal defaults safely to keep waiting.
    return .keep_waiting;
}

fn runtimeDisplayName(rt: []const u8) []const u8 {
    if (std.ascii.eqlIgnoreCase(rt, "agy")) return "AGY";
    if (std.ascii.eqlIgnoreCase(rt, "codex")) return "Codex";
    if (std.ascii.eqlIgnoreCase(rt, "claude")) return "Claude Code";
    if (std.ascii.eqlIgnoreCase(rt, "opencode")) return "OpenCode";
    if (std.ascii.eqlIgnoreCase(rt, "pi")) return "Pi";
    if (std.ascii.eqlIgnoreCase(rt, "dim")) return "DimAgent";
    return if (rt.len > 0) rt else "Agent";
}

fn buildPromptSummaryJsonAlloc(
    a: Allocator,
    runtime: []const u8,
    is_zh: bool,
    has_hung_command: bool,
    command_preview: []const u8,
    prompt_ms: i64,
    grace_ms: i64,
) ![]u8 {
    const rt_name = runtimeDisplayName(runtime);
    const silent_s = @max(@as(i64, 1), @divTrunc(prompt_ms + 500, 1000));
    const grace_s = @max(@as(i64, 1), @divTrunc(grace_ms + 500, 1000));

    const question = if (is_zh) blk: {
        if (has_hung_command and command_preview.len > 0) {
            break :blk try std.fmt.allocPrint(
                a,
                "{s} 已输出回复，后台命令已持续 {d} 秒未检测到进展（{s}）。若未操作，{d} 秒后将自动完成本轮并保留回复。",
                .{ rt_name, silent_s, command_preview, grace_s },
            );
        } else if (has_hung_command) {
            break :blk try std.fmt.allocPrint(
                a,
                "{s} 已输出回复，后台命令已持续 {d} 秒未检测到进展。若未操作，{d} 秒后将自动完成本轮并保留回复。",
                .{ rt_name, silent_s, grace_s },
            );
        } else {
            break :blk try std.fmt.allocPrint(
                a,
                "{s} 已输出回复，但持续 {d}s 未返回回合结束信号且无进程活动。若未操作，{d} 秒后将自动完成本轮并保留回复。",
                .{ rt_name, silent_s, grace_s },
            );
        }
    } else blk: {
        if (has_hung_command and command_preview.len > 0) {
            break :blk try std.fmt.allocPrint(
                a,
                "{s} has replied, but no progress was detected from a background command for {d}s ({s}). Auto-finishing in {d}s if unattended.",
                .{ rt_name, silent_s, command_preview, grace_s },
            );
        } else if (has_hung_command) {
            break :blk try std.fmt.allocPrint(
                a,
                "{s} has replied, but no progress was detected from a background command for {d}s. Auto-finishing in {d}s if unattended.",
                .{ rt_name, silent_s, grace_s },
            );
        } else {
            break :blk try std.fmt.allocPrint(
                a,
                "{s} has finished replying, but has not returned turn completion for {d}s with no process activity. Auto-finishing in {d}s if unattended.",
                .{ rt_name, silent_s, grace_s },
            );
        }
    };
    defer a.free(question);

    const header = if (is_zh)
        (if (has_hung_command) "后台命令等待中" else "回合收尾卡住")
    else
        (if (has_hung_command) "Waiting for command" else "Turn stalled");

    const finish_label = if (is_zh) "立即完成并保留回复" else "Finish turn & keep reply";
    const finish_desc = if (is_zh)
        "中断挂起的后台任务，将已收到的回复保存为已完成"
    else
        "Cancel the stalled process and save the completed reply";
    const wait_label = if (is_zh) "继续等待" else "Keep waiting";
    const wait_desc = if (is_zh)
        "关闭本次提醒，继续等待该回合自行结束"
    else
        "Dismiss this prompt and wait for the turn to finish on its own";

    var rb: shared.json_raw.RawBuilder = .{};
    errdefer rb.deinit(a);
    try rb.appendRaw(a, "{\"questions\":[");
    var qf = true;
    try rb.beginObject(a);
    try rb.fieldString(a, &qf, "id", "turn_stall");
    try rb.fieldString(a, &qf, "header", header);
    try rb.fieldString(a, &qf, "question", question);
    try rb.fieldBool(a, &qf, "isOther", false);
    try rb.fieldKey(a, &qf, "options");
    try rb.beginArray(a);
    {
        var of = true;
        try rb.beginObject(a);
        try rb.fieldString(a, &of, "label", finish_label);
        try rb.fieldString(a, &of, "description", finish_desc);
        try rb.endObject(a);
    }
    try rb.appendByte(a, ',');
    {
        var of = true;
        try rb.beginObject(a);
        try rb.fieldString(a, &of, "label", wait_label);
        try rb.fieldString(a, &of, "description", wait_desc);
        try rb.endObject(a);
    }
    try rb.endArray(a);
    try rb.endObject(a);
    try rb.appendRaw(a, "]}");
    return rb.buf.toOwnedSlice(a);
}

fn buildDiagnosticMessageAlloc(
    a: Allocator,
    runtime: []const u8,
    is_zh: bool,
    has_hung_command: bool,
    command_preview: []const u8,
) ![]u8 {
    const rt_name = runtimeDisplayName(runtime);
    if (is_zh) {
        if (has_hung_command and command_preview.len > 0) {
            return std.fmt.allocPrint(a, "{s} 已输出回复，但后台命令长时间未检测到进展（{s}）。已自动结束挂起进程并完整保留回复。", .{ rt_name, command_preview });
        }
        if (has_hung_command) {
            return std.fmt.allocPrint(a, "{s} 已输出回复，但后台命令长时间未检测到进展。已自动结束挂起进程并完整保留回复。", .{rt_name});
        }
        return std.fmt.allocPrint(a, "{s} 已完成回复但长时间未返回结束信号且无进程活动。已自动收尾并完整保留回复。", .{rt_name});
    }
    if (has_hung_command and command_preview.len > 0) {
        return std.fmt.allocPrint(a, "{s} replied, but no further progress was detected from a background command ({s}). Stopped the hung process and preserved the reply.", .{ rt_name, command_preview });
    }
    if (has_hung_command) {
        return std.fmt.allocPrint(a, "{s} replied, but no further progress was detected from a background command. Stopped the hung process and preserved the reply.", .{rt_name});
    }
    return std.fmt.allocPrint(a, "{s} finished replying but did not return turn completion with no process activity. Settled the turn and preserved the reply.", .{rt_name});
}

fn formatExpiresAtBuf(io: std.Io, exp_buf: *[32]u8, timeout_s: i64) []const u8 {
    const now_s = std.Io.Clock.real.now(io).toSeconds();
    const exp_s = now_s + @max(@as(i64, 5), timeout_s);
    const es = std.time.epoch.EpochSeconds{ .secs = @intCast(@max(exp_s, 0)) };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    return std.fmt.bufPrint(exp_buf, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        yd.year, md.month.numeric(), md.day_index + 1, ds.getHoursIntoDay(), ds.getMinutesIntoHour(), ds.getSecondsIntoMinute(),
    }) catch "";
}

/// Read persisted UI language preference from `<data_dir>/{layout.json,prefs.json}`.
/// Defaults to English when absent or unreadable.
pub fn isZhUiLanguage(a: Allocator, io: std.Io, data_dir: []const u8) bool {
    if (data_dir.len == 0 or std.mem.eql(u8, data_dir, ":memory:")) return false;
    for ([_][]const u8{ "layout.json", "prefs.json" }) |fname| {
        const path = std.fs.path.join(a, &.{ data_dir, fname }) catch continue;
        defer a.free(path);
        const raw = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(256 * 1024)) catch continue;
        defer a.free(raw);
        const parsed = std.json.parseFromSlice(std.json.Value, a, raw, .{}) catch continue;
        defer parsed.deinit();
        if (parsed.value != .object) continue;
        const lv = parsed.value.object.get("Language") orelse continue;
        if (lv != .string) continue;
        return std.ascii.startsWithIgnoreCase(lv.string, "zh");
    }
    return false;
}

// ---------------------------------------------------------------------------
// Unit Tests
// ---------------------------------------------------------------------------

test "isCommandToolTitle classifies shell vs non-shell tools across runtimes" {
    try std.testing.expect(isCommandToolTitle("run_command"));
    try std.testing.expect(isCommandToolTitle("Bash"));
    try std.testing.expect(isCommandToolTitle("Shell · rg -i foo"));
    try std.testing.expect(isCommandToolTitle("shell · zig build test"));
    try std.testing.expect(isCommandToolTitle("exec_command"));
    try std.testing.expect(isCommandToolTitle("execute · git status"));
    try std.testing.expect(isCommandToolTitle("CommandExecution"));

    try std.testing.expect(!isCommandToolTitle("schedule"));
    try std.testing.expect(!isCommandToolTitle("invoke_subagent"));
    try std.testing.expect(!isCommandToolTitle("read_file"));
    try std.testing.expect(!isCommandToolTitle("edit_file"));
    try std.testing.expect(!isCommandToolTitle("Task"));
    try std.testing.expect(!isCommandToolTitle("Agent"));
    try std.testing.expect(!isCommandToolTitle("call_mcp_tool"));
    try std.testing.expect(!isCommandToolTitle("ask_user"));
    try std.testing.expect(!isCommandToolTitle(""));
}

test "decodeFileUriAlloc handles Windows, POSIX, and percent-encoded paths" {
    const a = std.testing.allocator;
    const win = decodeFileUriAlloc(a, "file:///C:/Users/John%20Doe/.gemini/task-2.log").?;
    defer a.free(win);
    try std.testing.expectEqualStrings("C:/Users/John Doe/.gemini/task-2.log", win);

    const posix = decodeFileUriAlloc(a, "file:///Users/alice/task%202.log").?;
    defer a.free(posix);
    try std.testing.expectEqualStrings("/Users/alice/task 2.log", posix);
}

test "parseLinuxProcStat extracts ppid, cpu ticks, and start time with spaces in comm" {
    const sample = "4321 (my (weird) proc) S 1234 4321 4321 0 -1 4194304 100 0 0 0 15 27 0 0 20 0 1 0 987654 10000 500";
    const parsed = parseLinuxProcStat(sample).?;
    try std.testing.expectEqual(@as(i32, 1234), parsed.ppid);
    try std.testing.expectEqual(@as(u64, 42), parsed.cpu_ticks);
    try std.testing.expectEqual(@as(u64, 987654), parsed.start_time);
}

test "hasProcTreeActivity detects child spawn/exit and CPU growth while ignoring idle" {
    const idle1: ProcTreeSample = .{ .available = true, .descendant_count = 2, .pid_hash = 0x1234, .cpu_units = 1000, .min_active_delta = 500 };
    const idle2: ProcTreeSample = .{ .available = true, .descendant_count = 2, .pid_hash = 0x1234, .cpu_units = 1100, .min_active_delta = 500 };
    const busy: ProcTreeSample = .{ .available = true, .descendant_count = 2, .pid_hash = 0x1234, .cpu_units = 1600, .min_active_delta = 500 };
    const spawned: ProcTreeSample = .{ .available = true, .descendant_count = 3, .pid_hash = 0x5678, .cpu_units = 1000, .min_active_delta = 500 };

    try std.testing.expect(!hasProcTreeActivity(idle1, idle2));
    try std.testing.expect(hasProcTreeActivity(idle1, busy));
    try std.testing.expect(hasProcTreeActivity(idle1, spawned));
}

test "AgyTranscriptTracker distinguishes final reply, hung command, schedule timer, and active log growth" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);

    const log_path = try std.fs.path.join(a, &.{ root, "task-2.log" });
    defer a.free(log_path);
    {
        var lf = try std.Io.Dir.cwd().createFile(io, log_path, .{ .truncate = true });
        defer lf.close(io);
        try lf.writeStreamingAll(io, "initial output\n");
    }

    var uri_buf: std.ArrayList(u8) = .empty;
    defer uri_buf.deinit(a);
    try uri_buf.appendSlice(a, "file:///");
    for (log_path) |ch| {
        if (ch == '\\') try uri_buf.append(a, '/') else try uri_buf.append(a, ch);
    }

    var tr: AgyTranscriptTracker = .{ .a = a };
    defer tr.deinit();

    // 1. Step 1: PLANNER_RESPONSE with tool_calls -> NOT final reply.
    _ = tr.parseLine("{\"step_index\":1,\"type\":\"PLANNER_RESPONSE\",\"status\":\"DONE\",\"input_tokens\":100,\"output_tokens\":20,\"tool_calls\":[{\"name\":\"run_command\"}]}");
    try std.testing.expect(!tr.last_step_is_final_reply);
    try std.testing.expectEqual(@as(i64, 100), tr.live_input);

    // 2. Step 2: run_command backgrounded with log URI -> active_bg_commands == 1.
    const bg_line = try std.fmt.allocPrint(
        a,
        "{{\"step_index\":2,\"type\":\"GENERIC\",\"status\":\"RUNNING\",\"content\":\"Tool is running as a background task with task id: sid/task-2\\nTask Description: rg -i jev -l\\nTask logs are available at: {s}\"}}",
        .{uri_buf.items},
    );
    defer a.free(bg_line);
    _ = tr.parseLine(bg_line);
    try std.testing.expectEqual(@as(usize, 1), tr.active_bg_commands.count());
    try std.testing.expectEqual(@as(usize, 0), tr.active_bg_other.count());
    try std.testing.expectEqualStrings("rg -i jev -l", tr.sampleCommandDescription());

    // First log stat seeds baseline (not activity); second identical stat is false; appending bytes is true.
    try std.testing.expect(!tr.checkTaskLogsActivity(io));
    try std.testing.expect(!tr.checkTaskLogsActivity(io));
    {
        var lf = try std.Io.Dir.cwd().openFile(io, log_path, .{ .mode = .write_only });
        defer lf.close(io);
        try lf.writePositionalAll(io, "more output\n", 15);
    }
    try std.testing.expect(tr.checkTaskLogsActivity(io));
    try std.testing.expect(!tr.checkTaskLogsActivity(io));

    // 3. Step 10: schedule timer backgrounded WITHOUT log URI -> active_bg_other == 1.
    _ = tr.parseLine("{\"step_index\":10,\"type\":\"GENERIC\",\"status\":\"RUNNING\",\"content\":\"Tool is running as a background task with task id: sid/task-10\\nTask Description: Timer: 30s, Prompt: check CI\"}");
    try std.testing.expectEqual(@as(usize, 1), tr.active_bg_other.count());

    // NotificationTimeoutSeconds ping ("still running") must NOT clear task-2.
    _ = tr.parseLine("{\"step_index\":11,\"type\":\"SYSTEM_MESSAGE\",\"status\":\"DONE\",\"content\":\"[Message] sender=sid/task-2 content=Command is still running\"}");
    try std.testing.expectEqual(@as(usize, 1), tr.active_bg_commands.count());

    // Timer fires -> clears active_bg_other.
    _ = tr.parseLine("{\"step_index\":12,\"type\":\"SYSTEM_MESSAGE\",\"status\":\"DONE\",\"content\":\"[Message] sender=sid/task-10 content=check CI\"}");
    try std.testing.expectEqual(@as(usize, 0), tr.active_bg_other.count());

    // 4. Step 20: Final no-tool PLANNER_RESPONSE DONE -> last_step_is_final_reply == true!
    _ = tr.parseLine("{\"step_index\":20,\"type\":\"PLANNER_RESPONSE\",\"status\":\"DONE\",\"input_tokens\":50,\"cache_read_tokens\":500,\"output_tokens\":120,\"content\":\"All done!\"}");
    try std.testing.expect(tr.last_step_is_final_reply);
    try std.testing.expectEqual(@as(i64, 20), tr.last_final_reply_step);
    try std.testing.expectEqual(@as(i64, 150), tr.live_input);
    try std.testing.expectEqual(@as(i64, 500), tr.live_cache_read);
    try std.testing.expectEqual(@as(i64, 140), tr.live_output);
}

test "AGY live children only accept matching call results and a single completion" {
    const t = std.testing;
    var tr = AgyTranscriptTracker{ .a = t.allocator };
    defer tr.deinit();
    _ = tr.parseLine(
        \\{"type":"PLANNER_RESPONSE","tool_calls":[{"name":"run_command"},{"name":"invoke_subagent","args":{"Role":"Reviewer"}}]}
    );
    _ = tr.parseLine(
        \\{"type":"GENERIC","content":"{\"conversationId\":\"shell-output\"}"}
    );
    try t.expectEqual(0, tr.active_subagents.count());
    _ = tr.parseLine(
        \\{"type":"GENERIC","content":"{\"conversationId\":\"155f0218-9066-4eda-93b6-2f79d5518ee6\"}"}
    );
    try t.expectEqual(1, tr.active_subagents.count());
    const done =
        \\{"type":"SYSTEM_MESSAGE","content":"<SYSTEM_MESSAGE>\n[Message] sender=155f0218-9066-4eda-93b6-2f79d5518ee6 content=All done.\n</SYSTEM_MESSAGE>"}
    ;
    _ = tr.parseLine(done);
    _ = tr.parseLine(done);
    try t.expectEqual(0, tr.active_subagents.count());
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var events: std.ArrayList(AgySubagentEvent) = .empty;
    tr.drainSubagentEvents(arena.allocator(), &events);
    try t.expectEqual(2, events.items.len);
    try t.expectEqualStrings("Reviewer", events.items[0].role);
    try t.expectEqualStrings("All done.", events.items[1].summary);
}

test "AgyTranscriptTracker extracts invoke_subagent conversationId and SYSTEM_MESSAGE completion events" {
    const a = std.testing.allocator;
    var tr: AgyTranscriptTracker = .{ .a = a };
    defer tr.deinit();

    _ = tr.parseLine("{\"step_index\":1,\"type\":\"PLANNER_RESPONSE\",\"status\":\"DONE\",\"created_at\":\"2026-12-29T14:37:20Z\",\"tool_calls\":[{\"name\":\"invoke_subagent\",\"args\":{\"Role\":\"\\\"Settings Auditor\\\"\",\"TypeName\":\"\\\"research\\\"\",\"Prompt\":\"\\\"Audit settings\\\"\"}}]}");
    _ = tr.parseLine("{\"step_index\":2,\"type\":\"GENERIC\",\"status\":\"DONE\",\"created_at\":\"2026-12-29T14:37:23Z\",\"content\":\"Created At: 2026-12-29T22:37:20+08:00\\nCompleted At: 2026-12-29T22:37:23+08:00\\nCreated the following subagent:\\n{\\n  \\\"conversationId\\\": \\\"155f0218-9066-4eda-93b6-2f79d5518ee6\\\",\\n  \\\"logAbsoluteUri\\\": \\\"file:///tmp/transcript.jsonl\\\"\\n}\"}");
    try std.testing.expectEqual(@as(usize, 1), tr.active_subagents.count());

    _ = tr.parseLine("{\"step_index\":3,\"type\":\"SYSTEM_MESSAGE\",\"status\":\"DONE\",\"created_at\":\"2026-12-29T14:40:00Z\",\"content\":\"<SYSTEM_MESSAGE>\\n[Message] timestamp=2026-12-29T14:40:00Z sender=155f0218-9066-4eda-93b6-2f79d5518ee6 priority=MESSAGE_PRIORITY_HIGH content=Settings audit complete.\\n</SYSTEM_MESSAGE>\"}");
    try std.testing.expectEqual(@as(usize, 0), tr.active_subagents.count());

    var events: std.ArrayList(AgySubagentEvent) = .empty;
    defer {
        for (events.items) |*ev| ev.deinit(a);
        events.deinit(a);
    }
    tr.drainSubagentEvents(a, &events);
    try std.testing.expectEqual(@as(usize, 2), events.items.len);
    try std.testing.expectEqual(AgySubagentEvent.Kind.started, events.items[0].kind);
    try std.testing.expectEqualStrings("155f0218-9066-4eda-93b6-2f79d5518ee6", events.items[0].conversation_id);
    try std.testing.expectEqualStrings("Settings Auditor", events.items[0].role);
    try std.testing.expectEqualStrings("Audit settings", events.items[0].prompt);
    try std.testing.expectEqual(AgySubagentEvent.Kind.completed, events.items[1].kind);
    try std.testing.expectEqualStrings("155f0218-9066-4eda-93b6-2f79d5518ee6", events.items[1].conversation_id);
    try std.testing.expectEqualStrings("Settings audit complete.", events.items[1].summary);
}

test "TurnStallWatchdog evaluates non-AGY and AGY candidates, interactive keep-waiting, and auto-settle" {
    const a = std.testing.allocator;
    const io = std.testing.io;

    const Harness = struct {
        cancelled: std.atomic.Value(bool) = .init(false),
        steer_busy: std.atomic.Value(bool) = .init(false),
        ext_blocked: std.atomic.Value(bool) = .init(false),
        interrupted: std.Io.Event = .unset,
        interrupt_ms: i64 = 0,
        card_published: std.atomic.Value(usize) = .init(0),
        mu: std.Io.Mutex = .init,
        last_card_id: [16]u8 = @splat(0),
        last_card_state: [16]u8 = @splat(0),
        last_card_state_len: usize = 0,

        fn isCancelled(p: *anyopaque) bool {
            return @as(*@This(), @ptrCast(@alignCast(p))).cancelled.load(.acquire);
        }
        fn isSteerBusy(p: *anyopaque) bool {
            return @as(*@This(), @ptrCast(@alignCast(p))).steer_busy.load(.acquire);
        }
        fn hasBlocker(p: *anyopaque, _: []const u8) bool {
            return @as(*@This(), @ptrCast(@alignCast(p))).ext_blocked.load(.acquire);
        }
        fn getPid(_: *anyopaque) ?std.process.Child.Id {
            return null;
        }
        fn publishCard(p: *anyopaque, card_id: []const u8, _: []const u8, _: []const u8, _: []const u8, state: []const u8, _: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(p));
            self.mu.lockUncancelable(std.testing.io);
            defer self.mu.unlock(std.testing.io);
            if (card_id.len == 16) @memcpy(&self.last_card_id, card_id);
            const n = @min(state.len, self.last_card_state.len);
            @memcpy(self.last_card_state[0..n], state[0..n]);
            self.last_card_state_len = n;
            if (std.mem.eql(u8, state, "pending")) _ = self.card_published.fetchAdd(1, .acq_rel);
        }
        fn interrupt(p: *anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(p));
            self.interrupt_ms = std.Io.Clock.awake.now(std.testing.io).toMilliseconds();
            self.interrupted.set(std.testing.io);
            return true;
        }
        fn expectInterrupt(self: *@This(), wd: *const TurnStallWatchdog) !void {
            // The watchdog publishes settled before calling the interrupt hook.
            try self.interrupted.waitTimeout(std.testing.io, .{
                .duration = .{ .raw = .fromMilliseconds(3000), .clock = .awake },
            });
            try std.testing.expect(wd.isSettled());
        }
        fn hooks(self: *@This()) HostHooks {
            return .{
                .ctx = self,
                .is_cancelled = isCancelled,
                .is_steer_busy = isSteerBusy,
                .has_external_blocker = hasBlocker,
                .get_child_pid = getPid,
                .publish_card = publishCard,
                .graceful_interrupt = interrupt,
            };
        }
    };

    // Waiting for an approval can exceed the whole silence window. After it
    // clears, the command gets a full new window even without another delta.
    {
        var h: Harness = .{};
        h.ext_blocked.store(true, .release);
        var wd = TurnStallWatchdog.init(a, io, "codex", false, false, .{
            .poll_interval_ms = 20,
            .cmd_prompt_ms = 200,
            .cancel_wait_ms = 40,
        });
        defer wd.deinit();
        wd.syncOpenTools(.{ .command_count = 1 });
        wd.noteReplyDelta("Final summary");
        const old = wd.evaluateCandidateLocked().?;
        const seq = wd.activity_seq;
        wd.noteActivity();
        try std.testing.expect(!wd.trySettle(h.hooks(), &old, seq));
        wd.start(h.hooks());
        try io.sleep(.fromMilliseconds(300), .awake);
        try std.testing.expect(!wd.isSettled());
        // A busy runner may resume this thread after the entire silence window.
        // Measure the actual interrupt against the instant approval was released.
        const unblocked_ms = std.Io.Clock.awake.now(io).toMilliseconds();
        h.ext_blocked.store(false, .release);
        try h.expectInterrupt(&wd);
        try std.testing.expect(h.interrupt_ms - unblocked_ms >= wd.cfg.cmd_prompt_ms);
    }

    // Case 1: Non-AGY (Claude) unattended turn with hung Bash tool auto-settles cleanly.
    {
        var h: Harness = .{};
        var wd = TurnStallWatchdog.init(a, io, "claude", false, false, .{
            .poll_interval_ms = 20,
            .cmd_prompt_ms = 60,
            .no_tool_prompt_ms = 60,
            .grace_ms = 60,
            .no_tool_grace_ms = 60,
            .cancel_wait_ms = 50,
        });
        defer wd.deinit();
        wd.start(h.hooks());

        wd.noteWorkingEvent();
        wd.syncOpenTools(.{ .command_count = 1, .other_count = 0, .sample_command = "Bash · rg foo" });
        wd.noteReplyDelta("Finished analyzing the repository.");

        try h.expectInterrupt(&wd);
        const diag = wd.copyDiagnosticAlloc(a);
        defer a.free(diag);
        try std.testing.expect(std.mem.indexOf(u8, diag, "Claude Code") != null);
        try std.testing.expect(std.mem.indexOf(u8, diag, "Bash") != null);
    }

    // Case 2: Interactive Codex turn publishes card; choosing "Keep waiting" suppresses auto-settle.
    {
        var h: Harness = .{};
        var wd = TurnStallWatchdog.init(a, io, "codex", true, true, .{
            .poll_interval_ms = 20,
            .cmd_prompt_ms = 50,
            .no_tool_prompt_ms = 50,
            .grace_ms = 2000,
            .no_tool_grace_ms = 2000,
            .cancel_wait_ms = 50,
        });
        defer wd.deinit();
        wd.start(h.hooks());

        wd.syncOpenTools(.{ .command_count = 1, .other_count = 0, .sample_command = "Shell · sleep 100" });
        wd.noteReplyDelta("已输出最终结论");

        var waited: usize = 0;
        while (h.card_published.load(.acquire) == 0 and waited < 100) : (waited += 1) {
            std.Io.sleep(io, .fromMilliseconds(20), .awake) catch {};
        }
        try std.testing.expectEqual(@as(usize, 1), h.card_published.load(.acquire));
        h.mu.lockUncancelable(io);
        const cid = h.last_card_id;
        h.mu.unlock(io);
        try std.testing.expect(try warm_pool.runtime_asks.resolve(std.heap.page_allocator, &cid, "answer:{\"turn_stall\":[\"继续等待\"]}"));

        std.Io.sleep(io, .fromMilliseconds(150), .awake) catch {};
        try std.testing.expect(!wd.isSettled());
        try std.testing.expect(!h.interrupted.isSet());
        try std.testing.expectEqual(@as(usize, 1), h.card_published.load(.acquire));
    }

    // Case 3: Open non-command tool (e.g. subagent / ask_user / MCP) blocks stall detection.
    {
        var h: Harness = .{};
        var wd = TurnStallWatchdog.init(a, io, "pi", false, false, .{
            .poll_interval_ms = 20,
            .cmd_prompt_ms = 40,
            .no_tool_prompt_ms = 40,
            .grace_ms = 40,
            .no_tool_grace_ms = 40,
            .cancel_wait_ms = 50,
        });
        defer wd.deinit();
        wd.start(h.hooks());

        wd.syncOpenTools(.{ .command_count = 1, .other_count = 1, .sample_command = "bash" });
        wd.noteReplyDelta("Waiting for subagent...");
        std.Io.sleep(io, .fromMilliseconds(140), .awake) catch {};
        try std.testing.expect(!wd.isSettled());
    }

    // Case 4: Interactive card auto-dismisses immediately when activity resumes;
    // clicking "Finish turn & keep reply" settles immediately.
    {
        var h: Harness = .{};
        var wd = TurnStallWatchdog.init(a, io, "opencode", true, false, .{
            .poll_interval_ms = 20,
            .cmd_prompt_ms = 50,
            .no_tool_prompt_ms = 50,
            .grace_ms = 2000,
            .no_tool_grace_ms = 2000,
            .cancel_wait_ms = 50,
        });
        defer wd.deinit();
        wd.start(h.hooks());

        wd.noteReplyEnd(42);
        var waited: usize = 0;
        while (h.card_published.load(.acquire) == 0 and waited < 100) : (waited += 1) {
            std.Io.sleep(io, .fromMilliseconds(20), .awake) catch {};
        }
        try std.testing.expectEqual(@as(usize, 1), h.card_published.load(.acquire));

        // New output arrives -> card auto-dismisses as "expired" without settling.
        wd.noteReplyDelta(" more text arrived");
        waited = 0;
        while (waited < 100) : (waited += 1) {
            h.mu.lockUncancelable(io);
            const st = h.last_card_state[0..h.last_card_state_len];
            const expired = std.mem.eql(u8, st, "expired");
            h.mu.unlock(io);
            if (expired) break;
            std.Io.sleep(io, .fromMilliseconds(10), .awake) catch {};
        }
        try std.testing.expect(!wd.isSettled());

        // Silence again -> second card appears -> user picks "Finish turn & keep reply" -> settles!
        waited = 0;
        while (h.card_published.load(.acquire) < 2 and waited < 100) : (waited += 1) {
            std.Io.sleep(io, .fromMilliseconds(20), .awake) catch {};
        }
        try std.testing.expectEqual(@as(usize, 2), h.card_published.load(.acquire));
        h.mu.lockUncancelable(io);
        const cid = h.last_card_id;
        h.mu.unlock(io);
        try std.testing.expect(try warm_pool.runtime_asks.resolve(std.heap.page_allocator, &cid, "answer:{\"turn_stall\":[\"Finish turn & keep reply\"]}"));

        try h.expectInterrupt(&wd);
    }

    // Case 5: AGY transcript guard blocks while schedule timer is active and settles once final reply stalls.
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const brain = try tmp.dir.realPathFileAlloc(io, ".", a);
        defer a.free(brain);
        const sid = "wd-agy-test-sid";
        const logs_dir = try std.fs.path.join(a, &.{ brain, sid, ".system_generated", "logs" });
        defer a.free(logs_dir);
        try std.Io.Dir.cwd().createDirPath(io, logs_dir);
        const tr_path = try std.fs.path.join(a, &.{ logs_dir, "transcript.jsonl" });
        defer a.free(tr_path);
        const bg_log = try std.fs.path.join(a, &.{ brain, sid, "task-2.log" });
        defer a.free(bg_log);
        {
            var lf = try std.Io.Dir.cwd().createFile(io, bg_log, .{ .truncate = true });
            defer lf.close(io);
            try lf.writeStreamingAll(io, "log line 1\n");
        }
        var uri_buf: std.ArrayList(u8) = .empty;
        defer uri_buf.deinit(a);
        try uri_buf.appendSlice(a, "file:///");
        for (bg_log) |ch| {
            if (ch == '\\') try uri_buf.append(a, '/') else try uri_buf.append(a, ch);
        }

        var h: Harness = .{};
        var wd = TurnStallWatchdog.init(a, io, "agy", false, false, .{
            .poll_interval_ms = 20,
            .cmd_prompt_ms = 60,
            .no_tool_prompt_ms = 60,
            .grace_ms = 60,
            .no_tool_grace_ms = 60,
            .cancel_wait_ms = 50,
        });
        defer wd.deinit();
        wd.beginAgyTurn(brain, sid);
        wd.start(h.hooks());

        const init_lines = try std.fmt.allocPrint(
            a,
            "{{\"step_index\":2,\"type\":\"GENERIC\",\"status\":\"RUNNING\",\"content\":\"Tool is running as a background task with task id: sid/task-2\\nTask Description: rg -i foo -l\\nTask logs are available at: {s}\"}}\n" ++
                "{{\"step_index\":3,\"type\":\"GENERIC\",\"status\":\"RUNNING\",\"content\":\"Tool is running as a background task with task id: sid/task-3\\nTask Description: Timer: 60s, Prompt: poll CI\"}}\n" ++
                "{{\"step_index\":4,\"type\":\"PLANNER_RESPONSE\",\"status\":\"DONE\",\"input_tokens\":10,\"output_tokens\":25,\"content\":\"Waiting on CI timer\"}}\n",
            .{uri_buf.items},
        );
        defer a.free(init_lines);
        {
            var tf = try std.Io.Dir.cwd().createFile(io, tr_path, .{ .truncate = true });
            defer tf.close(io);
            try tf.writeStreamingAll(io, init_lines);
        }
        wd.syncOpenTools(.{ .command_count = 1, .other_count = 0, .sample_command = "run_command" });
        wd.noteReplyDelta("Waiting on CI timer");

        // Must NOT settle while schedule timer task-3 is still in active_bg_other!
        std.Io.sleep(io, .fromMilliseconds(140), .awake) catch {};
        try std.testing.expect(!wd.isSettled());

        // Timer fires + final no-tool reply written -> now only hung task-2 remains -> settles!
        const final_lines =
            "{\"step_index\":5,\"type\":\"SYSTEM_MESSAGE\",\"status\":\"DONE\",\"content\":\"[Message] sender=sid/task-3 content=poll CI\"}\n" ++
            "{\"step_index\":6,\"type\":\"PLANNER_RESPONSE\",\"status\":\"DONE\",\"input_tokens\":20,\"output_tokens\":40,\"content\":\"Final summary ready\"}\n";
        {
            var tf = try std.Io.Dir.cwd().openFile(io, tr_path, .{ .mode = .read_write });
            defer tf.close(io);
            const st = try tf.stat(io);
            try tf.writePositionalAll(io, final_lines, st.size);
        }
        wd.noteReplyDelta("Final summary ready");

        var waited: usize = 0;
        while (!wd.isSettled() and waited < 100) : (waited += 1) {
            std.Io.sleep(io, .fromMilliseconds(20), .awake) catch {};
        }
        try std.testing.expect(wd.isSettled());
        // Usage must NOT have been swallowed by background polling.
        const uev = wd.pollAgyUsage(true).?;
        try std.testing.expectEqual(@as(i64, 30), uev.input_tokens);
        try std.testing.expectEqual(@as(i64, 65), uev.output_tokens);
    }
}

test "small CPU increments accumulate and command timeouts do not affect tool-free turns" {
    const t = std.testing;
    var baseline = ProcTreeSample{ .available = true, .descendant_count = 1, .min_active_delta = 50 };
    var next = baseline;
    next.cpu_units = 30;
    try t.expect(!observeProcesses(&baseline, next));
    next.cpu_units = 60;
    try t.expect(observeProcesses(&baseline, next));
    try t.expect(!observeProcesses(&baseline, next));

    for ([_][]const u8{ "agy", "codex" }) |rt| {
        var wd = TurnStallWatchdog.init(t.allocator, t.io, rt, true, false, .{});
        defer wd.deinit();
        wd.noteReplyEnd(10);
        const idle = wd.evaluateCandidateLocked().?;
        try t.expectEqual(default_no_tool_prompt_ms, idle.prompt_ms);
        try t.expectEqual(default_no_tool_grace_ms, idle.grace_ms);
        wd.syncOpenTools(.{ .command_count = 1 });
        const cmd = wd.evaluateCandidateLocked().?;
        try t.expect(cmd.prompt_ms >= 300_000);
        try t.expect(cmd.grace_ms >= 120_000);
    }
}

test "macOS process sampler sees a single shell child" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    const io = std.testing.io;
    var child = try std.process.spawn(io, .{
        .argv = &.{ "/bin/sh", "-c", "/bin/sleep 5 & wait" },
        .pgid = thread_lock.child_pgid,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    defer child.kill(io);
    defer thread_lock.terminateChild(child.id.?, true);
    for (0..150) |_| {
        const sample = sampleDescendantProcessTree(child.id.?);
        if (sample.available and sample.descendant_count == 1) return;
        try io.sleep(.fromMilliseconds(10), .awake);
    }
    return error.MissingChildProcess;
}

test "sampleDescendantProcessTree samples real child process tree cleanly" {
    const io = std.testing.io;
    const argv: []const []const u8 = if (builtin.os.tag == .windows)
        &.{ "powershell.exe", "-NoProfile", "-Command", "Start-Sleep -Milliseconds 400" }
    else
        &.{ "/bin/sh", "-c", "sleep 0.4" };
    var child = std.process.spawn(io, .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .create_no_window = true,
    }) catch return error.SkipZigTest;
    defer child.kill(io);

    if (child.id) |pid| {
        const s1 = sampleDescendantProcessTree(pid);
        try std.testing.expect(s1.available);
    }
}
