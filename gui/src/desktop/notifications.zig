//! Cross-platform native desktop notification engine (1:1 parity with `main:internal/ui/desktop_notifications.go`).
//! Tracks snapshot transitions (agent/review runs, pending approvals, requestUserInput,
//! async_user_input, and collaborative tasks), redacts sensitive tokens, deduplicates with
//! a 512-entry FIFO key ring, suppresses notifications while actively viewing the same
//! thread in the foreground, delivers via native OS notification centers (UNUserNotificationCenter
//! on macOS, WinRT ToastNotificationManager on Windows, D-Bus/notify-send on Linux), and
//! routes click activations back to the originating thread.
const std = @import("std");
const platform = @import("ui").platform;
const protocol = @import("app").protocol;

pub const EventKind = enum {
    completed,
    waiting_input,
    err,
    test_notice,

    pub fn wireName(self: EventKind) []const u8 {
        return switch (self) {
            .completed => "completed",
            .waiting_input => "waiting_input",
            .err => "error",
            .test_notice => "test",
        };
    }
};

pub const Notification = struct {
    id: []const u8,
    key: []const u8,
    kind: EventKind,
    thread_id: []const u8,
    title: []const u8,
    subtitle: []const u8,
    body: []const u8,
    urgency: platform.NotifyUrgency = .normal,
    silent: bool = false,
};

pub const ViewContext = struct {
    active_thread: []const u8 = "",
    zh: bool = false,
    window_focused: bool = true,
    window_minimized: bool = false,
    settings_open: bool = false,
    in_chat_mode: bool = true,
    uses_sessions: bool = false,
    live_window: bool = false,
};

pub const OutcomeEvent = struct {
    tag: u64,
    outcome: platform.NotifyOutcome,
};

pub const DrainedOutcome = struct {
    is_test: bool,
    outcome: platform.NotifyOutcome,
    denied_changed: bool,
};

pub const id_prefix = "kephal-notify|";
const max_sent_keys: usize = 512;
const pending_ttl_ms: u64 = 15_000;
const body_max_runes: usize = 110;
const sub_max_runes: usize = 64;
const proj_max_runes: usize = 28;
pub const test_tag_bit: u64 = @as(u64, 1) << 63;

pub const DeliverOverrideFn = *const fn (?*anyopaque, Notification) platform.NotifyOutcome;

const SpinLock = struct {
    locked: std.atomic.Value(bool) = .init(false),
    fn lock(self: *SpinLock) void {
        while (self.locked.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
            std.atomic.spinLoopHint();
        }
    }
    fn unlock(self: *SpinLock) void {
        self.locked.store(false, .release);
    }
};

