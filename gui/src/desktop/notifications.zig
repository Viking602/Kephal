//! Cross-platform native desktop notification engine.
//! Tracks snapshot transitions (run completion, approval required, run failure),
//! redacts sensitive tokens, deduplicates within an 8s window, and dispatches
//! through `platform.notify` when the app is unfocused or on a different thread.
const std = @import("std");
const platform = @import("ui").platform;
const protocol = @import("app").protocol;

pub const EventKind = enum { completed, waiting_input, err };

pub const Engine = struct {
    a: std.mem.Allocator,
    window_focused: bool = true,
    known_runs: std.StringHashMapUnmanaged([]u8) = .empty,
    known_approvals: std.StringHashMapUnmanaged(void) = .empty,
    recent_sent: std.AutoHashMapUnmanaged(u64, u64) = .empty,
    initialized: bool = false,

    pub fn init(a: std.mem.Allocator) Engine {
        return .{ .a = a };
    }

    pub fn deinit(self: *Engine) void {
        var it = self.known_runs.iterator();
        while (it.next()) |e| {
            self.a.free(e.key_ptr.*);
            self.a.free(e.value_ptr.*);
        }
        self.known_runs.deinit(self.a);
        var ait = self.known_approvals.keyIterator();
        while (ait.next()) |k| self.a.free(k.*);
        self.known_approvals.deinit(self.a);
        self.recent_sent.deinit(self.a);
    }

    pub fn observeSnapshot(
        self: *Engine,
        snap: protocol.Snapshot,
        active_thread: []const u8,
        cfg: protocol.NotificationConfig,
    ) void {
        const runs = snap.Runs orelse &.{};
        const approvals = snap.Approvals orelse &.{};
        const threads = snap.Threads orelse &.{};

        if (!self.initialized) {
            for (runs) |run| {
                self.rememberRun(run.ID, run.State) catch {};
            }
            for (approvals) |ap| {
                if (std.ascii.eqlIgnoreCase(ap.State, "pending")) {
                    self.rememberApproval(ap.ID) catch {};
                }
            }
            self.initialized = true;
            return;
        }

        for (runs) |run| {
            const prev = self.known_runs.get(run.ID);
            const changed = prev == null or !std.mem.eql(u8, prev.?, run.State);
            if (changed) {
                const was_active = prev != null and (std.ascii.eqlIgnoreCase(prev.?, "running") or std.ascii.eqlIgnoreCase(prev.?, "queued") or std.ascii.eqlIgnoreCase(prev.?, "starting"));
                self.rememberRun(run.ID, run.State) catch {};
                if (!was_active) continue;
                const on_other_thread = !std.mem.eql(u8, run.ThreadID, active_thread);
                if (self.window_focused and !on_other_thread) continue;

                const thread_title = findThreadTitle(threads, run.ThreadID);
                if (std.ascii.eqlIgnoreCase(run.State, "completed") or std.ascii.eqlIgnoreCase(run.State, "done")) {
                    self.dispatch(cfg, .completed, thread_title, "Run completed", run.ID);
                } else if (std.ascii.eqlIgnoreCase(run.State, "failed") or std.ascii.eqlIgnoreCase(run.State, "error")) {
                    const detail = if (run.Detail.len > 0) run.Detail else "Run failed";
                    self.dispatch(cfg, .err, thread_title, detail, run.ID);
                }
            }
        }

        for (approvals) |ap| {
            if (!std.ascii.eqlIgnoreCase(ap.State, "pending")) continue;
            if (self.known_approvals.contains(ap.ID)) continue;
            self.rememberApproval(ap.ID) catch {};
            const on_other_thread = !std.mem.eql(u8, ap.ThreadID, active_thread);
            if (self.window_focused and !on_other_thread) continue;
            const thread_title = findThreadTitle(threads, ap.ThreadID);
            const body = if (ap.Summary.len > 0) ap.Summary else "Approval required";
            self.dispatch(cfg, .waiting_input, thread_title, body, ap.ID);
        }
    }

    pub fn sendTest(self: *Engine, cfg: protocol.NotificationConfig, title: []const u8, body: []const u8) !void {
        const safe = try redactSecrets(self.a, body);
        defer self.a.free(safe);
        try platform.notify(self.a, title, safe, cfg.mute_sound);
    }

    fn dispatch(self: *Engine, cfg: protocol.NotificationConfig, kind: EventKind, title: []const u8, raw_body: []const u8, dedup_key: []const u8) void {
        if (cfg.disable_all) return;
        switch (kind) {
            .completed => if (cfg.disable_completed) return,
            .waiting_input => if (cfg.disable_waiting_input) return,
            .err => if (cfg.disable_error) return,
        }
        const now_ms = platform.tickMs();
        const key_hash = std.hash.Wyhash.hash(@intFromEnum(kind), dedup_key);
        if (self.recent_sent.get(key_hash)) |last_ms| {
            if (now_ms -| last_ms < 8_000) return;
        }
        if (self.recent_sent.count() > 256) self.recent_sent.clearRetainingCapacity();
        self.recent_sent.put(self.a, key_hash, now_ms) catch {};

        const clean_title = if (title.len > 0) title else "Kephal";
        const redacted = redactSecrets(self.a, raw_body) catch return;
        defer self.a.free(redacted);
        const clipped = if (redacted.len > 180) redacted[0..180] else redacted;
        platform.notify(self.a, clean_title, clipped, cfg.mute_sound) catch {};
    }

    fn rememberRun(self: *Engine, id: []const u8, state: []const u8) !void {
        if (id.len == 0) return;
        const val = try self.a.dupe(u8, state);
        errdefer self.a.free(val);
        const gop = try self.known_runs.getOrPut(self.a, id);
        if (gop.found_existing) {
            self.a.free(gop.value_ptr.*);
            gop.value_ptr.* = val;
        } else {
            gop.key_ptr.* = try self.a.dupe(u8, id);
            gop.value_ptr.* = val;
        }
    }

    fn rememberApproval(self: *Engine, id: []const u8) !void {
        if (id.len == 0) return;
        const gop = try self.known_approvals.getOrPut(self.a, id);
        if (!gop.found_existing) {
            gop.key_ptr.* = try self.a.dupe(u8, id);
        }
    }
};

fn findThreadTitle(threads: []const protocol.Thread, id: []const u8) []const u8 {
    for (threads) |t| {
        if (std.mem.eql(u8, t.ID, id)) {
            if (t.Title.len > 0) return t.Title;
            break;
        }
    }
    return "Kephal";
}

/// Redact common API keys / Bearer tokens before displaying in OS notification banners.
pub fn redactSecrets(a: std.mem.Allocator, input: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var i: usize = 0;
    while (i < input.len) {
        const rest = input[i..];
        const prefixes = [_][]const u8{ "sk-", "ghp_", "gho_", "AIza", "xoxb-", "Bearer " };
        var matched: ?[]const u8 = null;
        for (prefixes) |pref| {
            if (std.mem.startsWith(u8, rest, pref)) {
                matched = pref;
                break;
            }
        }
        if (matched) |pref| {
            if (std.mem.eql(u8, pref, "Bearer ")) {
                try out.appendSlice(a, "Bearer [REDACTED]");
                i += pref.len;
            } else {
                try out.appendSlice(a, "[REDACTED]");
                i += pref.len;
            }
            while (i < input.len and !std.ascii.isWhitespace(input[i]) and input[i] != '"' and input[i] != '\'' and input[i] != ',') {
                i += 1;
            }
        } else {
            try out.append(a, input[i]);
            i += 1;
        }
    }
    return try out.toOwnedSlice(a);
}
