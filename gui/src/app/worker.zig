const std = @import("std");
const shared = @import("shared");
const rpc = @import("ipc_client.zig");
const HistoryCache = @import("history.zig").Cache;
const v2_conn = @import("v2_conn.zig");
const p = @import("protocol.zig");
const Allocator = std.mem.Allocator;
pub const WakeFn = *const fn (?*anyopaque) void;
pub const EventBatch = std.json.Parsed(?[]const p.DaemonEvent);
pub const DecodePages = shared.timeline_json.Pages;
pub const enableJsonAcceleration = shared.timeline_json.enableAcceleration;

/// Background-decoded 6-domain incremental snapshot (`Codec.raw_segments`).
/// Only domains whose daemon revision differed from `KnownRevs` are populated;
/// untouched domains remain `null` and skip JSON parsing completely.
pub const SnapshotV2Delta = struct {
    cutoff_seq: i64 = 0,
    browser_rev: u64 = 0,
    projects_rev: ?u64 = null,
    projects: ?std.json.Parsed(?[]const p.Project) = null,
    threads_rev: ?u64 = null,
    threads: ?std.json.Parsed(?[]const p.Thread) = null,
    runs_rev: ?u64 = null,
    runs: ?std.json.Parsed(?[]const p.Run) = null,
    approvals_rev: ?u64 = null,
    approvals: ?std.json.Parsed(?[]const p.Approval) = null,
    tasks_rev: ?u64 = null,
    tasks: ?std.json.Parsed(?[]const p.Task) = null,
    timeline: ?std.json.Parsed(?[]const p.Entry) = null,
    timeline_delta: bool = false,
    has_older: bool = false,

    pub fn deinit(self: SnapshotV2Delta) void {
        if (self.projects) |v| v.deinit();
        if (self.threads) |v| v.deinit();
        if (self.runs) |v| v.deinit();
        if (self.approvals) |v| v.deinit();
        if (self.tasks) |v| v.deinit();
        if (self.timeline) |v| v.deinit();
    }
};

pub fn decodeRawSegments(a: Allocator, bytes: []const u8) !SnapshotV2Delta {
    const view = try shared.frame.RawSegmentsView.parse(bytes);
    var out: SnapshotV2Delta = .{
        .cutoff_seq = view.cutoff_seq,
        .browser_rev = view.browser_rev,
    };
    errdefer out.deinit();
    var it = view.iterator();
    while (try it.next()) |seg| {
        switch (seg.domain) {
            inline .projects, .threads, .runs, .approvals, .tasks, .timeline => |domain| {
                const name = @tagName(domain);
                const slot = &@field(out, name);
                // The store can adopt this arena after the IPC reply is
                // released. Never retain slices into the transport buffer.
                const parsed = try shared.timeline_json.parse(@TypeOf(slot.*.?.value), a, seg.bytes, p.parse_options);
                // If a repeated domain fails to decode, errdefer still owns
                // the preceding result. Replace it only after a successful parse.
                if (slot.*) |old| old.deinit();
                slot.* = parsed;
                if (domain == .timeline) {
                    out.timeline_delta = seg.flags.delta;
                    out.has_older = seg.flags.has_older;
                } else {
                    @field(out, name ++ "_rev") = seg.rev;
                }
            },
            .browser, .extra_timelines => {},
        }
    }
    return out;
}

test "snapshot segments own strings after the transport is reused and replace duplicate domains safely" {
    const t = std.testing;
    const a = t.allocator;
    var enc: shared.frame.RawSegmentsEncoder = .{};
    defer enc.deinit(a);
    try enc.begin(a, 7, 5);
    try enc.addSegment(a, .{ .domain = .threads, .rev = 1, .bytes = "[{\"ID\":\"old\"}]" });
    try enc.addSegment(a, .{ .domain = .threads, .rev = 2, .bytes = "[{\"ID\":\"new\"}]" });
    try enc.addSegment(a, .{ .domain = .timeline, .rev = 7, .bytes =
        \\[{"ID":"row","Seq":1,"Text":"ok\uD83D\uDE80","Attachments":[{"name":"owned"}]}]
    });
    const delta = try decodeRawSegments(a, enc.finish());
    defer delta.deinit();
    @memset(enc.buf.items, 0);
    try t.expectEqual(2, delta.threads_rev.?);
    try t.expectEqualStrings("new", delta.threads.?.value.?[0].ID);
    const row = delta.timeline.?.value.?[0];
    try t.expectEqualStrings("row", row.ID);
    try t.expectEqualStrings("ok🚀", row.Text);
    try t.expectEqualStrings("owned", row.Attachments.?[0].name);

    inline for (.{ .projects, .threads, .runs, .approvals, .tasks, .timeline }) |domain| {
        try enc.begin(a, 8, 5);
        try enc.addSegment(a, .{ .domain = domain, .rev = 1, .bytes = "[{}]" });
        try enc.addSegment(a, .{ .domain = domain, .rev = 2, .bytes = "[{" });
        try t.expectError(error.UnexpectedEndOfInput, decodeRawSegments(a, enc.finish()));
    }
}

pub const PreviewPage = struct {
    pub const limit = 48;
    const budget = 1 << 20;
    timeline: std.json.Parsed(?[]const p.Entry),
    has_older: bool,

    pub fn decode(a: Allocator, bytes: []const u8) !PreviewPage {
        if (bytes.len > budget) return error.PreviewTooLarge;
        // A compact struct root can store strings in the Parsed header.
        // An optional root guarantees an independently movable timeline arena.
        const parsed = try shared.timeline_json.parse(?p.History, a, bytes, p.parse_options);
        errdefer parsed.deinit();
        const page = parsed.value orelse return error.NoPreview;
        const rows = page.Entries orelse return error.NoPreview;
        if (rows.len == 0) return error.NoPreview;
        if (rows.len > limit or parsed.arena.queryCapacity() > budget) return error.PreviewTooLarge;
        return .{ .timeline = .{ .arena = parsed.arena, .value = rows }, .has_older = page.HasOlder };
    }

    pub fn deinit(page: PreviewPage) void {
        page.timeline.deinit();
    }
};

pub const Decoded = union(enum) {
    none,
    snapshot: std.json.Parsed(p.Snapshot),
    snapshot_v2: SnapshotV2Delta,
    preview: PreviewPage,
    thread_markers: std.json.Parsed(p.ThreadMarkers),
    connect_info: std.json.Parsed(p.ConnectInfo),
    settings: std.json.Parsed(p.SettingsState),
    usage: std.json.Parsed(p.UsageStats),
    storage: std.json.Parsed(p.StorageStats),
    cli_capabilities: std.json.Parsed(p.CliTerminalCapabilities),
    files: std.json.Parsed(?[]const p.FileNode),
    changes: std.json.Parsed(?[]const p.Change),
    file_diff: std.json.Parsed(p.FileDiff),

    pub fn deinit(self: Decoded) void {
        switch (self) {
            .none => {},
            inline else => |parsed| parsed.deinit(),
        }
    }
};

/// next is private to the queues. The consumer owns a node returned by take().
pub const Completion = struct {
    next: ?*Completion = null,
    allocator: Allocator,
    ticket: u64 = 0,
    method: []const u8 = "",
    command_id: []const u8 = "",
    params_json: []const u8 = "",
    timeout_ms: u32 = 0,
    streaming: bool = false,
    selection_read: bool = false,
    preview: bool = false,
    history_floor: i64 = 0,
    history_detail: bool = false,
    /// Periodic recovery signal. A successful ping here requests a snapshot
    /// while event polling is degraded; a failed ping requests a launcher probe.
    recovery_poll: bool = false,
    outcome: union(enum) {
        pending,
        rpc: anyerror!rpc.CallResult,
        history_loaded: anyerror!*HistoryCache,
        events: EventBatch,
        connection: ?anyerror,
    } = .pending,
    decoded: Decoded = .none,

    pub fn deinit(node: *Completion) void {
        const a = node.allocator;
        a.free(node.method);
        a.free(node.command_id);
        a.free(node.params_json);
        node.decoded.deinit();
        switch (node.outcome) {
            .history_loaded => |res| if (res) |cache| cache.release() else |_| {},
            .rpc => |res| if (res) |r| r.deinit() else |_| {},
            .events => |batch| batch.deinit(),
            else => {},
        }
        a.destroy(node);
    }
};