pub const Engine = struct {
    a: std.mem.Allocator,
    window_focused: bool = true,
    initialized: bool = false,
    seeded_at_unix_sec: i64 = 0,
    known_runs: std.StringHashMapUnmanaged([]u8) = .empty,
    seen_approvals: std.StringHashMapUnmanaged(void) = .empty,
    seen_async_asks: std.StringHashMapUnmanaged(void) = .empty,
    seeded_async_threads: std.StringHashMapUnmanaged(void) = .empty,
    task_states: std.StringHashMapUnmanaged([]u8) = .empty,
    sent_keys: std.StringHashMapUnmanaged(void) = .empty,
    sent_order: std.ArrayList([]u8) = .empty,

    pending_thread_id: ?[]u8 = null,
    pending_at_ms: u64 = 0,

    cb_mu: SpinLock = .{},
    pending_outcomes: std.ArrayList(OutcomeEvent) = .empty,
    pending_clicks: std.ArrayList([]u8) = .empty,

    os_denied: bool = false,
    next_tag: u64 = 1,

    deliver_override: ?DeliverOverrideFn = null,
    deliver_ctx: ?*anyopaque = null,
    now_ms_override: ?*const fn () u64 = null,
    now_unix_sec_override: ?*const fn () i64 = null,

    pub fn init(a: std.mem.Allocator) Engine {
        return .{ .a = a };
    }

    pub fn deinit(self: *Engine) void {
        freeStringMapValues(self.a, &self.known_runs);
        freeStringSet(self.a, &self.seen_approvals);
        freeStringSet(self.a, &self.seen_async_asks);
        freeStringSet(self.a, &self.seeded_async_threads);
        freeStringMapValues(self.a, &self.task_states);
        for (self.sent_order.items) |k| self.a.free(k);
        self.sent_order.deinit(self.a);
        self.sent_keys.deinit(self.a);
        if (self.pending_thread_id) |tid| self.a.free(tid);
        self.pending_outcomes.deinit(self.a);
        for (self.pending_clicks.items) |cid| self.a.free(cid);
        self.pending_clicks.deinit(self.a);
    }

    fn nowMs(self: *const Engine) u64 {
        if (self.now_ms_override) |f| return f();
        return platform.tickMs();
    }

    fn nowUnixSec(self: *const Engine) i64 {
        if (self.now_unix_sec_override) |f| return f();
        return std.Io.Clock.real.now(std.Io.Threaded.global_single_threaded.io()).toSeconds();
    }

    /// Thread-safe callback invoked from OS notification center completion handlers.
    pub fn recordOutcome(self: *Engine, tag: u64, outcome: platform.NotifyOutcome) void {
        self.cb_mu.lock();
        defer self.cb_mu.unlock();
        self.pending_outcomes.append(self.a, .{ .tag = tag, .outcome = outcome }) catch {};
    }

    /// Thread-safe callback invoked when the user clicks an OS notification banner.
    pub fn recordClick(self: *Engine, notif_id: []const u8) void {
        if (notif_id.len == 0) return;
        const copy = self.a.dupe(u8, notif_id) catch return;
        self.cb_mu.lock();
        defer self.cb_mu.unlock();
        self.pending_clicks.append(self.a, copy) catch {
            self.a.free(copy);
        };
    }

    pub fn takePendingOutcomes(self: *Engine, out: *std.ArrayList(DrainedOutcome), a: std.mem.Allocator) void {
        var raw: std.ArrayList(OutcomeEvent) = .empty;
        defer raw.deinit(self.a);
        {
            self.cb_mu.lock();
            defer self.cb_mu.unlock();
            std.mem.swap(std.ArrayList(OutcomeEvent), &raw, &self.pending_outcomes);
        }
        for (raw.items) |ev| {
            const is_test = (ev.tag & test_tag_bit) != 0;
            const prev_denied = self.os_denied;
            if (ev.outcome == .ok and self.os_denied) {
                self.os_denied = false;
            } else if (ev.outcome == .denied and !self.os_denied) {
                self.os_denied = true;
            }
            out.append(a, .{
                .is_test = is_test,
                .outcome = ev.outcome,
                .denied_changed = self.os_denied != prev_denied,
            }) catch {};
        }
    }

    pub fn takePendingClicks(self: *Engine, out: *std.ArrayList([]u8), a: std.mem.Allocator) void {
        var raw: std.ArrayList([]u8) = .empty;
        defer raw.deinit(self.a);
        {
            self.cb_mu.lock();
            defer self.cb_mu.unlock();
            std.mem.swap(std.ArrayList([]u8), &raw, &self.pending_clicks);
        }
        for (raw.items) |id_bytes| {
            defer self.a.free(id_bytes);
            if (parseNotificationId(a, id_bytes)) |tid| {
                out.append(a, tid) catch a.free(tid);
            }
        }
    }

    pub fn setPendingThread(self: *Engine, thread_id: []const u8) void {
        const trimmed = std.mem.trim(u8, thread_id, " \t\r\n");
        if (self.pending_thread_id) |old| {
            self.a.free(old);
            self.pending_thread_id = null;
            self.pending_at_ms = 0;
        }
        if (trimmed.len == 0) return;
        self.pending_thread_id = self.a.dupe(u8, trimmed) catch return;
        self.pending_at_ms = self.nowMs();
    }

    pub fn clearPendingThread(self: *Engine, match: []const u8) void {
        if (self.pending_thread_id) |cur| {
            if (match.len == 0 or std.mem.eql(u8, cur, match)) {
                self.a.free(cur);
                self.pending_thread_id = null;
                self.pending_at_ms = 0;
            }
        }
    }

    pub fn peekPendingThread(self: *Engine) ?[]const u8 {
        const cur = self.pending_thread_id orelse return null;
        if (self.nowMs() -| self.pending_at_ms > pending_ttl_ms) {
            self.clearPendingThread("");
            return null;
        }
        return cur;
    }

    pub fn observeSnapshot(
        self: *Engine,
        snap: protocol.Snapshot,
        ctx: ViewContext,
        cfg: protocol.NotificationConfig,
    ) void {
        var arena = std.heap.ArenaAllocator.init(self.a);
        defer arena.deinit();
        const ta = arena.allocator();

        const runs = snap.Runs orelse &.{};
        const approvals = snap.Approvals orelse &.{};
        const threads = snap.Threads orelse &.{};
        const projects = snap.Projects orelse &.{};
        const tasks = snap.Tasks orelse &.{};

        // Initial seed is completely silent so historical runs, tasks, and pending prompts
        // already present at startup never generate spurious notifications.
        if (!self.initialized) {
            self.initialized = true;
            self.seeded_at_unix_sec = self.nowUnixSec();
            for (runs) |run| self.rememberMap(&self.known_runs, run.ID, run.State) catch {};
            for (approvals) |ap| {
                if (isApprovalPending(ap)) self.rememberSet(&self.seen_approvals, ap.ID) catch {};
            }
            for (tasks) |task| self.rememberMap(&self.task_states, task.ID, task.State) catch {};
            self.seedTimelineAsyncAsks(ta, snap, ctx.active_thread);
            return;
        }

        // Track active/queued runs per thread and latest run per thread.
        var thread_has_active: std.StringHashMapUnmanaged(void) = .empty;
        var latest_run: std.StringHashMapUnmanaged([]const u8) = .empty;
        for (runs) |run| {
            if (run.ThreadID.len == 0) continue;
            if (!latest_run.contains(run.ThreadID)) {
                latest_run.put(ta, run.ThreadID, run.ID) catch {};
            }
            if (isPendingOrRunningRunState(run.State)) {
                thread_has_active.put(ta, run.ThreadID, {}) catch {};
            }
        }

        var active_or_transitioned: std.StringHashMapUnmanaged(void) = .empty;
        var ait = thread_has_active.keyIterator();
        while (ait.next()) |tid| active_or_transitioned.put(ta, tid.*, {}) catch {};

        const silent = cfg.mute_sound;

        // 1. Agent / review run state transitions.
        for (runs) |run| {
            const prev_opt = self.known_runs.get(run.ID);
            const prev_copy = if (prev_opt) |p| ta.dupe(u8, p) catch "" else "";
            const seen = prev_opt != null;
            self.rememberMap(&self.known_runs, run.ID, run.State) catch {};

            if (run.TaskID.len > 0 or !isNotifiableRunKind(run.Kind)) continue;
            const thread = findThread(threads, run.ThreadID) orelse continue;
            if (isInternalNotificationThread(thread)) continue;

            var transitioned = seen and isPendingOrRunningRunState(prev_copy) and !std.ascii.eqlIgnoreCase(prev_copy, run.State);
            if (!transitioned and !seen) {
                if (latest_run.get(run.ThreadID)) |lid| {
                    if (std.mem.eql(u8, lid, run.ID)) {
                        const ts_str = if (run.FinishedAt.len > 0) run.FinishedAt else run.CreatedAt;
                        if (parseRfc3339Sec(ts_str)) |ts| {
                            if (ts >= self.seeded_at_unix_sec - 2) transitioned = true;
                        }
                    }
                }
            }
            if (!transitioned) continue;
            active_or_transitioned.put(ta, run.ThreadID, {}) catch {};

            if (std.ascii.eqlIgnoreCase(run.State, "completed") or std.ascii.eqlIgnoreCase(run.State, "done")) {
                if (thread_has_active.contains(run.ThreadID)) continue;
                var body = findAssistantSnippet(ta, snap, ctx.active_thread, run.ThreadID, run.ID, run.Detail);
                if (body.len == 0) body = loc(ctx.zh, "Click to open the session and review the result.", "点击返回会话查看结果。");
                const nid = formatNotificationId(ta, run.ThreadID, .completed, run.ID) catch continue;
                const key = std.fmt.allocPrint(ta, "run:{s}:completed", .{run.ID}) catch continue;
                const subtitle = formatThreadSubtitle(ta, thread, projects, ctx.zh);
                self.deliver(cfg, ctx, .{
                    .id = nid,
                    .key = key,
                    .kind = .completed,
                    .thread_id = run.ThreadID,
                    .title = loc(ctx.zh, "Agent task completed", "Agent 任务已完成"),
                    .subtitle = subtitle,
                    .body = body,
                    .urgency = .normal,
                    .silent = silent,
                });
            } else if (std.ascii.eqlIgnoreCase(run.State, "failed") or std.ascii.eqlIgnoreCase(run.State, "error") or std.ascii.eqlIgnoreCase(run.State, "needs_reconcile")) {
                const is_reconcile = std.ascii.eqlIgnoreCase(run.State, "needs_reconcile");
                const title = if (is_reconcile)
                    loc(ctx.zh, "Agent task needs attention", "Agent 任务需要处理")
                else
                    loc(ctx.zh, "Agent task failed", "Agent 任务执行失败");
                var body = sanitizeText(ta, run.Detail, body_max_runes) catch "";
                if (body.len == 0) body = loc(ctx.zh, "Click to open the session and inspect the error.", "点击返回会话查看错误详情。");
                const nid = formatNotificationId(ta, run.ThreadID, .err, run.ID) catch continue;
                const key = std.fmt.allocPrint(ta, "run:{s}:{s}", .{ run.ID, run.State }) catch continue;
                const subtitle = formatThreadSubtitle(ta, thread, projects, ctx.zh);
                self.deliver(cfg, ctx, .{
                    .id = nid,
                    .key = key,
                    .kind = .err,
                    .thread_id = run.ThreadID,
                    .title = title,
                    .subtitle = subtitle,
                    .body = body,
                    .urgency = .critical,
                    .silent = silent,
                });
            }
        }

        // 2. Pending approvals & blocking user input requests.
        var live_approvals: std.StringHashMapUnmanaged(void) = .empty;
        for (approvals) |ap| {
            if (!isApprovalPending(ap)) continue;
            live_approvals.put(ta, ap.ID, {}) catch {};
            if (self.seen_approvals.contains(ap.ID)) continue;
            self.rememberSet(&self.seen_approvals, ap.ID) catch {};

            const thread = findThread(threads, ap.ThreadID) orelse continue;
            if (isApprovalIgnoredThread(thread)) continue;

            const copy = approvalNotificationCopy(ta, ap, ctx.zh);
            const nid = formatNotificationId(ta, ap.ThreadID, .waiting_input, ap.ID) catch continue;
            const key = std.fmt.allocPrint(ta, "approval:{s}", .{ap.ID}) catch continue;
            const subtitle = formatThreadSubtitle(ta, thread, projects, ctx.zh);
            self.deliver(cfg, ctx, .{
                .id = nid,
                .key = key,
                .kind = .waiting_input,
                .thread_id = ap.ThreadID,
                .title = copy.title,
                .subtitle = subtitle,
                .body = copy.body,
                .urgency = .normal,
                .silent = silent,
            });
        }
        pruneStringSet(self.a, &self.seen_approvals, &live_approvals);

        // 3. Non-blocking async_user_input entries on loaded timelines.
        self.observeTimelineAsyncAsks(ta, snap, ctx, cfg, threads, projects, &active_or_transitioned);

        // 4. Collaborative Task transitions (only for tasks previously observed active).
        for (tasks) |task| {
            const prev_opt = self.task_states.get(task.ID);
            const prev_copy = if (prev_opt) |p| ta.dupe(u8, p) catch "" else "";
            const seen = prev_opt != null;
            self.rememberMap(&self.task_states, task.ID, task.State) catch {};

            if (!seen or !isActiveTaskState(prev_copy) or std.ascii.eqlIgnoreCase(prev_copy, task.State)) continue;
            const target_tid = taskNotificationThreadID(task, threads) orelse continue;
            const target_thread = findThread(threads, target_tid) orelse continue;

            const base_sub = formatThreadSubtitle(ta, target_thread, projects, ctx.zh);
            const task_title = sanitizeText(ta, task.Title, sub_max_runes) catch "";
            const subtitle = if (task_title.len > 0 and !std.ascii.eqlIgnoreCase(task_title, target_thread.Title))
                sanitizeText(ta, std.fmt.allocPrint(ta, "{s} · {s}", .{ base_sub, task_title }) catch base_sub, sub_max_runes) catch base_sub
            else
                base_sub;

            if (std.ascii.eqlIgnoreCase(task.State, "ready") or std.ascii.eqlIgnoreCase(task.State, "accepted")) {
                const accepted = std.ascii.eqlIgnoreCase(task.State, "accepted");
                const title = if (accepted) loc(ctx.zh, "Task completed", "任务完成") else loc(ctx.zh, "Task ready for review", "任务已就绪");
                var body = sanitizeText(ta, task.Detail, body_max_runes) catch "";
                if (body.len == 0) body = loc(ctx.zh, "Click to open the session and review the task.", "点击返回会话查看任务结果。");
                const nid = formatNotificationId(ta, target_tid, .completed, task.ID) catch continue;
                const key = std.fmt.allocPrint(ta, "task:{s}:{s}", .{ task.ID, task.State }) catch continue;
                self.deliver(cfg, ctx, .{
                    .id = nid,
                    .key = key,
                    .kind = .completed,
                    .thread_id = target_tid,
                    .title = title,
                    .subtitle = subtitle,
                    .body = body,
                    .urgency = .normal,
                    .silent = silent,
                });
            } else if (std.ascii.eqlIgnoreCase(task.State, "blocked") or std.ascii.eqlIgnoreCase(task.State, "needs_reconcile")) {
                const reconcile = std.ascii.eqlIgnoreCase(task.State, "needs_reconcile");
                const title = if (reconcile) loc(ctx.zh, "Task needs attention", "任务需要处理") else loc(ctx.zh, "Task blocked", "任务已阻塞");
                var body = sanitizeText(ta, task.Detail, body_max_runes) catch "";
                if (body.len == 0) body = loc(ctx.zh, "Click to open the session and inspect the issue.", "点击返回会话查看异常详情。");
                const nid = formatNotificationId(ta, target_tid, .err, task.ID) catch continue;
                const key = std.fmt.allocPrint(ta, "task:{s}:{s}", .{ task.ID, task.State }) catch continue;
                self.deliver(cfg, ctx, .{
                    .id = nid,
                    .key = key,
                    .kind = .err,
                    .thread_id = target_tid,
                    .title = title,
                    .subtitle = subtitle,
                    .body = body,
                    .urgency = .critical,
                    .silent = silent,
                });
            }
        }
    }

    pub fn sendTest(self: *Engine, cfg: protocol.NotificationConfig, zh: bool, live_window: bool) void {
        var arena = std.heap.ArenaAllocator.init(self.a);
        defer arena.deinit();
        const ta = arena.allocator();
        const event_id = std.fmt.allocPrint(ta, "test-{d}", .{self.nowMs()}) catch "test";
        const nid = formatNotificationId(ta, "", .test_notice, event_id) catch "kephal-notify||test|test";
        self.deliver(cfg, .{ .zh = zh, .live_window = live_window }, .{
            .id = nid,
            .key = "",
            .kind = .test_notice,
            .thread_id = "",
            .title = loc(zh, "Kephal notifications enabled", "Kephal 桌面通知已就绪"),
            .subtitle = loc(zh, "Desktop notifications", "桌面通知"),
            .body = loc(
                zh,
                "You will be notified here when Agent tasks finish, wait for input, or encounter errors.",
                "当 Agent 任务完成、等待输入或遇到错误时，将通过系统通知提醒你。",
            ),
            .urgency = .normal,
            .silent = cfg.mute_sound,
        });
    }

    fn deliver(self: *Engine, cfg: protocol.NotificationConfig, ctx: ViewContext, n: Notification) void {
        if (!allowsKind(cfg, n.kind)) return;
        if (n.kind != .test_notice and isViewingThreadInForeground(ctx, n.thread_id)) return;
        if (!self.markSent(n.key)) return;

        var tag = self.next_tag;
        self.next_tag +%= 1;
        if (self.next_tag == 0) self.next_tag = 1;
        if (n.kind == .test_notice) tag |= test_tag_bit;

        if (self.deliver_override) |override| {
            const outcome = override(self.deliver_ctx, n);
            self.recordOutcome(tag, outcome);
            return;
        }
        if (!ctx.live_window) {
            // Headless tests without a live OS window never spam the host OS Notification Center.
            if (n.kind == .test_notice) self.recordOutcome(tag, .ok);
            return;
        }

        platform.notifyAsync(self.a, .{
            .id = n.id,
            .title = n.title,
            .subtitle = n.subtitle,
            .body = n.body,
            .group = n.thread_id,
            .action_label = loc(ctx.zh, "Open", "打开"),
            .urgency = n.urgency,
            .silent = n.silent,
        }, tag);
    }

    fn seedTimelineAsyncAsks(self: *Engine, ta: std.mem.Allocator, snap: protocol.Snapshot, active_thread: []const u8) void {
        if (active_thread.len > 0) if (snap.Timeline) |entries| {
            self.rememberSet(&self.seeded_async_threads, active_thread) catch {};
            var asks: std.ArrayList(protocol.Entry) = .empty;
            collectPendingAsyncAsks(ta, entries, &asks);
            for (asks.items) |e| {
                const k = std.fmt.allocPrint(ta, "{s}/{s}", .{ active_thread, e.ID }) catch continue;
                self.rememberSet(&self.seen_async_asks, k) catch {};
            }
        };
        if (snap.ExtraTimelines) |extra| {
            var it = extra.map.iterator();
            while (it.next()) |kv| {
                const tid = kv.key_ptr.*;
                const entries = kv.value_ptr.Entries orelse continue;
                self.rememberSet(&self.seeded_async_threads, tid) catch {};
                var asks: std.ArrayList(protocol.Entry) = .empty;
                collectPendingAsyncAsks(ta, entries, &asks);
                for (asks.items) |e| {
                    const k = std.fmt.allocPrint(ta, "{s}/{s}", .{ tid, e.ID }) catch continue;
                    self.rememberSet(&self.seen_async_asks, k) catch {};
                }
            }
        }
    }

    fn observeTimelineAsyncAsks(
        self: *Engine,
        ta: std.mem.Allocator,
        snap: protocol.Snapshot,
        ctx: ViewContext,
        cfg: protocol.NotificationConfig,
        threads: []const protocol.Thread,
        projects: []const protocol.Project,
        active_or_transitioned: *const std.StringHashMapUnmanaged(void),
    ) void {
        if (ctx.active_thread.len > 0) if (snap.Timeline) |entries| {
            self.checkThreadAsyncAsks(ta, ctx.active_thread, entries, ctx, cfg, threads, projects, active_or_transitioned);
        };
        if (snap.ExtraTimelines) |extra| {
            var it = extra.map.iterator();
            while (it.next()) |kv| {
                const tid = kv.key_ptr.*;
                if (std.mem.eql(u8, tid, ctx.active_thread)) continue;
                const entries = kv.value_ptr.Entries orelse continue;
                self.checkThreadAsyncAsks(ta, tid, entries, ctx, cfg, threads, projects, active_or_transitioned);
            }
        }
    }

    fn checkThreadAsyncAsks(
        self: *Engine,
        ta: std.mem.Allocator,
        tid: []const u8,
        entries: []const protocol.Entry,
        ctx: ViewContext,
        cfg: protocol.NotificationConfig,
        threads: []const protocol.Thread,
        projects: []const protocol.Project,
        active_or_transitioned: *const std.StringHashMapUnmanaged(void),
    ) void {
        const thread = findThread(threads, tid) orelse return;
        if (isInternalNotificationThread(thread)) return;
        var asks: std.ArrayList(protocol.Entry) = .empty;
        collectPendingAsyncAsks(ta, entries, &asks);
        if (!self.seeded_async_threads.contains(tid)) {
            self.rememberSet(&self.seeded_async_threads, tid) catch {};
            if (!active_or_transitioned.contains(tid)) {
                for (asks.items) |e| {
                    const k = std.fmt.allocPrint(ta, "{s}/{s}", .{ tid, e.ID }) catch continue;
                    self.rememberSet(&self.seen_async_asks, k) catch {};
                }
                return;
            }
        }
        for (asks.items) |e| {
            const k = std.fmt.allocPrint(ta, "{s}/{s}", .{ tid, e.ID }) catch continue;
            if (self.seen_async_asks.contains(k)) continue;
            self.rememberSet(&self.seen_async_asks, k) catch {};
            var body = parseQuestionSnippet(ta, e.Text);
            if (body.len == 0) body = loc(ctx.zh, "Click to answer and continue the session.", "点击返回会话补充信息以继续执行。");
            const nid = formatNotificationId(ta, tid, .waiting_input, e.ID) catch continue;
            const key = std.fmt.allocPrint(ta, "async:{s}", .{k}) catch continue;
            const subtitle = formatThreadSubtitle(ta, thread, projects, ctx.zh);
            self.deliver(cfg, ctx, .{
                .id = nid,
                .key = key,
                .kind = .waiting_input,
                .thread_id = tid,
                .title = loc(ctx.zh, "Agent needs your input", "Agent 等待你的回复"),
                .subtitle = subtitle,
                .body = body,
                .urgency = .normal,
                .silent = cfg.mute_sound,
            });
        }
    }

    fn markSent(self: *Engine, key: []const u8) bool {
        if (key.len == 0) return true;
        if (self.sent_keys.contains(key)) return false;
        const owned = self.a.dupe(u8, key) catch return true;
        self.sent_keys.put(self.a, owned, {}) catch {
            self.a.free(owned);
            return true;
        };
        self.sent_order.append(self.a, owned) catch {};
        if (self.sent_order.items.len > max_sent_keys) {
            const drop = self.sent_order.orderedRemove(0);
            _ = self.sent_keys.remove(drop);
            self.a.free(drop);
        }
        return true;
    }

    fn rememberMap(self: *Engine, map: *std.StringHashMapUnmanaged([]u8), id: []const u8, state: []const u8) !void {
        if (id.len == 0) return;
        const val = try self.a.dupe(u8, state);
        errdefer self.a.free(val);
        const gop = try map.getOrPut(self.a, id);
        if (gop.found_existing) {
            self.a.free(gop.value_ptr.*);
            gop.value_ptr.* = val;
        } else {
            gop.key_ptr.* = try self.a.dupe(u8, id);
            gop.value_ptr.* = val;
        }
    }

    fn rememberSet(self: *Engine, set: *std.StringHashMapUnmanaged(void), key: []const u8) !void {
        if (key.len == 0) return;
        const gop = try set.getOrPut(self.a, key);
        if (!gop.found_existing) {
            gop.key_ptr.* = try self.a.dupe(u8, key);
        }
    }
};

