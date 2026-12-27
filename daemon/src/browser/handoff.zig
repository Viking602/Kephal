//! One transfer per browser thread. All state, including the transition from
//! checking busy tabs to blocking agent tools, is protected by BrowserManager.mu.
//! Only the desktop can return control. A cancelled waiter owns no permissions.
const std = @import("std");
const shared = @import("shared");
const browser = @import("browser.zig");
const Manager = browser.BrowserManager;
const Tab = browser.BrowserTabState;
const S = []const u8;
const Allocator = std.mem.Allocator;
pub const Id = [32]u8;

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

const Request = struct {
    thread: []u8,
    id: Id,
    reveal: u64,
    reason: []u8,
    run_id: []u8,
    taken_over: bool,
    state: union(enum) { pending, returned: u64, stopped } = .pending,

    fn deinit(r: Request, a: Allocator) void {
        a.free(r.thread);
        a.free(r.reason);
        a.free(r.run_id);
    }
};

pub const Result = union(enum) {
    pending: Id,
    returned: u64,
};

pub const Control = struct {
    // One entry per browser thread. A stop is remembered for the owner run
    // so reconnecting clients cannot mistake it for a return or retry input.
    requests: std.ArrayList(Request) = .empty,
    changed: std.Io.Condition = .init,

    pub fn deinit(c: *Control, a: Allocator) void {
        for (c.requests.items) |request| request.deinit(a);
        c.requests.deinit(a);
    }

    fn find(c: *const Control, thread: S) ?*Request {
        for (c.requests.items) |*r| if (std.mem.eql(u8, r.thread, thread)) return r;
        return null;
    }

    pub fn startLocked(c: *Control, a: Allocator, thread: S, tab_id: u64, reason: S, run_id: S, taken_over: bool) !Id {
        try c.checkAgentLocked(thread);
        var random: [16]u8 = undefined;
        try io().randomSecure(&random);
        const id = std.fmt.bytesToHex(random, .lower);
        const text = try a.dupe(u8, reason);
        errdefer a.free(text);
        const run = try a.dupe(u8, run_id);
        errdefer a.free(run);
        if (c.find(thread)) |r| {
            a.free(r.reason);
            a.free(r.run_id);
            r.* = .{ .thread = r.thread, .reason = text, .id = id, .reveal = tab_id, .run_id = run, .taken_over = taken_over };
        } else {
            const owner = try a.dupe(u8, thread);
            errdefer a.free(owner);
            try c.requests.append(a, .{ .id = id, .thread = owner, .reveal = tab_id, .reason = text, .run_id = run, .taken_over = taken_over });
        }
        return id;
    }

    pub fn pendingLocked(c: *const Control, thread: S) ?shared.protocol.BrowserHandoff {
        const r = c.find(thread) orelse return null;
        if (r.state != .pending) return null;
        return .{ .id = &r.id, .tab_id = r.reveal, .reason = r.reason, .run_id = r.run_id, .taken_over = r.taken_over };
    }

    pub fn agentLocked(c: *const Control, thread: S) ?shared.protocol.BrowserAgentControl {
        const r = c.find(thread) orelse return null;
        if (r.state != .returned) return null;
        return .{ .id = &r.id, .tab_id = r.state.returned, .run_id = r.run_id };
    }

    pub fn userPageLocked(c: *const Control, thread: S) ?u64 {
        const r = c.find(thread) orelse return null;
        return if (r.state == .returned) r.state.returned else null;
    }

    pub fn checkAgentLocked(c: *const Control, thread: S) !void {
        const r = c.find(thread) orelse return;
        switch (r.state) {
            .pending => return error.UserInControl,
            .stopped => return error.BrowserTaskStopped,
            .returned => {},
        }
    }

    pub fn stoppedLocked(c: *const Control, thread: S) bool {
        const r = c.find(thread) orelse return false;
        return r.state == .stopped;
    }

    pub fn revealLocked(c: *Control, thread: S, id: u64) void {
        const r = c.find(thread) orelse return;
        if (r.state == .pending) r.reveal = id;
    }

    /// A closed tab must never cause the wait to succeed. If another tab in
    /// the task survives, keep it under human control and let the user finish.
    pub fn closedLocked(c: *Control, a: Allocator, tab: Tab, tabs: []const Tab) void {
        for (c.requests.items, 0..) |*r, i| {
            if (!std.mem.eql(u8, r.thread, tab.thread_id)) continue;
            if (r.state == .stopped) {
                // A bound task stays stopped even if the user closes every
                // tab. Standalone clients can start fresh after the last tab.
                if (r.run_id.len != 0) return;
                for (tabs) |other| if (std.mem.eql(u8, r.thread, other.thread_id)) return;
            } else if (r.state == .returned) {
                if (r.state.returned != tab.tab_id) return;
            } else {
                if (r.reveal != tab.tab_id) return;
                for (tabs) |other| if (std.mem.eql(u8, r.thread, other.thread_id)) {
                    r.reveal = other.tab_id;
                    return;
                };
            }
            c.requests.swapRemove(i).deinit(a);
            c.changed.broadcast(io());
            return;
        }
    }
};