const Queue = struct {
    head: ?*Completion = null,
    tail: ?*Completion = null,
    len: usize = 0,

    fn push(q: *Queue, node: *Completion) void {
        if (q.tail) |tail| tail.next = node else q.head = node;
        q.tail = node;
        q.len += 1;
    }
    fn pop(q: *Queue) ?*Completion {
        const node = q.head orelse return null;
        q.head = node.next;
        if (q.head == null) q.tail = null;
        node.next = null;
        q.len -= 1;
        return node;
    }

    fn removeQueuedMethod(q: *Queue, method: []const u8) ?*Completion {
        return q.removeQueued(.{ .method = method });
    }

    fn removeQueued(q: *Queue, target: union(enum) { method: []const u8, ticket: u64 }) ?*Completion {
        var prev: ?*Completion = null;
        var it = q.head;
        while (it) |node| : (it = node.next) {
            if (switch (target) {
                .method => |method| std.mem.eql(u8, node.method, method),
                .ticket => |ticket| node.ticket == ticket,
            }) {
                if (prev) |pnode| pnode.next = node.next else q.head = node.next;
                if (q.tail == node) q.tail = prev;
                node.next = null;
                q.len -= 1;
                return node;
            }
            prev = node;
        }
        return null;
    }

    // Only AppStore's selection reads can supersede a queued request. Leave
    // intervening writes in order and append the new read after them.
    fn removeSelectionRead(q: *Queue, method: []const u8) ?*Completion {
        var prev: ?*Completion = null;
        var it = q.head;
        while (it) |node| : (it = node.next) {
            if (node.selection_read and std.mem.eql(u8, node.method, method)) {
                if (prev) |pnode| pnode.next = node.next else q.head = node.next;
                if (q.tail == node) q.tail = prev;
                node.next = null;
                q.len -= 1;
                return node;
            }
            prev = node;
        }
        return null;
    }
};

test "superseding a selection read preserves writes and unrelated reads" {
    var q = Queue{};
    var send = Completion{ .allocator = std.testing.allocator, .method = "run.send" };
    var other = Completion{ .allocator = std.testing.allocator, .method = "snapshot" };
    var snap = Completion{ .allocator = std.testing.allocator, .method = "snapshot", .selection_read = true };
    var edit = Completion{ .allocator = std.testing.allocator, .method = "run.edit_queued" };
    var markers = Completion{ .allocator = std.testing.allocator, .method = "thread.markers", .selection_read = true };
    for ([_]*Completion{ &other, &send, &snap, &edit, &markers }) |node| q.push(node);
    try std.testing.expect(q.removeSelectionRead("snapshot") == &snap and snap.next == null);
    try std.testing.expect(q.removeSelectionRead("thread.markers") == &markers and q.tail == &edit);
    q.push(&snap);
    try std.testing.expect(q.pop() == &other and q.pop() == &send and q.pop() == &edit);
    try std.testing.expect(q.removeSelectionRead("snapshot") == &snap);
    try std.testing.expect(q.head == null and q.tail == null and q.len == 0);
    var drawer = Completion{ .allocator = std.testing.allocator, .method = "history" };
    var page = Completion{ .allocator = std.testing.allocator, .method = "history", .selection_read = true };
    q.push(&drawer);
    q.push(&page);
    try std.testing.expect(q.removeSelectionRead("history") == &page);
    try std.testing.expect(q.pop() == &drawer and q.len == 0);
}

test "drawer history is independent of the selected conversation" {
    const t = std.testing;
    const res = try rpc.framing.decodeResponse(t.allocator,
        \\{"request_id":"drawer","version":1,"result":{"Entries":[{"Seq":1,"Kind":"input","Text":"a cold page"}]}}
    , "drawer");
    defer res.deinit();
    const other = AsyncWorker.preDecode(t.allocator, "history", res);
    defer other.deinit();
    try t.expect(other == .none);
}

fn isTerminalInputMethod(method: []const u8) bool {
    return std.mem.eql(u8, method, "cli.pty.input") or
        std.mem.eql(u8, method, "terminal.input") or
        std.mem.eql(u8, method, "cli.pty.resize") or
        std.mem.eql(u8, method, "terminal.resize");
}

fn isFastQueryMethod(method: []const u8) bool {
    const fast = [_][]const u8{
        "files",
        "history",
        "thread.markers",
        "sandbox.config.get",
        "cli.config.get",
        "relay.status",
        "storage.stats",
        "usage.stats",
        "updater.status",
        "providers.oauth.status",
        "runtime.auth.status",
        "runtime.install.status",
        "computer.install.status",
        "extensions.get",
        "board.list",
        "bot.state",
        "dag.studio.get",
        "dag.run.list",
    };
    for (fast) |name| if (std.mem.eql(u8, method, name)) return true;
    return false;
}

fn isFastQuery(method: []const u8, params_json: []const u8) bool {
    if (isFastQueryMethod(method)) return true;
    // Cached-only quota reads hit daemon RAM immediately and must not wait behind live probes.
    if (std.mem.eql(u8, method, "providers.quotas") and
        std.mem.indexOf(u8, params_json, "\"cached_only\":true") != null and
        std.mem.indexOf(u8, params_json, "\"force\":true") == null)
    {
        return true;
    }
    // Targeted CachedOnly runtime probes are guaranteed O(1) RAM reads in the daemon
    // (e.g. right after CLI install succeeds) and must not wait behind slow background work.
    return std.mem.eql(u8, method, "probe") and
        std.mem.indexOf(u8, params_json, "\"CachedOnly\":true") != null and
        std.mem.indexOf(u8, params_json, "\"Runtime\":\"") != null and
        std.mem.indexOf(u8, params_json, "\"Runtime\":\"\"") == null and
        std.mem.indexOf(u8, params_json, "\"Force\":true") == null;
}

fn isBackgroundMethod(method: []const u8) bool {
    const bg = [_][]const u8{
        "probe",
        "providers.quotas",
        "providers.fetch_models",
        "providers.test_connection",
        "providers.detect_magpie",
        "codex.quota.reset",
        "computer.status",
        "computer.list_tools",
        "computer.check_update",
        "extensions.market",
        "extensions.pi_market.search",
        "extensions.pi_market.check_compat",
        "extensions.plugin.install_pi",
        "extensions.plugin.update_pi",
        "extensions.probe_mcp",
        "extensions.test_hook",
        "board.generate",
        "board.sync_github",
        "project.clone",
        "sandbox.test",
        "storage.maintain",
        "bot.models.test",
        "updater.check",
        "updater.download",
    };
    for (bg) |name| if (std.mem.eql(u8, method, name)) return true;
    return false;
}

fn isWorkspaceMethod(method: []const u8) bool {
    const methods = [_][]const u8{
        "changes",
        "diff",
        "file",
        "git.branches",
        "git.log",
        "git.commit.detail",
        "git.commit.diff",
        "git.sync",
        "git.action",
        "runtime.commands",
        "browser.status",
        "browser.bookmarks",
        "browser.history",
        "browser.downloads",
        "browser.site_data",
    };
    for (methods) |name| if (std.mem.eql(u8, method, name)) return true;
    return false;
}

fn isCoalescableWorkspaceRead(method: []const u8) bool {
    return std.mem.eql(u8, method, "changes") or
        std.mem.eql(u8, method, "git.branches") or
        std.mem.eql(u8, method, "git.log");
}

fn isGitHubMethod(method: []const u8) bool {
    return std.mem.startsWith(u8, method, "github.");
}

const Lane = enum { fg, snapshot, history, detail, query, workspace, bg, title, github, tailnet, tailnet_watch, tailnet_page, tailnet_catalog, tailnet_local, input };