fn loc(zh: bool, en: []const u8, zh_str: []const u8) []const u8 {
    return if (zh) zh_str else en;
}

fn freeStringMapValues(a: std.mem.Allocator, map: *std.StringHashMapUnmanaged([]u8)) void {
    var it = map.iterator();
    while (it.next()) |e| {
        a.free(e.key_ptr.*);
        a.free(e.value_ptr.*);
    }
    map.deinit(a);
}

fn freeStringSet(a: std.mem.Allocator, set: *std.StringHashMapUnmanaged(void)) void {
    var it = set.keyIterator();
    while (it.next()) |k| a.free(k.*);
    set.deinit(a);
}

fn pruneStringSet(a: std.mem.Allocator, set: *std.StringHashMapUnmanaged(void), live: *const std.StringHashMapUnmanaged(void)) void {
    var dead: std.ArrayList([]const u8) = .empty;
    defer dead.deinit(a);
    var it = set.keyIterator();
    while (it.next()) |k| {
        if (!live.contains(k.*)) dead.append(a, k.*) catch {};
    }
    for (dead.items) |k| {
        if (set.fetchRemove(k)) |removed| a.free(removed.key);
    }
}

pub fn allowsKind(cfg: protocol.NotificationConfig, kind: EventKind) bool {
    if (kind == .test_notice) return true;
    if (cfg.disable_all) return false;
    return switch (kind) {
        .completed => !cfg.disable_completed,
        .waiting_input => !cfg.disable_waiting_input,
        .err => !cfg.disable_error,
        .test_notice => true,
    };
}