pub fn userInControl(bm: *Manager, thread: S) bool {
    bm.mu.lockUncancelable(io());
    defer bm.mu.unlock(io());
    return bm.control.pendingLocked(thread) != null;
}

pub fn checkAgent(bm: *Manager, thread: S) !void {
    bm.mu.lockUncancelable(io());
    defer bm.mu.unlock(io());
    try bm.control.checkAgentLocked(thread);
}

pub fn taskStopped(bm: *Manager, thread: S) bool {
    bm.mu.lockUncancelable(io());
    defer bm.mu.unlock(io());
    return bm.control.stoppedLocked(thread);
}

/// Only a different live run can retire the previous run's stop. The owner
/// is read by the daemon from its lease, never from an MCP argument.
pub fn checkNewRun(bm: *Manager, thread: S, run_id: S) !void {
    bm.mu.lockUncancelable(io());
    defer bm.mu.unlock(io());
    for (bm.control.requests.items, 0..) |r, i| {
        if (!std.mem.eql(u8, r.thread, thread) or r.state != .stopped) continue;
        if (run_id.len == 0 or std.mem.eql(u8, r.run_id, run_id)) return error.BrowserTaskStopped;
        bm.control.requests.swapRemove(i).deinit(bm.allocator);
        return;
    }
}

pub fn begin(bm: *Manager, thread: S, tab_id: u64, message: S) !Id {
    return beginForRun(bm, thread, tab_id, message, "");
}

pub fn beginForRun(bm: *Manager, thread: S, tab_id: u64, message: S, run_id: S) !Id {
    const reason = std.mem.trim(u8, message, " \t\r\n");
    if (thread.len == 0 or tab_id == 0 or reason.len == 0 or reason.len > 1024 or
        (std.unicode.utf8CountCodepoints(reason) catch return error.InvalidArgs) > 256) return error.InvalidArgs;
    for (reason) |ch| if (std.ascii.isControl(ch)) return error.InvalidArgs;

    bm.mu.lockUncancelable(io());
    defer bm.mu.unlock(io());
    return startLocked(bm, thread, tab_id, reason, run_id, false);
}

/// An explicit desktop takeover creates a new wait. A late return from the
/// previous overlay cannot release it, even on the same page and run.
pub fn takeControl(bm: *Manager, p: shared.protocol.BrowserTakeControl, run_id: S) !void {
    bm.mu.lockUncancelable(io());
    defer bm.mu.unlock(io());
    const prev = bm.control.agentLocked(p.thread_id) orelse return error.StaleHandoff;
    if (!std.mem.eql(u8, prev.id, p.handoff_id) or !std.mem.eql(u8, prev.run_id, run_id))
        return error.StaleHandoff;
    _ = try startLocked(bm, p.thread_id, p.tab_id, "", run_id, true);
}

fn startLocked(bm: *Manager, thread: S, tab_id: u64, reason: S, run_id: S, taken_over: bool) !Id {
    const first = bm.findTabLocked(tab_id) orelse return error.TabNotFound;
    if (!std.mem.eql(u8, first.thread_id, thread)) return error.TabNotFound;
    for (bm.tabs.items) |t| {
        if (std.mem.eql(u8, t.thread_id, thread) and (t.tool_busy or t.capture_busy)) return error.TabBusy;
    }
    const id = try bm.control.startLocked(bm.allocator, thread, tab_id, reason, run_id, taken_over);
    bm.setHumanControlLocked(thread, true);
    bm.revision += 1;
    bm.control.changed.broadcast(io());
    return id;
}