fn classifyLane(method: []const u8, params_json: []const u8, streaming: bool) Lane {
    if (streaming) return .fg;
    if (std.mem.startsWith(u8, method, "tailnet.")) {
        // Never wait on a remote request or a long poll to save a draft
        // locally. Order journal writes and receipt reads on the same lane.
        if (std.mem.eql(u8, method, "tailnet.enqueue") or std.mem.eql(u8, method, "tailnet.outbox")) return .tailnet_local;
        // The event wait uses its own connection. It must not delay a send,
        // a revoke, or an unrelated local operation.
        if (std.mem.eql(u8, method, "tailnet.call")) {
            if (std.mem.indexOf(u8, params_json, "\"method\":\"sync\"") != null) return .tailnet_watch;
            if (std.mem.indexOf(u8, params_json, "\"method\":\"history\"") != null) return .tailnet_page;
            if (std.mem.indexOf(u8, params_json, "\"method\":\"snapshot\"") != null) return .tailnet_catalog;
        }
        return .tailnet;
    }
    if (std.mem.eql(u8, method, "snapshot")) return .snapshot;
    if (std.mem.eql(u8, method, "thread.generate_title")) return .title;
    if (isTerminalInputMethod(method)) return .input;
    if (isFastQuery(method, params_json)) return .query;
    if (isWorkspaceMethod(method)) return .workspace;
    if (isGitHubMethod(method)) return .github;
    if (isBackgroundMethod(method)) return .bg;
    return .fg;
}

const PollRetry = struct {
    next_ms: ?i64 = null,
    delay_ms: i64 = 1000,

    // Report the loss immediately to invalidate the store. Give a restarting
    // daemon a short head start before asking the desktop to launch anything.
    fn failed(self: *PollRetry, now_ms: i64) enum { lost, wait, retry } {
        const next = self.next_ms orelse {
            self.next_ms = now_ms + 400;
            return .lost;
        };
        if (now_ms < next) return .wait;
        self.next_ms = now_ms + self.delay_ms;
        self.delay_ms = @min(15_000, self.delay_ms * 2);
        return .retry;
    }
};

test "offline polls give restart a grace period, then wake an idle desktop with bounded backoff" {
    var retry: PollRetry = .{};
    try std.testing.expect(retry.failed(0) == .lost);
    try std.testing.expect(retry.failed(399) == .wait);
    for ([_]i64{ 400, 1400, 3400, 7400, 15400, 30400, 45400 }) |when| {
        try std.testing.expect(retry.failed(when - 1) == .wait);
        try std.testing.expect(retry.failed(when) == .retry);
    }
}

test "Issue #61: slow network, maintenance, git, and GitHub RPCs stay off Lane.fg so run.send never stalls" {
    for ([_][]const u8{ "run.send", "run.steer", "run.cancel", "thread.create", "thread.config" }) |fg_rpc| {
        try std.testing.expectEqual(Lane.fg, classifyLane(fg_rpc, "{}", false));
    }
    for ([_][]const u8{
        "providers.fetch_models",
        "providers.test_connection",
        "providers.detect_magpie",
        "codex.quota.reset",
        "board.generate",
        "board.sync_github",
        "extensions.probe_mcp",
        "extensions.pi_market.check_compat",
        "extensions.plugin.install_pi",
        "extensions.plugin.update_pi",
        "extensions.test_hook",
        "project.clone",
        "storage.maintain",
        "updater.check",
        "updater.download",
    }) |bg_rpc| {
        try std.testing.expectEqual(Lane.bg, classifyLane(bg_rpc, "{}", false));
    }
    for ([_][]const u8{ "changes", "git.sync", "git.action", "git.log" }) |ws_rpc| {
        try std.testing.expectEqual(Lane.workspace, classifyLane(ws_rpc, "{}", false));
    }
    for ([_][]const u8{ "github.pr.list", "github.pr.merge", "github.issue.comment", "github.pr.check_log" }) |gh_rpc| {
        try std.testing.expectEqual(Lane.github, classifyLane(gh_rpc, "{}", false));
    }
    try std.testing.expectEqual(Lane.tailnet_local, classifyLane("tailnet.enqueue", "{}", false));
    try std.testing.expectEqual(Lane.tailnet_local, classifyLane("tailnet.outbox", "{}", false));
    try std.testing.expectEqual(Lane.tailnet, classifyLane("tailnet.status", "{}", false));
    try std.testing.expectEqual(Lane.tailnet, classifyLane("tailnet.call", "{\"method\":\"run.send\"}", false));
    try std.testing.expectEqual(Lane.tailnet_catalog, classifyLane("tailnet.call", "{\"method\":\"snapshot\"}", false));
    try std.testing.expectEqual(Lane.tailnet_page, classifyLane("tailnet.call", "{\"method\":\"history\"}", false));
    try std.testing.expectEqual(Lane.tailnet_watch, classifyLane("tailnet.call", "{\"method\":\"sync\"}", false));
    try std.testing.expectEqual(Lane.snapshot, classifyLane("snapshot", "{}", false));
    try std.testing.expectEqual(Lane.query, classifyLane("providers.quotas", "{\"cached_only\":true}", false));
    try std.testing.expectEqual(Lane.bg, classifyLane("providers.quotas", "{\"force\":true}", false));
}

test "automatic and manual titles never queue behind probes or block interactive requests" {
    const auto = classifyLane("thread.generate_title", "{\"Force\":false}", false);
    try std.testing.expectEqual(auto, classifyLane("thread.generate_title", "{\"Force\":true}", false));
    for ([_][]const u8{ "probe", "providers.quotas", "computer.check_update", "run.send", "thread.markers", "snapshot" }) |method| {
        try std.testing.expect(auto != classifyLane(method, "{}", false));
    }
}

test "a slow probe and another thread's title do not delay titles for the same conversation" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(dir);
    var listener = try shared.transport.Listener.bind(t.allocator, dir);
    defer listener.close();
    // Start the background loop without also starting an events subscription.
    const w = try AsyncWorker.createRpcOnly(t.allocator, .{ .io = t.io, .data_dir = dir }, null, null);
    defer w.destroy();
    w.bg_thread = try std.Thread.spawn(shared.worker_thread, AsyncWorker.rpcLoop, .{ w, Lane.bg });
    _ = try w.submit("probe", "", "{}", 5000);
    var probe = try listener.accept();
    defer probe.close(t.allocator);
    const blocked = try probe.readV2Frame(t.allocator);
    try t.expectEqualStrings("probe", (try shared.frame.V2Request.decode(blocked.body)).method);

    _ = try w.submit("thread.generate_title", "slow", "{\"ThreadID\":\"a\"}", 5000);
    var slow = try listener.accept();
    defer slow.close(t.allocator);
    const waiting = try slow.readV2Frame(t.allocator);
    try t.expectEqualStrings("slow", (try shared.frame.V2Request.decode(waiting.body)).command_id);
    _ = try w.submit("thread.generate_title", "queued", "{\"ThreadID\":\"a\",\"Force\":true}", 5000);
    const ticket = try w.submit("thread.generate_title", "auto", "{\"ThreadID\":\"b\",\"Force\":false}", 5000);
    _ = try w.submit("thread.generate_title", "manual", "{\"ThreadID\":\"b\",\"Force\":true}", 5000);
    {
        w.mutex.lockUncancelable(t.io);
        defer w.mutex.unlock(t.io);
        try t.expectEqual(2, w.title_queues.count());
        try t.expectEqual(1, w.title_queues.get("a").?.len);
    }
    var titles = try listener.accept();
    defer titles.close(t.allocator);
    defer w.stop();
    const first = try titles.readV2Frame(t.allocator);
    try t.expectEqualStrings("auto", (try shared.frame.V2Request.decode(first.body)).command_id);
    try titles.writeV2Frame(t.allocator, .{ .kind = .res_ok, .stream_id = first.header.stream_id, .body_len = 0 }, "{}");
    // Receiving the second request implies the first completion was published.
    const second = try titles.readV2Frame(t.allocator);
    try t.expectEqualStrings("manual", (try shared.frame.V2Request.decode(second.body)).command_id);
    const done = w.take() orelse return error.MissingCompletion;
    defer done.deinit();
    try t.expectEqual(ticket, done.ticket);
    _ = try done.outcome.rpc;
}