pub fn isViewingThreadInForeground(ctx: ViewContext, thread_id: []const u8) bool {
    if (thread_id.len == 0 or !ctx.window_focused or ctx.window_minimized) return false;
    if (ctx.settings_open or !ctx.in_chat_mode or ctx.uses_sessions or ctx.active_thread.len == 0) return false;
    return std.mem.eql(u8, ctx.active_thread, thread_id);
}

fn isPendingOrRunningRunState(st: []const u8) bool {
    return std.ascii.eqlIgnoreCase(st, "queued") or
        std.ascii.eqlIgnoreCase(st, "dispatching") or
        std.ascii.eqlIgnoreCase(st, "running") or
        std.ascii.eqlIgnoreCase(st, "cancelling") or
        std.ascii.eqlIgnoreCase(st, "starting");
}

fn isActiveTaskState(st: []const u8) bool {
    return std.ascii.eqlIgnoreCase(st, "queued") or
        std.ascii.eqlIgnoreCase(st, "implementing") or
        std.ascii.eqlIgnoreCase(st, "verifying") or
        std.ascii.eqlIgnoreCase(st, "reviewing");
}

fn isDagNodeRole(role: []const u8) bool {
    const r = std.mem.trim(u8, role, " \t\r\n");
    return std.ascii.eqlIgnoreCase(r, "dag_node") or
        std.ascii.eqlIgnoreCase(r, "dag-node") or
        std.ascii.startsWithIgnoreCase(r, "dag_node:") or
        std.ascii.startsWithIgnoreCase(r, "dag-node:");
}