/// When resuming an interrupted wait, bind to the current request once. A
/// later transfer, even on the same page, cannot satisfy this wait.
pub fn current(bm: *Manager, thread: S) !Id {
    bm.mu.lockUncancelable(io());
    defer bm.mu.unlock(io());
    const r = bm.control.find(thread) orelse return error.NoHandoff;
    return r.id;
}

/// MCP waits in short, interruptible IPC calls. This also bounds the lifetime
/// of the daemon worker if a bridge is killed without an EOF or cancellation.
pub fn wait(bm: *Manager, thread: S, id: Id, stopping: *const std.atomic.Value(bool), sliced: bool) !Result {
    bm.mu.lockUncancelable(io());
    defer bm.mu.unlock(io());
    const deadline = std.Io.Clock.awake.now(io()).toMilliseconds() + 2000;
    while (!stopping.load(.acquire)) {
        const r = bm.control.find(thread) orelse return error.HandoffEnded;
        if (!std.mem.eql(u8, &id, &r.id)) return error.HandoffEnded;
        switch (r.state) {
            .stopped => return error.BrowserTaskStopped,
            .returned => |tab| return .{ .returned = tab },
            .pending => {},
        }
        const left = if (sliced) deadline - std.Io.Clock.awake.now(io()).toMilliseconds() else 2000;
        if (left <= 0) return .{ .pending = id };
        bm.control.changed.waitTimeout(io(), &bm.mu, .{ .duration = .{ .raw = .fromMilliseconds(left), .clock = .awake } }) catch |err| {
            if (err != error.Timeout) return err;
        };
    }
    return error.HandoffEnded;
}

pub fn returnControl(bm: *Manager, p: shared.protocol.BrowserReturnControl) !void {
    bm.mu.lockUncancelable(io());
    defer bm.mu.unlock(io());
    const r = bm.control.find(p.thread_id) orelse return error.NoHandoff;
    if (r.state != .pending or !std.mem.eql(u8, &r.id, p.handoff_id)) return error.StaleHandoff;
    const chosen = bm.findTabLocked(p.tab_id) orelse return error.TabNotFound;
    if (!std.mem.eql(u8, chosen.thread_id, p.thread_id)) return error.TabNotFound;
    r.state = .{ .returned = p.tab_id };
    finishLocked(bm, r);
}

/// Stop the displayed task, whether a person is working or the agent has
/// resumed. A pending waiter must wake without receiving a page or access.
pub fn stopTask(bm: *Manager, p: shared.protocol.BrowserStopTask, run_id: S) !void {
    bm.mu.lockUncancelable(io());
    defer bm.mu.unlock(io());
    const r = bm.control.find(p.thread_id) orelse return error.NoHandoff;
    if (r.state == .stopped or !std.mem.eql(u8, &r.id, p.handoff_id) or
        !std.mem.eql(u8, r.run_id, run_id)) return error.StaleHandoff;
    const chosen = bm.findTabLocked(p.tab_id) orelse return error.TabNotFound;
    if (!std.mem.eql(u8, chosen.thread_id, p.thread_id)) return error.TabNotFound;
    r.state = .stopped;
    finishLocked(bm, r);
    bm.cdp_cv.broadcast(io());
}

fn finishLocked(bm: *Manager, r: *Request) void {
    // Expire old refs and in-flight agent handles even when the document
    // itself did not change. The user's open tabs remain intact.
    for (bm.tabs.items) |*tab| {
        if (!std.mem.eql(u8, tab.thread_id, r.thread)) continue;
        tab.refs.clear(bm.allocator);
        tab.control_epoch +%= 1;
    }
    bm.setHumanControlLocked(r.thread, false);
    bm.allocator.free(r.reason);
    r.reason = &.{};
    bm.revision += 1;
    bm.control.changed.broadcast(io());
}