test "CachedOnly probes route to the fast query lane while live probes stay on the background lane" {
    try std.testing.expect(isFastQuery("files", "{\"ProjectID\":\"p1\"}"));
    try std.testing.expect(isFastQuery("thread.markers", "{\"ThreadID\":\"t1\"}"));
    try std.testing.expect(isFastQuery("probe", "{\"Runtime\":\"opencode\",\"CachedOnly\":true}"));
    try std.testing.expect(isFastQuery("providers.quotas", "{\"cached_only\":true}"));
    try std.testing.expect(!isFastQuery("providers.quotas", "{\"force\":true}"));
    try std.testing.expect(!isFastQuery("providers.quotas", "{\"force\":true,\"cached_only\":true}"));
    try std.testing.expect(!isFastQuery("providers.quotas", "{}"));
    try std.testing.expect(!isFastQuery("probe", "{\"CachedOnly\":true}"));
    try std.testing.expect(!isFastQuery("probe", "{\"Runtime\":\"\",\"CachedOnly\":true}"));
    try std.testing.expect(!isFastQuery("probe", "{\"Runtime\":\"opencode\",\"Force\":true}"));
    try std.testing.expect(!isFastQuery("probe", "{\"Runtime\":\"opencode\",\"CachedOnly\":true,\"Force\":true}"));
    try std.testing.expect(!isFastQuery("probe", "{}"));
}

test "workspace git reads stay off fg and coalesce redundant queued refreshes" {
    try std.testing.expect(isWorkspaceMethod("changes"));
    try std.testing.expect(isWorkspaceMethod("git.branches"));
    try std.testing.expect(isWorkspaceMethod("git.log"));
    try std.testing.expect(isWorkspaceMethod("git.sync"));
    try std.testing.expect(isWorkspaceMethod("git.action"));
    try std.testing.expect(isWorkspaceMethod("diff"));
    try std.testing.expect(isWorkspaceMethod("file"));
    try std.testing.expect(isWorkspaceMethod("runtime.commands"));
    try std.testing.expect(!isWorkspaceMethod("snapshot"));
    try std.testing.expect(!isWorkspaceMethod("run.send"));
    try std.testing.expect(!isWorkspaceMethod("file.save"));
    try std.testing.expect(isCoalescableWorkspaceRead("changes"));
    try std.testing.expect(isCoalescableWorkspaceRead("git.branches"));
    try std.testing.expect(isCoalescableWorkspaceRead("git.log"));
    try std.testing.expect(!isCoalescableWorkspaceRead("git.sync"));
    try std.testing.expect(!isCoalescableWorkspaceRead("git.action"));
    try std.testing.expect(!isCoalescableWorkspaceRead("file"));
    try std.testing.expect(!isCoalescableWorkspaceRead("diff"));

    var q = Queue{};
    var c1 = Completion{ .allocator = std.testing.allocator, .method = "changes" };
    var f1 = Completion{ .allocator = std.testing.allocator, .method = "file" };
    var c2 = Completion{ .allocator = std.testing.allocator, .method = "changes" };
    q.push(&c1);
    q.push(&f1);
    try std.testing.expect(q.removeQueuedMethod("changes") == &c1);
    try std.testing.expect(q.removeQueuedMethod("changes") == null);
    q.push(&c2);
    try std.testing.expect(q.pop() == &f1);
    try std.testing.expect(q.pop() == &c2);
    try std.testing.expect(q.head == null and q.len == 0);
}

// Only the lane that used the previous handle may rearm it, after its
// blocking IPC call has returned. Allocation failure falls back to shutdown.
fn armRead(slot: *?rpc.Stop) ?*rpc.Stop {
    if (slot.*) |*flag| {
        if (!flag.isSet()) return flag;
        flag.deinit();
    }
    slot.* = rpc.Stop.init() catch null;
    return if (slot.*) |*flag| flag else null;
}

/// A long remote read must be interruptible when the selection changes.
/// The worker mutex guards the queue and stop handle. Only this lane's
/// worker replaces its handle, after the previous IPC call has returned.
const RemoteRead = struct {
    pending: Queue = .{},
    thread: ?std.Thread = null,
    busy: bool = false,
    active_ticket: u64 = 0,
    cancel: ?rpc.Stop = null,

    fn begin(r: *RemoteRead) ?*const rpc.Stop {
        return armRead(&r.cancel);
    }

    fn interrupt(r: *RemoteRead, io: std.Io) void {
        if (r.busy) {
            if (r.cancel) |*flag| flag.set(io);
        }
        while (r.pending.pop()) |old| old.deinit();
    }

    fn join(r: *RemoteRead) void {
        if (r.thread) |thread| thread.join();
        if (r.cancel) |*flag| flag.deinit();
    }
};

// Share a FIFO across a bounded set of lazy readers. A silent host must
// not block a second device, and folding one row only cancels its read.
const CatalogReads = struct {
    pending: Queue = .{},
    readers: [3]RemoteRead = @splat(.{}),

    fn spare(pool: *CatalogReads) ?*RemoteRead {
        var waiting = pool.pending.len;
        for (&pool.readers) |*r| {
            if (r.thread == null) return r;
            if (!r.busy) {
                if (waiting == 0) return null;
                waiting -= 1;
            }
        }
        return null;
    }

    fn cancel(pool: *CatalogReads, io: std.Io, ticket: u64) void {
        if (ticket == 0) return;
        if (pool.pending.removeQueued(.{ .ticket = ticket })) |old| return old.deinit();
        for (&pool.readers) |*r| {
            if (r.active_ticket == ticket) return r.interrupt(io);
        }
    }
};

test "catalog workers cancel only the folded device, queued or in flight" {
    const t = std.testing;
    var pool: CatalogReads = .{};
    defer for (&pool.readers) |*r| r.join();
    const first = pool.readers[0].begin() orelse return error.NoHandle;
    const second = pool.readers[1].begin() orelse return error.NoHandle;
    for (pool.readers[0..2], 1..) |*r, id| {
        r.busy = true;
        r.active_ticket = id;
    }
    for (3..6) |id| {
        const job = try t.allocator.create(Completion);
        job.* = .{ .allocator = t.allocator, .ticket = id };
        pool.pending.push(job);
    }
    defer while (pool.pending.pop()) |job| job.deinit();
    pool.cancel(t.io, 4);
    pool.cancel(t.io, 1);
    try t.expect(first.isSet() and !second.isSet());
    try t.expectEqual(2, pool.pending.len);
    try t.expectEqual(3, pool.pending.head.?.ticket);
    try t.expect(pool.pending.head.?.next == pool.pending.tail);
    try t.expectEqual(5, pool.pending.tail.?.ticket);
}

test "switching a remote conversation interrupts the active read and starts the next one with a fresh handle" {
    const t = std.testing;
    var watch: RemoteRead = .{};
    defer watch.join();
    var page: RemoteRead = .{};
    defer page.join();
    const old = watch.begin() orelse return error.NoHandle;
    const other = page.begin() orelse return error.NoHandle;
    watch.busy = true;
    const node = try t.allocator.create(Completion);
    node.* = .{ .allocator = t.allocator };
    watch.pending.push(node);
    watch.interrupt(t.io);
    try t.expect(old.isSet());
    try t.expect(!other.isSet());
    try t.expect(watch.pending.len == 0);
    const next = watch.begin() orelse return error.NoHandle;
    try t.expect(!next.isSet());
}

test "switching local selection interrupts only its active reads and drops queued markers" {
    const t = std.testing;
    var w = AsyncWorker{
        .allocator = t.allocator,
        .decode_allocator = t.allocator,
        .client = .{ .io = t.io, .data_dir = "" },
        .stopping = try rpc.Stop.init(),
        .rpc_thread = undefined,
        .query_thread = null,
        .bg_thread = null,
        .input_thread = null,
        .event_thread = null,
        .wake_fn = null,
        .wake_context = null,
    };
    defer w.stopping.deinit();
    var snapshot: ?rpc.Stop = null;
    defer if (snapshot) |*flag| flag.deinit();
    var history: ?rpc.Stop = null;
    defer if (history) |*flag| flag.deinit();
    w.selection_stops.set(.snapshot, armRead(&snapshot) orelse return error.NoHandle);
    w.selection_stops.set(.history, armRead(&history) orelse return error.NoHandle);
    w.history_ticket.store(77, .release);
    _ = try w.submit("run.send", "id", "{}", 1000);
    defer while (w.pending.pop()) |node| node.deinit();
    _ = try w.submitSelection(.@"thread.markers", "{}");
    w.cancelSelection();
    try t.expect(snapshot.?.isSet() and history.?.isSet());
    try t.expect(!w.stopping.isSet());
    try t.expectEqual(0, w.history_ticket.load(.acquire));
    try t.expectEqual(1, w.pending.len);
    try t.expectEqualStrings("run.send", w.pending.head.?.method);
    const next = armRead(&snapshot) orelse return error.NoHandle;
    try t.expect(!next.isSet());
}