fn isInternalNotificationThread(t: protocol.Thread) bool {
    if (std.mem.trim(u8, t.TaskID, " \t\r\n").len > 0) return true;
    const role = std.mem.trim(u8, t.Role, " \t\r\n");
    if (std.ascii.eqlIgnoreCase(role, "title") or
        std.ascii.eqlIgnoreCase(role, "subagent") or
        std.ascii.eqlIgnoreCase(role, "subagent-readonly") or
        std.ascii.eqlIgnoreCase(role, "reviewer") or
        std.ascii.eqlIgnoreCase(role, "planner")) return true;
    return isDagNodeRole(role);
}

fn isApprovalIgnoredThread(t: protocol.Thread) bool {
    const role = std.mem.trim(u8, t.Role, " \t\r\n");
    if (std.ascii.eqlIgnoreCase(role, "title")) return true;
    return isDagNodeRole(role);
}

fn isNotifiableRunKind(kind: []const u8) bool {
    const k = std.mem.trim(u8, kind, " \t\r\n");
    return k.len == 0 or std.ascii.eqlIgnoreCase(k, "agent") or std.ascii.eqlIgnoreCase(k, "review");
}

fn isApprovalPending(ap: protocol.Approval) bool {
    if (std.mem.trim(u8, ap.Decision, " \t\r\n").len > 0) return false;
    if (ap.State.len == 0) return true;
    return std.ascii.eqlIgnoreCase(ap.State, "pending");
}

fn findThread(threads: []const protocol.Thread, id: []const u8) ?protocol.Thread {
    if (id.len == 0) return null;
    for (threads) |t| if (std.mem.eql(u8, t.ID, id)) return t;
    return null;
}

fn findProjectName(projects: []const protocol.Project, id: []const u8) []const u8 {
    if (id.len == 0) return "";
    for (projects) |p| if (std.mem.eql(u8, p.ID, id)) return p.Name;
    return "";
}

fn formatThreadSubtitle(a: std.mem.Allocator, t: protocol.Thread, projects: []const protocol.Project, zh: bool) []const u8 {
    var title = sanitizeText(a, t.Title, sub_max_runes) catch "";
    if (title.len == 0) title = loc(zh, "Untitled session", "未命名会话");
    const proj = sanitizeText(a, findProjectName(projects, t.ProjectID), proj_max_runes) catch "";
    if (proj.len > 0 and !std.ascii.eqlIgnoreCase(proj, title)) {
        const joined = std.fmt.allocPrint(a, "{s} · {s}", .{ proj, title }) catch return title;
        return sanitizeText(a, joined, sub_max_runes) catch title;
    }
    return title;
}

fn findAssistantSnippet(
    a: std.mem.Allocator,
    snap: protocol.Snapshot,
    active_thread: []const u8,
    thread_id: []const u8,
    run_id: []const u8,
    fallback_detail: []const u8,
) []const u8 {
    const entries: ?[]const protocol.Entry = if (std.mem.eql(u8, thread_id, active_thread))
        snap.Timeline
    else if (snap.ExtraTimelines) |extra|
        if (extra.map.get(thread_id)) |tl| tl.Entries else null
    else
        null;
    if (entries) |list| {
        var i = list.len;
        while (i > 0) {
            i -= 1;
            const e = list[i];
            if (run_id.len > 0 and e.RunID.len > 0 and !std.mem.eql(u8, e.RunID, run_id)) continue;
            if (std.ascii.eqlIgnoreCase(e.Kind, "assistant")) {
                const clean = sanitizeText(a, e.Text, body_max_runes) catch "";
                if (clean.len > 0) return clean;
            }
        }
    }
    return sanitizeText(a, fallback_detail, body_max_runes) catch "";
}

const UserInputQuestion = struct {
    question: []const u8 = "",
    header: []const u8 = "",
};
const UserInputSummary = struct {
    questions: []const UserInputQuestion = &.{},
};

fn parseQuestionSnippet(a: std.mem.Allocator, raw: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return "";
    const parsed = std.json.parseFromSlice(UserInputSummary, a, trimmed, .{ .ignore_unknown_fields = true }) catch return "";
    defer parsed.deinit();
    const qs = parsed.value.questions;
    if (qs.len == 0) return "";
    for (qs) |q| {
        const text = if (std.mem.trim(u8, q.question, " \t\r\n").len > 0) q.question else q.header;
        const clean = sanitizeText(a, text, body_max_runes) catch "";
        if (clean.len > 0) {
            if (qs.len > 1) {
                return std.fmt.allocPrint(a, "{s} (+{d})", .{ clean, qs.len - 1 }) catch clean;
            }
            return clean;
        }
    }
    return "";
}

fn approvalNotificationCopy(a: std.mem.Allocator, ap: protocol.Approval, zh: bool) struct { title: []const u8, body: []const u8 } {
    if (std.mem.eql(u8, ap.Method, "item/tool/requestUserInput")) {
        var body = parseQuestionSnippet(a, ap.Summary);
        if (body.len == 0) body = loc(zh, "Click to answer and continue the session.", "点击返回会话补充信息以继续执行。");
        return .{ .title = loc(zh, "Agent needs your input", "Agent 等待你的回复"), .body = body };
    }
    var body = sanitizeText(a, ap.Summary, body_max_runes) catch "";
    if (body.len == 0) body = loc(zh, "Click to review and approve or decline.", "点击返回会话确认或拒绝操作。");
    return .{ .title = loc(zh, "Agent awaiting approval", "Agent 等待你的授权"), .body = body };
}

fn collectPendingAsyncAsks(a: std.mem.Allocator, entries: []const protocol.Entry, out: *std.ArrayList(protocol.Entry)) void {
    var i = entries.len;
    while (i > 0) {
        i -= 1;
        const e = entries[i];
        if (std.ascii.eqlIgnoreCase(e.Kind, "input") or
            std.ascii.eqlIgnoreCase(e.Kind, "user") or
            std.ascii.eqlIgnoreCase(e.Kind, "steer")) break;
        if (std.ascii.eqlIgnoreCase(e.Kind, "event") and
            std.ascii.eqlIgnoreCase(std.mem.trim(u8, e.Title, " \t\r\n"), "async_user_input"))
        {
            if (parseQuestionSnippet(a, e.Text).len > 0) {
                out.append(a, e) catch {};
            }
        }
    }
    std.mem.reverse(protocol.Entry, out.items);
}

fn taskNotificationThreadID(task: protocol.Task, threads: []const protocol.Thread) ?[]const u8 {
    const cands = [_][]const u8{ task.SourceThreadID, task.TargetThreadID, task.WorkerThreadID, task.ReviewerThreadID };
    for (cands) |cid| {
        if (cid.len == 0) continue;
        if (findThread(threads, cid)) |t| if (!isInternalNotificationThread(t)) return cid;
    }
    for (cands) |cid| {
        if (cid.len == 0) continue;
        if (findThread(threads, cid) != null) return cid;
    }
    return null;
}

pub fn formatNotificationId(a: std.mem.Allocator, thread_id: []const u8, kind: EventKind, event_id: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.appendSlice(a, id_prefix);
    try appendPercentEncoded(a, &out, std.mem.trim(u8, thread_id, " \t\r\n"));
    try out.append(a, '|');
    try appendPercentEncoded(a, &out, kind.wireName());
    try out.append(a, '|');
    try appendPercentEncoded(a, &out, std.mem.trim(u8, event_id, " \t\r\n"));
    return try out.toOwnedSlice(a);
}

pub fn parseNotificationId(a: std.mem.Allocator, notif_id: []const u8) ?[]u8 {
    if (!std.mem.startsWith(u8, notif_id, id_prefix)) return null;
    const rest = notif_id[id_prefix.len..];
    const bar = std.mem.indexOfScalar(u8, rest, '|') orelse return null;
    const decoded = decodePercentEncoded(a, rest[0..bar]) catch return null;
    const trimmed = std.mem.trim(u8, decoded, " \t\r\n");
    if (trimmed.len == decoded.len) return decoded;
    const copy = a.dupe(u8, trimmed) catch {
        a.free(decoded);
        return null;
    };
    a.free(decoded);
    return copy;
}

fn appendPercentEncoded(a: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    const hex = "0123456789ABCDEF";
    for (s) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.' or c == '~') {
            try out.append(a, c);
        } else {
            try out.appendSlice(a, &.{ '%', hex[c >> 4], hex[c & 0x0f] });
        }
    }
}

fn hexVal(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

fn decodePercentEncoded(a: std.mem.Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '%' and i + 2 < s.len) {
            const hi = hexVal(s[i + 1]) orelse return error.InvalidEscape;
            const lo = hexVal(s[i + 2]) orelse return error.InvalidEscape;
            try out.append(a, (hi << 4) | lo);
            i += 3;
        } else {
            try out.append(a, s[i]);
            i += 1;
        }
    }
    return try out.toOwnedSlice(a);
}

fn isWordBoundaryBefore(s: []const u8, i: usize) bool {
    if (i == 0) return true;
    const prev = s[i - 1];
    return !std.ascii.isAlphanumeric(prev) and prev != '_';
}

fn isTokenChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.' or c == '~' or c == '+' or c == '/' or c == '=';
}