pub const AsyncWorker = struct {
    allocator: Allocator,
    decode_allocator: Allocator,
    client: rpc.Client,
    mutex: std.Io.Mutex = .init,
    cv: std.Io.Condition = .init,
    pending: Queue = .{},
    snapshot_pending: Queue = .{},
    history_pending: Queue = .{},
    detail_pending: Queue = .{},
    query_pending: Queue = .{},
    workspace_pending: Queue = .{},
    bg_pending: Queue = .{},
    // Entries also track the lifetime of the short-lived title workers.
    title_queues: std.StringHashMapUnmanaged(Queue) = .empty,
    github_pending: Queue = .{},
    tailnet_pending: Queue = .{},
    tailnet_watch: RemoteRead = .{},
    tailnet_page: RemoteRead = .{},
    tailnet_catalog: CatalogReads = .{},
    tailnet_local_pending: Queue = .{},
    input_pending: Queue = .{},
    ready: Queue = .{},
    stopping: rpc.Stop,
    // Borrowed from runLane only while a selection read is in flight.
    // The query and RPC-only lanes also serve unrelated requests.
    selection_stops: std.EnumArray(Lane, ?*rpc.Stop) = .initFill(null),
    notify_on_poll: std.atomic.Value(bool) = .init(false),
    next_ticket: u64 = 1,
    rpc_busy: bool = false,
    snapshot_busy: bool = false,
    history_busy: bool = false,
    detail_busy: bool = false,
    history_ticket: std.atomic.Value(u64) = .init(0),
    detail_ticket: std.atomic.Value(u64) = .init(0),
    query_busy: bool = false,
    workspace_busy: bool = false,
    bg_busy: bool = false,
    github_busy: bool = false,
    tailnet_busy: bool = false,
    tailnet_local_busy: bool = false,
    input_busy: bool = false,
    rpc_thread: std.Thread,
    snapshot_thread: ?std.Thread = null,
    history_thread: ?std.Thread = null,
    detail_thread: ?std.Thread = null,
    query_thread: ?std.Thread,
    workspace_thread: ?std.Thread = null,
    bg_thread: ?std.Thread,
    github_thread: ?std.Thread = null,
    tailnet_thread: ?std.Thread = null,
    tailnet_local_thread: ?std.Thread = null,
    input_thread: ?std.Thread,
    event_thread: ?std.Thread,
    wake_fn: ?WakeFn,
    wake_context: ?*anyopaque,

    pub const Options = struct {
        /// A null cursor starts only the foreground RPC lane.
        after: ?i64 = 0,
        /// Results adopted by AppStore can outlive this worker.
        decode_allocator: ?Allocator = null,
        wake_fn: ?WakeFn = null,
        wake_context: ?*anyopaque = null,
    };

    pub fn createRpcOnly(a: Allocator, client: rpc.Client, wake_fn: ?WakeFn, wake_context: ?*anyopaque) !*AsyncWorker {
        return create(a, client, .{ .after = null, .wake_fn = wake_fn, .wake_context = wake_context });
    }

    const startup_lanes = [_]Lane{ .snapshot, .query, .bg, .input };

    /// Both allocators must be thread-safe. io and the wake context outlive destroy().
    pub fn create(a: Allocator, client: rpc.Client, options: Options) !*AsyncWorker {
        if ((options.after orelse 0) < 0) return error.InvalidCursor;
        const self = try a.create(AsyncWorker);
        errdefer a.destroy(self);
        const dir = try a.dupe(u8, client.data_dir);
        errdefer a.free(dir);
        self.* = .{
            .allocator = a,
            .decode_allocator = options.decode_allocator orelse a,
            .stopping = try rpc.Stop.init(),
            .client = .{ .io = client.io, .data_dir = dir, .stop = &self.stopping },
            .rpc_thread = undefined,
            .query_thread = null,
            .bg_thread = null,
            .input_thread = null,
            .event_thread = null,
            .wake_fn = options.wake_fn,
            .wake_context = options.wake_context,
        };
        errdefer self.stopping.deinit();
        self.rpc_thread = try std.Thread.spawn(shared.worker_thread, rpcLoop, .{ self, Lane.fg });
        errdefer {
            self.stop();
            self.joinStartupThreads();
        }
        if (options.after) |cursor| {
            // Snapshots, interactive queries, probes and terminal input must
            // make progress independently of the foreground request queue.
            inline for (startup_lanes) |lane| {
                @field(self, @tagName(lane) ++ "_thread") = try std.Thread.spawn(shared.worker_thread, rpcLoop, .{ self, lane });
            }
            self.event_thread = try std.Thread.spawn(shared.worker_thread, pollLoop, .{ self, cursor });
        }
        return self;
    }

    pub fn stop(self: *AsyncWorker) void {
        const io = self.client.io;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.stopping.set(io);
        self.tailnet_watch.interrupt(io);
        self.tailnet_page.interrupt(io);
        for (&self.tailnet_catalog.readers) |*r| r.interrupt(io);
        self.interruptSelectionLocked();
        self.cv.broadcast(io);
    }

    fn joinStartupThreads(self: *AsyncWorker) void {
        self.rpc_thread.join();
        inline for (startup_lanes) |lane| {
            if (@field(self, @tagName(lane) ++ "_thread")) |thread| thread.join();
        }
        if (self.event_thread) |thread| thread.join();
    }

    pub fn destroy(self: *AsyncWorker) void {
        self.stop();
        self.joinStartupThreads();
        if (self.history_thread) |thread| thread.join();
        if (self.detail_thread) |thread| thread.join();
        if (self.workspace_thread) |thread| thread.join();
        if (self.github_thread) |thread| thread.join();
        if (self.tailnet_thread) |thread| thread.join();
        self.tailnet_watch.join();
        self.tailnet_page.join();
        for (&self.tailnet_catalog.readers) |*r| r.join();
        while (self.tailnet_catalog.pending.pop()) |node| node.deinit();
        if (self.tailnet_local_thread) |thread| thread.join();
        const io = self.client.io;
        self.mutex.lockUncancelable(io);
        while (self.title_queues.count() != 0) self.cv.waitUncancelable(io, &self.mutex);
        self.mutex.unlock(io);
        self.title_queues.deinit(self.allocator);
        self.stopping.deinit();
        while (self.pending.pop()) |node| node.deinit();
        while (self.snapshot_pending.pop()) |node| node.deinit();
        while (self.history_pending.pop()) |node| node.deinit();
        while (self.detail_pending.pop()) |node| node.deinit();
        while (self.query_pending.pop()) |node| node.deinit();
        while (self.workspace_pending.pop()) |node| node.deinit();
        while (self.bg_pending.pop()) |node| node.deinit();
        while (self.github_pending.pop()) |node| node.deinit();
        while (self.tailnet_pending.pop()) |node| node.deinit();
        while (self.tailnet_local_pending.pop()) |node| node.deinit();
        while (self.input_pending.pop()) |node| node.deinit();
        while (self.ready.pop()) |node| node.deinit();
        self.allocator.free(self.client.data_dir);
        self.allocator.destroy(self);
    }

    pub fn submit(self: *AsyncWorker, method: []const u8, command_id: []const u8, params_json: []const u8, timeout_ms: u32) !u64 {
        return self.enqueue(method, command_id, params_json, timeout_ms, .normal);
    }
    pub fn subscribe(self: *AsyncWorker, method: []const u8, params: []const u8) !u64 {
        return self.enqueue(method, "", params, 5000, .stream);
    }
    pub fn submitSelection(self: *AsyncWorker, read: enum { snapshot, @"thread.markers" }, params: []const u8) !u64 {
        return self.enqueue(@tagName(read), "", params, switch (read) {
            .snapshot => 10000,
            .@"thread.markers" => 5000,
        }, .selection);
    }
    /// Use the compact WAL reader on the query lane. A speculative read must
    /// never queue ahead of a click on the snapshot lane or load the prefix.
    pub fn previewTimeline(self: *AsyncWorker, thread: []const u8) !u64 {
        const params = try std.json.Stringify.valueAlloc(self.allocator, p.HistoryParams{
            .ThreadID = thread,
            .Before = std.math.maxInt(i64),
            .Limit = PreviewPage.limit,
            .Compact = true,
            .Summaries = true,
        }, .{ .emit_null_optional_fields = false });
        defer self.allocator.free(params);
        return self.enqueue("history", "", params, 3000, .preview);
    }

    pub fn loadHistory(self: *AsyncWorker, thread: []const u8, before: i64) !u64 {
        const params = try std.json.Stringify.valueAlloc(self.allocator, p.HistoryParams{
            .ThreadID = thread,
            .Before = before,
            .Whole = true,
            .Summaries = true,
        }, .{ .emit_null_optional_fields = false });
        defer self.allocator.free(params);
        return self.enqueue("history", "", params, 45000, .{ .whole = before });
    }

    pub fn loadDetail(self: *AsyncWorker, thread: []const u8, seq: i64) !u64 {
        if (seq <= 0 or seq == std.math.maxInt(i64)) return error.InvalidHistoryRange;
        const params = try std.json.Stringify.valueAlloc(self.allocator, p.HistoryParams{
            .ThreadID = thread,
            .Before = seq + 1,
            .AfterSeq = if (seq > 1) seq - 1 else null,
            .Compact = true,
            .Limit = 1,
        }, .{ .emit_null_optional_fields = false });
        defer self.allocator.free(params);
        return self.enqueue("history", "", params, 10000, .{ .detail = seq + 1 });
    }

    /// Detach only read-only work. Sends, local saves and receipts retain
    /// their own connection and completion even across a selection change.
    pub fn cancelTailnetReads(self: *AsyncWorker) void {
        const io = self.client.io;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.tailnet_watch.interrupt(io);
        self.tailnet_page.interrupt(io);
    }

    pub fn cancelTailnetCatalog(self: *AsyncWorker, ticket: u64) void {
        const io = self.client.io;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.tailnet_catalog.cancel(io, ticket);
    }

    fn interruptSelectionLocked(self: *AsyncWorker) void {
        for (self.selection_stops.values) |active| {
            if (active) |flag| flag.set(self.client.io);
        }
        self.cancelHistory();
    }

    pub fn cancelSelection(self: *AsyncWorker) void {
        const io = self.client.io;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.interruptSelectionLocked();
        // A new selection need not request every domain (e.g. a new chat
        // has no markers). Drop obsolete reads even in those lanes.
        const snapshots = if (self.snapshot_thread != null) &self.snapshot_pending else &self.pending;
        const markers = if (self.query_thread != null) &self.query_pending else &self.pending;
        if (snapshots.removeSelectionRead("snapshot")) |job| job.deinit();
        if (markers.removeSelectionRead("thread.markers")) |job| job.deinit();
        if (self.history_pending.removeSelectionRead("history")) |job| job.deinit();
        if (self.detail_pending.removeSelectionRead("history")) |job| job.deinit();
    }

    pub fn cancelHistory(self: *AsyncWorker) void {
        self.history_ticket.store(0, .release);
        self.cancelDetail();
    }

    pub fn cancelDetail(self: *AsyncWorker) void {
        self.detail_ticket.store(0, .release);
    }

    const Mode = union(enum) {
        normal,
        stream,
        selection,
        preview,
        whole: i64,
        detail: i64,
    };

    fn enqueue(self: *AsyncWorker, method: []const u8, command_id: []const u8, params_json: []const u8, timeout_ms: u32, mode: Mode) !u64 {
        const streaming = mode == .stream;
        const a = self.allocator;
        const node = try a.create(Completion);
        node.* = .{ .allocator = a, .timeout_ms = timeout_ms, .streaming = streaming, .selection_read = mode == .selection, .preview = mode == .preview };
        errdefer node.deinit();
        node.method = try a.dupe(u8, method);
        node.command_id = try a.dupe(u8, command_id);
        node.params_json = try a.dupe(u8, params_json);
        const route = classifyLane(method, params_json, streaming);
        const title = if (route == .title) try p.parse(struct { ThreadID: []const u8 }, a, params_json) else null;
        defer if (title) |params| params.deinit();
        const io = self.client.io;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.stopping.isSet()) return error.Stopped;
        node.ticket = self.next_ticket;
        self.next_ticket += 1;
        if (mode == .whole or mode == .detail) {
            // A click on a visible tool must not wait behind the full prefix
            // or a legacy fallback. Start each connection only on first use.
            const detail = mode == .detail;
            const thread = if (detail) &self.detail_thread else &self.history_thread;
            const queue = if (detail) &self.detail_pending else &self.history_pending;
            const latest = if (detail) &self.detail_ticket else &self.history_ticket;
            if (thread.* == null) thread.* = try std.Thread.spawn(shared.worker_thread, rpcLoop, .{ self, if (detail) Lane.detail else Lane.history });
            node.selection_read = true;
            node.history_detail = detail;
            node.history_floor = if (detail) mode.detail else mode.whole;
            latest.store(node.ticket, .release);
            if (queue.removeSelectionRead("history")) |old| old.deinit();
            queue.push(node);
        } else if (node.selection_read) {
            const lane = if (self.snapshot_thread != null and std.mem.eql(u8, method, "snapshot"))
                &self.snapshot_pending
            else if (self.query_thread != null and isFastQueryMethod(method))
                &self.query_pending
            else
                &self.pending;
            if (lane.removeSelectionRead(method)) |old| old.deinit();
            lane.push(node);
        } else switch (route) {
            .history, .detail => unreachable,
            .snapshot => {
                if (self.snapshot_thread != null) self.snapshot_pending.push(node) else self.pending.push(node);
            },
            .input => {
                if (self.input_thread != null) self.input_pending.push(node) else self.pending.push(node);
            },
            .query => {
                if (self.query_thread != null) self.query_pending.push(node) else self.pending.push(node);
            },
            .workspace => {
                if (self.bg_thread != null) {
                    // Isolate git/diff/file/command/browser RPCs onto their own lane so
                    // slow subprocesses (`changes`, `git.sync`, `git.action`, `git.log`)
                    // never head-of-line block interactive mutations (`run.send` on `Lane.fg`).
                    if (self.workspace_thread == null) self.workspace_thread = try std.Thread.spawn(shared.worker_thread, rpcLoop, .{ self, Lane.workspace });
                    if (isCoalescableWorkspaceRead(method)) {
                        while (self.workspace_pending.removeQueuedMethod(method)) |old| old.deinit();
                    }
                    self.workspace_pending.push(node);
                } else {
                    self.pending.push(node);
                }
            },
            .tailnet_catalog => {
                const pool = &self.tailnet_catalog;
                if (pool.spare()) |read| {
                    read.thread = try std.Thread.spawn(shared.worker_thread, runLane, .{ self, route, read });
                }
                pool.pending.push(node);
            },
            .tailnet_watch, .tailnet_page => {
                if (self.bg_thread == null) {
                    self.pending.push(node);
                } else {
                    const read = if (route == .tailnet_watch) &self.tailnet_watch else &self.tailnet_page;
                    if (read.thread == null) read.thread = try std.Thread.spawn(shared.worker_thread, rpcLoop, .{ self, route });
                    read.interrupt(io);
                    read.pending.push(node);
                }
            },
            .tailnet, .tailnet_local => {
                if (self.bg_thread == null) {
                    self.pending.push(node);
                } else {
                    const local = route == .tailnet_local;
                    const slot = if (local) &self.tailnet_local_thread else &self.tailnet_thread;
                    const queue = if (local) &self.tailnet_local_pending else &self.tailnet_pending;
                    if (slot.* == null) slot.* = try std.Thread.spawn(shared.worker_thread, rpcLoop, .{ self, route });
                    queue.push(node);
                }
            },
            .github => {
                if (self.bg_thread != null) {
                    // Start only when a GitHub pane is used. Remote reads and mutations must
                    // not wait behind background jobs or block `run.send` on `Lane.fg`.
                    if (self.github_thread == null) self.github_thread = try std.Thread.spawn(shared.worker_thread, rpcLoop, .{ self, Lane.github });
                    self.github_pending.push(node);
                } else {
                    self.pending.push(node);
                }
            },
            .bg => {
                if (self.bg_thread != null) self.bg_pending.push(node) else self.pending.push(node);
            },
            .title => try self.enqueueTitleLocked(title.?.value.ThreadID, node),
            .fg => self.pending.push(node),
        }
        self.cv.broadcast(io);
        return node.ticket;
    }

    // Only requests that may update the same title must preserve submission order.
    // The key outlives the first completion, which the UI may free immediately.
    fn enqueueTitleLocked(self: *AsyncWorker, thread_id: []const u8, node: *Completion) !void {
        const id = std.mem.trim(u8, thread_id, " \t\r\n");
        if (id.len == 0) return error.InvalidParams;
        if (self.title_queues.getPtr(id)) |q| return q.push(node);
        const key = try self.allocator.dupe(u8, id);
        errdefer self.allocator.free(key);
        var queue: Queue = .{};
        queue.push(node);
        try self.title_queues.putNoClobber(self.allocator, key, queue);
        errdefer _ = self.title_queues.remove(key);
        const thread = try std.Thread.spawn(shared.worker_thread, titleLoop, .{ self, key });
        thread.detach();
    }

    fn titleLoop(self: *AsyncWorker, key: []const u8) void {
        const io = self.client.io;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        defer {
            // Unregister atomically with the empty check. No enqueue can strand
            // work on a retiring connection, and destroy waits for this cleanup.
            var pending = self.title_queues.fetchRemove(key).?.value;
            self.allocator.free(key);
            while (pending.pop()) |node| node.deinit();
            self.cv.broadcast(io);
        }
        var conn = v2_conn.PersistentConn.init(self.allocator, io, self.client.data_dir, self.client.stop);
        defer conn.deinit();
        while (!self.stopping.isSet()) {
            const job = self.title_queues.getPtr(key).?.pop() orelse break;
            self.mutex.unlock(io);
            job.outcome = .{ .rpc = conn.call(self.allocator, job.method, job.command_id, job.params_json, job.timeout_ms) };
            self.publish(job);
            self.mutex.lockUncancelable(io);
        }
    }

    pub fn take(self: *AsyncWorker) ?*Completion {
        const io = self.client.io;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const node = self.ready.pop();
        if (node != null) self.cv.broadcast(io);
        return node;
    }

    // Transfer the current list in one critical section. Later arrivals remain
    // queued for the next UI turn, even under continuous event traffic.
    pub fn takeBatch(self: *AsyncWorker) ?*Completion {
        const io = self.client.io;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const batch = self.ready.head;
        self.ready = .{};
        if (batch != null) self.cv.broadcast(io);
        return batch;
    }

    /// Re-queue un-drained items at the front of `ready` when the UI turn's
    /// drain budget expires, preserving FIFO order and scheduling the next wake.
    pub fn putBackFront(self: *AsyncWorker, head: *Completion) void {
        var tail = head;
        var count: usize = 1;
        while (tail.next) |n| {
            tail = n;
            count += 1;
        }
        const io = self.client.io;
        self.mutex.lockUncancelable(io);
        tail.next = self.ready.head;
        self.ready.head = head;
        if (self.ready.tail == null) self.ready.tail = tail;
        self.ready.len += count;
        self.mutex.unlock(io);
        if (self.wake_fn) |wake| wake(self.wake_context);
    }

    fn preDecode(a: Allocator, method: []const u8, res: rpc.CallResult) Decoded {
        if (res.response.value.@"error" != null) return .none;
        if (std.mem.eql(u8, method, "snapshot")) {
            if (res.codec == .raw_segments) {
                return .{ .snapshot_v2 = decodeRawSegments(a, res.response.value.result.bytes) catch return .none };
            }
            return .{ .snapshot = res.decode(p.Snapshot, a) catch return .none };
        }
        if (std.mem.eql(u8, method, "thread.markers")) {
            return .{ .thread_markers = res.decode(p.ThreadMarkers, a) catch return .none };
        }
        if (std.mem.eql(u8, method, "ping")) {
            return .{ .connect_info = res.decode(p.ConnectInfo, a) catch return .none };
        }
        if (std.mem.eql(u8, method, "settings.get") or std.mem.eql(u8, method, "settings.save")) {
            return .{ .settings = res.decode(p.SettingsState, a) catch return .none };
        }
        if (std.mem.eql(u8, method, "usage.stats")) {
            return .{ .usage = res.decode(p.UsageStats, a) catch return .none };
        }
        if (std.mem.eql(u8, method, "storage.stats")) {
            return .{ .storage = res.decode(p.StorageStats, a) catch return .none };
        }
        if (std.mem.eql(u8, method, "cli.config.get") or std.mem.eql(u8, method, "cli.config.save")) {
            return .{ .cli_capabilities = res.decode(p.CliTerminalCapabilities, a) catch return .none };
        }
        if (std.mem.eql(u8, method, "files")) {
            return .{ .files = res.decode(?[]const p.FileNode, a) catch return .none };
        }
        if (std.mem.eql(u8, method, "changes")) {
            return .{ .changes = res.decode(?[]const p.Change, a) catch return .none };
        }
        if (std.mem.eql(u8, method, "diff") or std.mem.eql(u8, method, "git.commit.diff")) {
            return .{ .file_diff = res.decode(p.FileDiff, a) catch return .none };
        }
        return .none;
    }

    fn publish(self: *AsyncWorker, node: *Completion) void {
        const io = self.client.io;
        self.mutex.lockUncancelable(io);
        const needs_wake = self.ready.head == null;
        self.ready.push(node);
        self.mutex.unlock(io);
        if (needs_wake) if (self.wake_fn) |wake| wake(self.wake_context);
    }

    const HistorySource = struct {
        conn: *v2_conn.PersistentConn,
        allocator: Allocator,
        thread: []const u8,
        timeout_ms: u32,

        pool: *shared.timeline_json.Pool,

        pub fn read(self: HistorySource, before: i64) !shared.timeline_json.Pool.Result(p.History) {
            const params = try std.json.Stringify.valueAlloc(self.allocator, p.HistoryParams{
                .ThreadID = self.thread,
                .Before = before,
                .Limit = 1000,
                .Compact = true,
                .Summaries = true,
            }, .{ .emit_null_optional_fields = false });
            defer self.allocator.free(params);
            const reply = try self.conn.call(self.allocator, "history", "", params, self.timeout_ms);
            defer reply.deinit();
            if (reply.response.value.@"error" != null or reply.codec != .json) return error.HistoryUnavailable;
            return self.pool.parseOwned(p.History, reply.response.value.result.bytes, p.parse_options);
        }
    };

    fn fetchHistory(self: *AsyncWorker, conn: *v2_conn.PersistentConn, job: *Completion) !*HistoryCache {
        const latest = if (job.history_detail) &self.detail_ticket else &self.history_ticket;
        const selection = @import("history.zig").Selection{ .latest = latest, .ticket = job.ticket };
        try selection.check();
        const reply = try conn.call(self.allocator, job.method, job.command_id, job.params_json, job.timeout_ms);
        if (job.history_detail) {
            defer reply.deinit();
            try selection.check();
            if (reply.response.value.@"error" != null or reply.codec != .json) return error.HistoryUnavailable;
            return HistoryCache.fromDetail(self.allocator, job.history_floor, reply.response.value.result.bytes);
        }
        return HistoryCache.open(self.allocator, reply, job.history_floor, selection) catch |err| {
            if (err == error.OutOfMemory or err == error.Superseded) return err;
            // A legacy daemon, corrupt block or over-budget transfer can still
            // be read to completion here without involving the event loop.
            const scope = try p.parse(p.HistoryParams, self.allocator, job.params_json);
            defer scope.deinit();
            // Each page is released by collect after interning its fields.
            // Only one bounded idle arena survives between backwards reads.
            var pool = shared.timeline_json.Pool.init(self.allocator, shared.karc.max_history_frame);
            defer pool.deinit();
            const source = HistorySource{ .pool = &pool, .conn = conn, .allocator = self.allocator, .thread = scope.value.ThreadID, .timeout_ms = job.timeout_ms };
            return HistoryCache.collect(self.allocator, job.history_floor, source, selection);
        };
    }

    fn rpcLoop(self: *AsyncWorker, lane: Lane) void {
        self.runLane(lane, switch (lane) {
            .tailnet_watch => &self.tailnet_watch,
            .tailnet_page => &self.tailnet_page,
            else => null,
        });
    }

    fn runLane(self: *AsyncWorker, lane: Lane, read: ?*RemoteRead) void {
        const io = self.client.io;
        var local_stop: ?rpc.Stop = null;
        defer if (local_stop) |*flag| flag.deinit();
        var conn = v2_conn.PersistentConn.init(self.allocator, io, self.client.data_dir, self.client.stop);
        defer conn.deinit();
        const queue = switch (lane) {
            .fg => &self.pending,
            .snapshot => &self.snapshot_pending,
            .history => &self.history_pending,
            .detail => &self.detail_pending,
            .query => &self.query_pending,
            .workspace => &self.workspace_pending,
            .bg => &self.bg_pending,
            .title => unreachable, // Per-conversation workers use titleLoop.
            .github => &self.github_pending,
            .tailnet => &self.tailnet_pending,
            .tailnet_watch, .tailnet_page => &read.?.pending,
            .tailnet_catalog => &self.tailnet_catalog.pending,
            .tailnet_local => &self.tailnet_local_pending,
            .input => &self.input_pending,
        };
        const busy = switch (lane) {
            .fg => &self.rpc_busy,
            .snapshot => &self.snapshot_busy,
            .history => &self.history_busy,
            .detail => &self.detail_busy,
            .query => &self.query_busy,
            .workspace => &self.workspace_busy,
            .bg => &self.bg_busy,
            .title => unreachable,
            .github => &self.github_busy,
            .tailnet => &self.tailnet_busy,
            .tailnet_watch, .tailnet_page, .tailnet_catalog => &read.?.busy,
            .tailnet_local => &self.tailnet_local_busy,
            .input => &self.input_busy,
        };
        while (true) {
            self.mutex.lockUncancelable(io);
            while (queue.head == null and !self.stopping.isSet())
                self.cv.waitUncancelable(io, &self.mutex);
            const node = if (self.stopping.isSet()) null else queue.pop();
            busy.* = node != null;
            const selection = if (node != null and node.?.selection_read) armRead(&local_stop) else null;
            if (read) |r| {
                if (node) |job| {
                    r.active_ticket = job.ticket;
                    conn.stop = r.begin() orelse self.client.stop;
                }
            } else {
                self.selection_stops.set(lane, selection);
                conn.stop = selection orelse self.client.stop;
            }
            self.mutex.unlock(io);
            const job = node orelse return;
            defer {
                self.mutex.lockUncancelable(io);
                busy.* = false;
                if (read) |r| r.active_ticket = 0 else self.selection_stops.set(lane, null);
                self.cv.broadcast(io);
                self.mutex.unlock(io);
            }
            if (job.history_floor > 0) {
                job.outcome = .{ .history_loaded = self.fetchHistory(&conn, job) };
                self.publish(job);
                continue;
            }
            const call_res = if (job.streaming)
                self.client.request(self.allocator, job.method, job.command_id, job.params_json, job.timeout_ms, self, deliverStream)
            else
                conn.call(self.allocator, job.method, job.command_id, job.params_json, job.timeout_ms);
            if (!job.streaming and (selection == null or !selection.?.isSet())) {
                if (call_res) |res| {
                    if (job.preview) {
                        if (res.codec == .json and res.response.value.@"error" == null) {
                            if (PreviewPage.decode(self.decode_allocator, res.response.value.result.bytes)) |page|
                                job.decoded = .{ .preview = page }
                            else |_| {}
                        }
                    } else job.decoded = preDecode(self.decode_allocator, job.method, res);
                } else |_| {}
            }
            job.outcome = .{ .rpc = call_res };
            self.publish(job);
        }
    }

    /// Wait for already accepted outbound RPCs during an orderly desktop close.
    pub fn flushPending(self: *AsyncWorker) void {
        const io = self.client.io;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        while (self.rpc_busy or self.pending.head != null or self.input_busy or self.input_pending.head != null) self.cv.waitUncancelable(io, &self.mutex);
    }
    fn deliverStream(self: *AsyncWorker, result: rpc.CallResult) !void {
        const io = self.client.io;
        self.mutex.lockUncancelable(io);
        while (self.ready.len >= 32 and !self.stopping.isSet()) self.cv.waitUncancelable(io, &self.mutex);
        self.mutex.unlock(io);
        if (self.stopping.isSet()) return error.Canceled;
        const item = try self.allocator.create(Completion);
        item.* = .{ .allocator = self.allocator, .outcome = .{ .rpc = result } };
        self.publish(item);
    }
    fn backendReachable(self: *AsyncWorker, conn: *v2_conn.PersistentConn, err: anyerror) bool {
        switch (err) {
            error.DaemonUnavailable, error.ConnectionRefused, error.FileNotFound, error.Canceled => return false,
            else => {},
        }
        const pong = conn.typed(p.ConnectInfo, self.allocator, "ping", "", null, 600) catch return false;
        defer pong.deinit();
        return std.mem.eql(u8, pong.value.Backend, "kephal");
    }
    fn pollLoop(self: *AsyncWorker, initial: i64) void {
        const io = self.client.io;
        var conn = v2_conn.PersistentConn.init(self.allocator, io, self.client.data_dir, self.client.stop);
        defer conn.deinit();
        var after = initial;
        var online: ?bool = null;
        var quiet = false;
        var retry: PollRetry = .{};
        var spare: ?*Completion = null;
        defer if (spare) |node| node.deinit();
        while (!self.stopping.isSet()) {
            self.mutex.lockUncancelable(io);
            while (self.ready.len >= 32 and !self.stopping.isSet()) self.cv.waitUncancelable(io, &self.mutex);
            self.mutex.unlock(io);
            if (self.stopping.isSet()) return;
            const node = (spare orelse self.allocator.create(Completion)) catch {
                io.sleep(.fromMilliseconds(100), .awake) catch return;
                continue;
            };
            spare = node;
            node.* = .{ .allocator = self.allocator };
            // Use a 1ms non-blocking probe on initial connect/reconnect so cold-start
            // does not stall for 1000ms waiting on an empty long-poll before setting
            // store.connected = true and dispatching snapshot/settings/probe RPCs.
            // Events wake the long poll immediately. Only extend the deadline
            // after an empty poll, never during connection or recovery.
            const wait_ms: i64 = if (online != true) 1 else if (quiet and !self.notify_on_poll.load(.acquire)) 4000 else 1000;
            const timeout_ms: u32 = @intCast(@max(1000, @min(wait_ms, 4000) + 3000));
            const batch = conn.typed(?[]const p.DaemonEvent, self.allocator, "events", "", p.EventsParams{ .After = after, .WaitMillis = wait_ms, .ClientKind = "gui" }, timeout_ms) catch |err| {
                quiet = false;
                if (self.stopping.isSet()) return;
                const step = retry.failed(@intCast(std.Io.Clock.awake.now(io).toMilliseconds()));
                if (step != .wait) {
                    // A slow or invalid events reply need not imply process loss.
                    // Keep the cursor and use snapshots until polling works again.
                    const alive = self.backendReachable(&conn, err);
                    if (self.stopping.isSet()) return;
                    node.outcome = .{ .connection = if (alive) null else err };
                    node.recovery_poll = alive or step == .retry;
                    online = alive;
                    // A replacement daemon may have a new database and a lower sequence.
                    if (!alive) after = 0;
                    spare = null;
                    self.publish(node);
                }
                const backoff_ms: i64 = if (online == true) 500 else if (retry.delay_ms == 1000) 35 else 200;
                io.sleep(.fromMilliseconds(backoff_ms), .awake) catch return;
                continue;
            };
            retry = .{};
            const events = batch.value orelse &.{};
            const requested = self.notify_on_poll.swap(false, .acq_rel);
            quiet = online == true and events.len == 0 and !requested;
            if (events.len != 0) {
                for (events) |ev| after = @max(after, ev.seq);
                node.outcome = .{ .events = batch };
                spare = null;
                self.publish(node);
            } else {
                batch.deinit();
                if (online != true or requested) {
                    node.outcome = .{ .connection = null };
                    spare = null;
                    self.publish(node);
                }
            }
            online = true;
        }
    }
};