/// Redact Bearer tokens, API keys, and key=secret pairs; collapse whitespace; truncate safely by UTF-8 runes.
pub fn sanitizeText(a: std.mem.Allocator, input: []const u8, max_runes: usize) ![]u8 {
    const trimmed = std.mem.trim(u8, input, " \t\r\n");
    if (trimmed.len == 0) return try a.dupe(u8, "");

    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(a);

    const token_prefixes = [_]struct { pref: []const u8, min_tail: usize }{
        .{ .pref = "github_pat_", .min_tail = 12 },
        .{ .pref = "oc_sk_", .min_tail = 8 },
        .{ .pref = "glpat-", .min_tail = 12 },
        .{ .pref = "xoxb-", .min_tail = 10 },
        .{ .pref = "xoxa-", .min_tail = 10 },
        .{ .pref = "xoxp-", .min_tail = 10 },
        .{ .pref = "xoxr-", .min_tail = 10 },
        .{ .pref = "xoxs-", .min_tail = 10 },
        .{ .pref = "ghp_", .min_tail = 12 },
        .{ .pref = "gho_", .min_tail = 12 },
        .{ .pref = "ghu_", .min_tail = 12 },
        .{ .pref = "ghs_", .min_tail = 12 },
        .{ .pref = "AIza", .min_tail = 20 },
        .{ .pref = "AKIA", .min_tail = 16 },
        .{ .pref = "sk-", .min_tail = 8 },
        .{ .pref = "sk_", .min_tail = 8 },
        .{ .pref = "pk_", .min_tail = 8 },
    };

    const kv_keys = [_][]const u8{
        "api_key",       "api-key",       "apikey",
        "access_token",  "access-token",  "auth_token",
        "auth-token",    "refresh_token", "refresh-token",
        "authorization", "password",      "secret",
    };

    var i: usize = 0;
    while (i < trimmed.len) {
        const rest = trimmed[i..];
        // 1. Bearer <token>
        if (isWordBoundaryBefore(trimmed, i) and std.ascii.startsWithIgnoreCase(rest, "Bearer") and rest.len > 6 and std.ascii.isWhitespace(rest[6])) {
            var j: usize = 6;
            while (j < rest.len and std.ascii.isWhitespace(rest[j])) j += 1;
            const tok_start = j;
            while (j < rest.len and isTokenChar(rest[j])) j += 1;
            if (j - tok_start >= 8) {
                try buf.appendSlice(a, "Bearer [redacted]");
                i += j;
                continue;
            }
        }
        // 2. Known token prefixes (sk-, ghp_, oc_sk_, AIza, etc.)
        if (isWordBoundaryBefore(trimmed, i)) {
            var matched_tok = false;
            for (token_prefixes) |tp| {
                if (std.mem.startsWith(u8, rest, tp.pref)) {
                    var j = tp.pref.len;
                    while (j < rest.len and isTokenChar(rest[j])) j += 1;
                    if (j - tp.pref.len >= tp.min_tail) {
                        try buf.appendSlice(a, "[redacted]");
                        i += j;
                        matched_tok = true;
                        break;
                    }
                }
            }
            if (matched_tok) continue;

            // 3. Key-value secrets: api_key=..., password: ...
            var matched_kv = false;
            for (kv_keys) |k| {
                if (rest.len > k.len and std.ascii.startsWithIgnoreCase(rest, k)) {
                    var j = k.len;
                    while (j < rest.len and (rest[j] == ' ' or rest[j] == '\t')) j += 1;
                    if (j < rest.len and (rest[j] == '=' or rest[j] == ':')) {
                        const sep = rest[j];
                        j += 1;
                        while (j < rest.len and (rest[j] == ' ' or rest[j] == '\t')) j += 1;
                        if (j < rest.len and !std.ascii.isWhitespace(rest[j])) {
                            const val_start = j;
                            if (rest[j] == '"' or rest[j] == '\'') {
                                const q = rest[j];
                                j += 1;
                                while (j < rest.len and rest[j] != q) j += 1;
                                if (j < rest.len) j += 1;
                            } else {
                                while (j < rest.len and !std.ascii.isWhitespace(rest[j]) and rest[j] != ',' and rest[j] != ';') j += 1;
                            }
                            if (j > val_start) {
                                // Preserve "Authorization: Bearer [redacted]" semantics when value starts with Bearer
                                if (std.ascii.eqlIgnoreCase(k, "authorization") and std.ascii.startsWithIgnoreCase(rest[val_start..j], "Bearer")) {
                                    // Consume the bearer token that follows as well.
                                    var k2 = j;
                                    while (k2 < rest.len and (rest[k2] == ' ' or rest[k2] == '\t')) k2 += 1;
                                    while (k2 < rest.len and isTokenChar(rest[k2])) k2 += 1;
                                    j = k2;
                                }
                                try buf.appendSlice(a, rest[0..k.len]);
                                try buf.append(a, sep);
                                try buf.appendSlice(a, "[redacted]");
                                i += j;
                                matched_kv = true;
                                break;
                            }
                        }
                    }
                }
            }
            if (matched_kv) continue;
        }
        try buf.append(a, trimmed[i]);
        i += 1;
    }

    // Collapse runs of whitespace / newlines to a single ASCII space.
    var collapsed: std.ArrayList(u8) = .empty;
    errdefer collapsed.deinit(a);
    var in_ws = false;
    for (buf.items) |ch| {
        if (std.ascii.isWhitespace(ch)) {
            if (!in_ws and collapsed.items.len > 0) {
                try collapsed.append(a, ' ');
                in_ws = true;
            }
        } else {
            try collapsed.append(a, ch);
            in_ws = false;
        }
    }
    buf.deinit(a);
    while (collapsed.items.len > 0 and collapsed.items[collapsed.items.len - 1] == ' ') {
        _ = collapsed.pop();
    }

    if (max_runes == 0) return try collapsed.toOwnedSlice(a);
    const out = try truncateRunes(a, collapsed.items, max_runes);
    collapsed.deinit(a);
    return out;
}

pub fn redactSecrets(a: std.mem.Allocator, input: []const u8) ![]u8 {
    return sanitizeText(a, input, 0);
}

fn truncateRunes(a: std.mem.Allocator, s: []const u8, max_runes: usize) ![]u8 {
    if (max_runes == 0) return try a.dupe(u8, s);
    var count: usize = 0;
    var cut_byte: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const len = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        const step = @min(len, s.len - i);
        count += 1;
        if (count == max_runes -| 1) cut_byte = i + step;
        if (count > max_runes) {
            if (max_runes <= 1) return try a.dupe(u8, "…");
            var out = try a.alloc(u8, cut_byte + "…".len);
            @memcpy(out[0..cut_byte], s[0..cut_byte]);
            @memcpy(out[cut_byte..], "…");
            return out;
        }
        i += step;
    }
    return try a.dupe(u8, s);
}

/// Minimal RFC3339 UTC timestamp parser (`YYYY-MM-DDTHH:MM:SS[...Z|±HH:MM]`) -> unix seconds.
fn parseRfc3339Sec(s: []const u8) ?i64 {
    if (s.len < 19 or s[4] != '-' or s[7] != '-' or (s[10] != 'T' and s[10] != 't' and s[10] != ' ') or s[13] != ':' or s[16] != ':') return null;
    const year = std.fmt.parseInt(i64, s[0..4], 10) catch return null;
    const month = std.fmt.parseInt(i64, s[5..7], 10) catch return null;
    const day = std.fmt.parseInt(i64, s[8..10], 10) catch return null;
    const hour = std.fmt.parseInt(i64, s[11..13], 10) catch return null;
    const min = std.fmt.parseInt(i64, s[14..16], 10) catch return null;
    const sec = std.fmt.parseInt(i64, s[17..19], 10) catch return null;
    if (month < 1 or month > 12 or day < 1 or day > 31 or hour < 0 or hour > 23 or min < 0 or min > 59 or sec < 0 or sec > 60) return null;
    // Civil date to days since 1970-01-01 (Howard Hinnant's algorithm).
    const y = year - @as(i64, if (month <= 2) 1 else 0);
    const era = @divFloor(y, 400);
    const yoe: u64 = @intCast(y - era * 400);
    const m_adj: u64 = @intCast(if (month > 2) month - 3 else month + 9);
    const doy: u64 = (153 * m_adj + 2) / 5 + @as(u64, @intCast(day - 1));
    const doe: u64 = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    const days = era * 146097 + @as(i64, @intCast(doe)) - 719468;
    var total = days * 86400 + hour * 3600 + min * 60 + sec;
    // Optional timezone offset after fractional seconds.
    var idx: usize = 19;
    if (idx < s.len and s[idx] == '.') {
        idx += 1;
        while (idx < s.len and std.ascii.isDigit(s[idx])) idx += 1;
    }
    if (idx + 6 <= s.len and (s[idx] == '+' or s[idx] == '-') and s[idx + 3] == ':') {
        const oh = std.fmt.parseInt(i64, s[idx + 1 .. idx + 3], 10) catch return total;
        const om = std.fmt.parseInt(i64, s[idx + 4 .. idx + 6], 10) catch return total;
        const off = oh * 3600 + om * 60;
        total += if (s[idx] == '+') -off else off;
    }
    return total;
}

test "notification ID round-trip, secret sanitization, and UTF-8 rune truncation" {
    const a = std.testing.allocator;
    const nid = try formatNotificationId(a, "thr/abc 123|x", .completed, "run-1");
    defer a.free(nid);
    const parsed = parseNotificationId(a, nid).?;
    defer a.free(parsed);
    try std.testing.expectEqualStrings("thr/abc 123|x", parsed);

    const test_nid = try formatNotificationId(a, "", .test_notice, "test-42");
    defer a.free(test_nid);
    const parsed_empty = parseNotificationId(a, test_nid).?;
    defer a.free(parsed_empty);
    try std.testing.expectEqualStrings("", parsed_empty);
    try std.testing.expect(parseNotificationId(a, "foreign-id") == null);

    const raw = "Request failed:\nAuthorization: Bearer eyJhbGciOiJIUzI1NiJ9.secretpayload\nkey=sk-1234567890abcdef and oc_sk_9876543210abcdef api_key=supersecret123";
    const clean = try sanitizeText(a, raw, 200);
    defer a.free(clean);
    for ([_][]const u8{ "eyJhbGci", "sk-1234567890abcdef", "oc_sk_9876543210abcdef", "supersecret123", "\n" }) |leaked| {
        try std.testing.expect(std.mem.indexOf(u8, clean, leaked) == null);
    }

    const cn = try sanitizeText(a, "这是一段包含中文字符的长通知消息用于验证安全截断", 8);
    defer a.free(cn);
    try std.testing.expect(std.unicode.utf8ValidateSlice(cn));
    try std.testing.expect(std.mem.endsWith(u8, cn, "…"));
}

test "engine matches main branch rules for runs, approvals, tasks, suppression, and localized copy" {
    const a = std.testing.allocator;
    const Record = struct {
        kind: EventKind,
        title: []u8,
        subtitle: []u8,
        body: []u8,
        thread_id: []u8,
        silent: bool,
    };
    const Capture = struct {
        a: std.mem.Allocator,
        items: std.ArrayList(Record) = .empty,
        fn deliver(ctx: ?*anyopaque, n: Notification) platform.NotifyOutcome {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.items.append(self.a, .{
                .kind = n.kind,
                .title = self.a.dupe(u8, n.title) catch unreachable,
                .subtitle = self.a.dupe(u8, n.subtitle) catch unreachable,
                .body = self.a.dupe(u8, n.body) catch unreachable,
                .thread_id = self.a.dupe(u8, n.thread_id) catch unreachable,
                .silent = n.silent,
            }) catch {};
            return .ok;
        }
        fn deinit(self: *@This()) void {
            for (self.items.items) |r| {
                self.a.free(r.title);
                self.a.free(r.subtitle);
                self.a.free(r.body);
                self.a.free(r.thread_id);
            }
            self.items.deinit(self.a);
        }
    };

    var cap = Capture{ .a = a };
    defer cap.deinit();
    var eng = Engine.init(a);
    defer eng.deinit();
    eng.deliver_override = Capture.deliver;
    eng.deliver_ctx = &cap;

    const projects = [_]protocol.Project{.{ .ID = "p1", .Name = "Kephal" }};
    const threads = [_]protocol.Thread{
        .{ .ID = "t1", .ProjectID = "p1", .Title = "Fix notifications" },
        .{ .ID = "t2", .ProjectID = "p1", .Title = "Refactor proxy" },
        .{ .ID = "t-sub", .ProjectID = "p1", .Title = "Subagent", .Role = "subagent" },
    };
    const runs_seed = [_]protocol.Run{
        .{ .ID = "r1", .ThreadID = "t1", .Kind = "agent", .State = "running" },
        .{ .ID = "r-sub", .ThreadID = "t-sub", .Kind = "agent", .State = "running" },
    };
    const tasks_seed = [_]protocol.Task{
        .{ .ID = "k1", .Title = "Polish glass", .SourceThreadID = "t1", .State = "implementing" },
    };

    // 1. Seed silently.
    eng.observeSnapshot(.{ .Projects = &projects, .Threads = &threads, .Runs = &runs_seed, .Tasks = &tasks_seed }, .{ .active_thread = "t1", .window_focused = false }, .{});
    try std.testing.expectEqual(@as(usize, 0), cap.items.items.len);

    // 2. Background transitions: t1 completes with assistant snippet, subagent skipped, requestUserInput parsed, task ready.
    const runs_done = [_]protocol.Run{
        .{ .ID = "r1", .ThreadID = "t1", .Kind = "agent", .State = "completed" },
        .{ .ID = "r-sub", .ThreadID = "t-sub", .Kind = "agent", .State = "completed" },
    };
    const timeline = [_]protocol.Entry{
        .{ .ID = "e1", .RunID = "r1", .Kind = "assistant", .Text = "Implemented native UNUserNotificationCenter." },
    };
    const approvals = [_]protocol.Approval{
        .{ .ID = "a1", .ThreadID = "t2", .Method = "item/tool/requestUserInput", .Summary = "{\"questions\":[{\"question\":\"Deploy to staging?\"},{\"question\":\"Tag release?\"}]}", .State = "pending" },
    };
    const tasks_done = [_]protocol.Task{
        .{ .ID = "k1", .Title = "Polish glass", .SourceThreadID = "t1", .State = "ready", .Detail = "All checks green" },
    };
    eng.observeSnapshot(.{
        .Projects = &projects,
        .Threads = &threads,
        .Runs = &runs_done,
        .Timeline = &timeline,
        .Approvals = &approvals,
        .Tasks = &tasks_done,
    }, .{ .active_thread = "t1", .window_focused = false, .zh = true }, .{});

    try std.testing.expectEqual(@as(usize, 3), cap.items.items.len);
    try std.testing.expectEqualStrings("Agent 任务已完成", cap.items.items[0].title);
    try std.testing.expectEqualStrings("Kephal · Fix notifications", cap.items.items[0].subtitle);
    try std.testing.expectEqualStrings("Implemented native UNUserNotificationCenter.", cap.items.items[0].body);

    try std.testing.expectEqualStrings("Agent 等待你的回复", cap.items.items[1].title);
    try std.testing.expectEqualStrings("Deploy to staging? (+1)", cap.items.items[1].body);

    try std.testing.expectEqualStrings("任务已就绪", cap.items.items[2].title);
    try std.testing.expectEqualStrings("All checks green", cap.items.items[2].body);
}
