//! One AskState per workbench. Drafts survive timeline virtualization and are
//! invalidated when an approval's digest changes. Actions borrow the frame arena.
const std = @import("std");
const b = @import("mod.zig");
const t = @import("tool_classify.zig");
const diffs = @import("inline_diff.zig");
const A = std.mem.Allocator;
const Editor = b.core.editor_core.EditorCore;
const Q = b.p.AskUserQuestion;
const rect = b.rect;

fn fadePaused(c: *const b.C) bool {
    return !c.scheduler.window_visible or (c.layer.motion_layer == .workbench and c.scheduler.modal_occludes_workbench);
}

const Answer = struct {
    selected: std.AutoHashMapUnmanaged(u64, void) = .empty,
    custom: bool = false,
    editor: ?Editor = null,
    custom_tween: b.core.motion.Tween = .init(0, 0, 0, .disclosureOpen),
    custom_serial: u64 = 0,
    fn text(self: *Answer) []const u8 {
        return if (self.custom) if (self.editor) |*ed| t.trim(ed.text()) else "" else "";
    }
    fn customOpen(self: *Answer, c: *b.C) f32 {
        const target: f64 = if (self.custom) 1.0 else 0.0;
        if (self.custom_serial == c.serial) return @floatCast(self.custom_tween.value);
        if (self.custom_serial == 0 or c.instant_transition) {
            self.custom_tween = .init(target, target, 0, .disclosureOpen);
        } else {
            if (self.custom_tween.to != target) {
                const rm = c.scheduler.reduce_motion;
                self.custom_tween.retargetProportional(target, if (rm) 0.14 else 0.20, 0.05, if (rm) .easeOut else .disclosureOpen);
            } else if (!fadePaused(c)) {
                _ = self.custom_tween.step(c.dt);
            }
        }
        self.custom_serial = c.serial;
        if (self.custom_tween.active) c.animate();
        return @floatCast(self.custom_tween.value);
    }
    fn deinit(self: *Answer, a: A) void {
        self.selected.deinit(a);
        if (self.editor) |*ed| ed.deinit();
    }
};

const Draft = struct {
    digest: u64,
    active: usize = 0,
    body_scroll: f32 = 0,
    step_dir: f32 = 1,
    step_tween: b.core.motion.Tween = .init(1, 1, 0, .disclosureOpen),
    step_started: bool = false,
    step_serial: u64 = 0,
    card_h_tween: b.core.motion.Tween = .init(0, 0, 0, .disclosureOpen),
    card_h_width: f32 = 0,
    card_h_serial: u64 = 0,
    answers: std.AutoHashMapUnmanaged(u64, Answer) = .empty,
    fn deinit(self: *Draft, a: A) void {
        var iter = self.answers.valueIterator();
        while (iter.next()) |v| v.deinit(a);
        self.answers.deinit(a);
    }
    fn setStep(self: *Draft, next: usize, c: *b.C) void {
        if (next == self.active) return;
        self.step_dir = if (next > self.active) 1 else -1;
        self.active = next;
        self.body_scroll = 0;
        if (c.instant_transition or fadePaused(c)) {
            self.step_tween = .init(1, 1, 0, .disclosureOpen);
            self.step_started = true;
            c.requestFrame();
            return;
        }
        const rm = c.scheduler.reduce_motion;
        self.step_tween = .init(0, 1, if (rm) 0.14 else 0.22, if (rm) .easeOut else .disclosureOpen);
        self.step_started = false;
        c.animate();
    }
    fn stepProgress(self: *Draft, c: *b.C) f32 {
        if (!self.step_tween.active) return 1;
        if (self.step_serial == c.serial) return @floatCast(self.step_tween.value);
        self.step_serial = c.serial;
        if (c.instant_transition) {
            self.step_tween.snap();
            return 1;
        }
        if (!fadePaused(c)) {
            if (!self.step_started) {
                self.step_started = true;
            } else {
                _ = self.step_tween.step(c.dt);
            }
        }
        if (self.step_tween.active) c.animate();
        return @floatCast(self.step_tween.value);
    }
    fn animatedHeight(self: *Draft, c: *b.C, width: f32, target_h: f32) f32 {
        if (self.card_h_serial == c.serial) return @floatCast(self.card_h_tween.value);
        if (self.card_h_serial == 0 or @abs(self.card_h_width - width) > 1.0 or c.instant_transition or c.scheduler.reduce_motion) {
            self.card_h_tween = .init(target_h, target_h, 0, .disclosureOpen);
        } else {
            if (@abs(self.card_h_tween.to - target_h) > 0.5) {
                self.card_h_tween.retargetProportional(target_h, 0.20, 0.06, .disclosureOpen);
            } else if (!c.paused()) {
                _ = self.card_h_tween.step(c.dt);
            }
        }
        self.card_h_width = width;
        self.card_h_serial = c.serial;
        if (self.card_h_tween.active) c.animate();
        return @floatCast(self.card_h_tween.value);
    }
    fn isAnimating(self: *const Draft) bool {
        if (self.step_tween.active or self.card_h_tween.active) return true;
        var it = self.answers.valueIterator();
        while (it.next()) |ans| {
            if (ans.custom_tween.active) return true;
        }
        return false;
    }
};

pub const Outcome = enum {
    submitted,
    approved,
    session_approved,
    declined,
    skipped,
};

const EnterAnim = struct {
    tween: b.core.motion.Tween,
    started: bool = false,
    seen_serial: u64 = 0,
};

pub const ExitingCard = struct {
    id: u64,
    outcome: Outcome,
    start_h: f32,
    elapsed: f64 = 0,
    started: bool = false,
    reduce_motion: bool = false,
    title_buf: [96]u8 = undefined,
    title_len: usize = 0,
    detail_buf: [160]u8 = undefined,
    detail_len: usize = 0,

    pub const confirm_h: f32 = 52;
    const morph_dur: f64 = 0.17;
    const hold_dur: f64 = 0.17;
    const exit_dur: f64 = 0.18;
    const total_dur: f64 = morph_dur + hold_dur + exit_dur;
    const rm_dur: f64 = 0.15;

    pub fn title(self: *const ExitingCard) []const u8 {
        return self.title_buf[0..self.title_len];
    }
    pub fn detail(self: *const ExitingCard) []const u8 {
        return self.detail_buf[0..self.detail_len];
    }
    pub fn finished(self: *const ExitingCard) bool {
        return self.elapsed >= (if (self.reduce_motion) rm_dur else total_dur);
    }
    pub fn reservedHeight(self: *const ExitingCard) f32 {
        const base = @max(self.start_h, confirm_h);
        if (self.reduce_motion) {
            return if (self.elapsed >= rm_dur) 0 else confirm_h;
        }
        if (self.elapsed < morph_dur) {
            const mp: f32 = @floatCast(b.core.motion.Easing.sample(.disclosureOpen, std.math.clamp(self.elapsed / morph_dur, 0, 1)));
            return std.math.lerp(base, confirm_h, mp);
        }
        if (self.elapsed < morph_dur + hold_dur) return confirm_h;
        const et: f32 = @floatCast(b.core.motion.Easing.sample(.exitEase, std.math.clamp((self.elapsed - morph_dur - hold_dur) / exit_dur, 0, 1)));
        const rem = 1.0 - et;
        return if (rem <= 0.002) 0 else @max(1.0, confirm_h * rem);
    }
    pub fn paintHeight(self: *const ExitingCard) f32 {
        const base = @max(self.start_h, confirm_h);
        if (self.reduce_motion) return confirm_h;
        if (self.elapsed < morph_dur) {
            const mp: f32 = @floatCast(b.core.motion.Easing.sample(.disclosureOpen, std.math.clamp(self.elapsed / morph_dur, 0, 1)));
            return std.math.lerp(base, confirm_h, mp);
        }
        return confirm_h;
    }
};

const DecidedMark = struct {
    digest: u64,
    at: f64,
};

fn copyTruncated(buf: []u8, raw: []const u8) usize {
    const src = t.trim(raw);
    if (src.len == 0 or buf.len == 0) return 0;
    if (src.len <= buf.len) {
        @memcpy(buf[0..src.len], src);
        return src.len;
    }
    const ellipsis = "…";
    const cap = if (buf.len > ellipsis.len) buf.len - ellipsis.len else buf.len;
    var end: usize = 0;
    var i: usize = 0;
    while (i < src.len) {
        const step = std.unicode.utf8ByteSequenceLength(src[i]) catch 1;
        if (i + step > cap or i + step > src.len) break;
        i += step;
        end = i;
    }
    @memcpy(buf[0..end], src[0..end]);
    if (buf.len > ellipsis.len) {
        @memcpy(buf[end .. end + ellipsis.len], ellipsis);
        return end + ellipsis.len;
    }
    return end;
}

pub const AskState = struct {
    allocator: A,
    drafts: std.AutoHashMapUnmanaged(u64, Draft) = .empty,
    // Keep submitted answers out of the live draft pruning pass until the RPC completes.
    submitted: std.AutoHashMapUnmanaged(u64, Draft) = .empty,
    enters: std.AutoHashMapUnmanaged(u64, EnterAnim) = .empty,
    known_cards: std.AutoHashMapUnmanaged(u64, void) = .empty,
    exiting: std.ArrayList(ExitingCard) = .empty,
    decided: std.AutoHashMapUnmanaged(u64, DecidedMark) = .empty,
    last_step_serial: u64 = 0,
    sync_serial: u64 = 0,

    pub fn init(a: A) AskState {
        return .{ .allocator = a };
    }
    pub fn deinit(self: *AskState) void {
        var it = self.drafts.valueIterator();
        while (it.next()) |draft| draft.deinit(self.allocator);
        self.drafts.deinit(self.allocator);
        var pending = self.submitted.valueIterator();
        while (pending.next()) |draft| draft.deinit(self.allocator);
        self.submitted.deinit(self.allocator);
        self.enters.deinit(self.allocator);
        self.known_cards.deinit(self.allocator);
        self.exiting.deinit(self.allocator);
        self.decided.deinit(self.allocator);
        self.* = undefined;
    }
    /// Clear transient enter/exit/optimistic-decision states when switching threads.
    pub fn clearTransient(self: *AskState) void {
        self.enters.clearRetainingCapacity();
        self.known_cards.clearRetainingCapacity();
        self.exiting.clearRetainingCapacity();
        self.decided.clearRetainingCapacity();
        self.last_step_serial = 0;
        self.sync_serial = 0;
    }
    pub fn hasExiting(self: *const AskState) bool {
        return self.exiting.items.len > 0;
    }
    pub fn isAnimating(self: *const AskState) bool {
        if (self.enters.count() > 0 or self.exiting.items.len > 0) return true;
        var it = self.drafts.valueIterator();
        while (it.next()) |draft| {
            if (draft.isAnimating()) return true;
        }
        return false;
    }
    pub fn isOptimisticallyHidden(self: *AskState, id: u64, digest: u64, now: f64) bool {
        const mark = self.decided.get(id) orelse return false;
        if (mark.digest != digest) {
            _ = self.decided.remove(id);
            return false;
        }
        for (self.exiting.items) |*ex| {
            if (ex.id == id) return true;
        }
        if (now - mark.at < 2.5) return true;
        _ = self.decided.remove(id);
        return false;
    }
    pub fn markDecided(self: *AskState, id: u64, digest: u64, now: f64) !void {
        try self.decided.put(self.allocator, id, .{ .digest = digest, .at = now });
    }
    pub fn beginExit(self: *AskState, c: *b.C, id: u64, outcome: Outcome, start_h: f32, title_text: []const u8, detail_text: []const u8) !void {
        _ = self.enters.remove(id);
        _ = self.known_cards.remove(id);
        if (c.instant_transition or fadePaused(c)) return;
        for (self.exiting.items) |*existing| {
            if (existing.id == id) return;
        }
        var card = ExitingCard{
            .id = id,
            .outcome = outcome,
            .start_h = @max(start_h, ExitingCard.confirm_h),
            .elapsed = 0,
            .started = false,
            .reduce_motion = c.scheduler.reduce_motion,
        };
        card.title_len = copyTruncated(&card.title_buf, title_text);
        card.detail_len = copyTruncated(&card.detail_buf, detail_text);
        try self.exiting.append(self.allocator, card);
        c.animate();
    }
    /// Advance all active enter & exit animations at most once per frame.
    pub fn stepDockMotion(self: *AskState, c: *b.C, live_ids: []const u64) !void {
        if (self.last_step_serial == c.serial) return;
        self.last_step_serial = c.serial;
        self.sync_serial = c.serial;

        // Register newly appearing live cards and start their entrance animation.
        for (live_ids) |id| {
            if (!self.known_cards.contains(id)) {
                try self.known_cards.put(self.allocator, id, {});
                if (!c.instant_transition and c.serial > 1) {
                    const rm = c.scheduler.reduce_motion;
                    try self.enters.put(self.allocator, id, .{
                        .tween = .init(0, 1, if (rm) 0.15 else 0.28, if (rm) .easeOut else .disclosureOpen),
                        .started = false,
                        .seen_serial = c.serial,
                    });
                }
            } else if (self.enters.getPtr(id)) |ent| {
                ent.seen_serial = c.serial;
            }
        }

        // Prune known_cards and enters that are no longer live.
        var known_it = self.known_cards.iterator();
        while (known_it.next()) |kv| {
            var present = false;
            for (live_ids) |id| {
                if (id == kv.key_ptr.*) {
                    present = true;
                    break;
                }
            }
            if (!present) {
                const dead_id = kv.key_ptr.*;
                _ = self.known_cards.remove(dead_id);
                _ = self.enters.remove(dead_id);
            }
        }

        // Advance active entrance tweens.
        var ent_it = self.enters.iterator();
        while (ent_it.next()) |kv| {
            const ent = kv.value_ptr;
            if (c.instant_transition) {
                ent.tween.snap();
            } else if (!fadePaused(c)) {
                if (!ent.started) {
                    ent.started = true;
                } else {
                    _ = ent.tween.step(c.dt);
                }
            }
            if (ent.tween.active) {
                c.animate();
            } else {
                _ = self.enters.remove(kv.key_ptr.*);
            }
        }

        // Advance active exiting confirmation cards.
        var i: usize = 0;
        while (i < self.exiting.items.len) {
            var ex = &self.exiting.items[i];
            if (c.instant_transition) {
                _ = self.exiting.orderedRemove(i);
                continue;
            }
            if (!fadePaused(c)) {
                if (!ex.started) {
                    ex.started = true;
                } else {
                    ex.elapsed += @max(0, c.dt);
                }
            }
            if (ex.finished()) {
                _ = self.exiting.orderedRemove(i);
                continue;
            }
            c.animate();
            i += 1;
        }
    }
    pub fn enterProgress(self: *const AskState, id: u64) f32 {
        if (self.enters.get(id)) |ent| return @floatCast(ent.tween.value);
        return 1.0;
    }
    pub fn finishAnswer(self: *AskState, thread_id: []const u8, id: u64, ok: bool) void {
        if (!ok) {
            for (self.exiting.items, 0..) |ex, i| {
                if (ex.id == id) {
                    _ = self.exiting.orderedRemove(i);
                    break;
                }
            }
        }
        if (ok) {
            const removed = self.submitted.fetchRemove(b.keyId(id, thread_id)) orelse return;
            var draft = removed.value;
            draft.deinit(self.allocator);
        }
    }

    // A failed submission can complete while another thread is showing. Its
    // draft belongs to the original card and is reclaimed when that card returns.
    fn restoreAnswer(self: *AskState, thread_id: []const u8, id: u64) !void {
        const key = b.keyId(id, thread_id);
        if (!self.submitted.contains(key)) return;
        try self.drafts.ensureUnusedCapacity(self.allocator, 1);
        const draft = self.submitted.fetchRemove(key).?.value;
        if (self.drafts.fetchPutAssumeCapacity(id, draft)) |prev| {
            var old = prev.value;
            old.deinit(self.allocator);
        }
    }

    pub fn forget(self: *AskState, id: []const u8) void {
        self.forgetKey(b.keyId(b.id("ask"), id));
    }
    pub fn forgetKey(self: *AskState, key: u64) void {
        if (self.drafts.fetchRemove(key)) |removed| {
            var draft = removed.value;
            draft.deinit(self.allocator);
        }
    }
    pub fn retainPending(self: *AskState, approvals: []const b.p.Approval, pending: []const usize) void {
        self.retainPendingAll(approvals, pending, &.{}, &.{});
    }
    pub fn retainPendingAll(
        self: *AskState,
        approvals: []const b.p.Approval,
        pending: []const usize,
        entries: []const b.p.Entry,
        async_pending: []const usize,
    ) void {
        var it = self.drafts.iterator();
        while (it.next()) |entry| {
            var keep = false;
            for (pending) |i| {
                const key = b.keyId(b.id("ask"), approvals[i].ID);
                if (key == entry.key_ptr.* and entry.value_ptr.digest == b.keyId(key, approvals[i].Digest)) {
                    keep = true;
                    break;
                }
            }
            if (!keep) {
                for (async_pending) |i| {
                    if (i >= entries.len) continue;
                    const key = asyncDraftId(entries[i]);
                    if (key == entry.key_ptr.* and entry.value_ptr.digest == b.keyId(key, entries[i].Text)) {
                        keep = true;
                        break;
                    }
                }
            }
            if (!keep) {
                entry.value_ptr.deinit(self.allocator);
                _ = self.drafts.remove(entry.key_ptr.*);
            }
        }
        var dec_it = self.decided.iterator();
        while (dec_it.next()) |entry| {
            var keep = false;
            for (pending) |i| {
                const key = b.keyId(b.id("ask"), approvals[i].ID);
                if (key == entry.key_ptr.* and entry.value_ptr.digest == b.keyId(key, approvals[i].Digest)) {
                    keep = true;
                    break;
                }
            }
            if (!keep) _ = self.decided.remove(entry.key_ptr.*);
        }
    }
    fn get(self: *AskState, id: u64, digest: u64) !*Draft {
        const slot = try self.drafts.getOrPut(self.allocator, id);
        if (!slot.found_existing) slot.value_ptr.* = .{ .digest = digest } else if (slot.value_ptr.digest != digest) {
            slot.value_ptr.deinit(self.allocator);
            slot.value_ptr.* = .{ .digest = digest };
        }
        return slot.value_ptr;
    }
};

pub const OptionLabel = struct { text: []const u8, recommended: bool };
pub fn optionLabel(raw: []const u8) OptionLabel {
    const s = t.trim(raw);
    for ([_][]const u8{ "(Recommended)", "（推荐）", "(推荐)", "[推荐]", "【推荐】", " 推荐", "推荐" }) |suffix| {
        if (s.len > suffix.len and std.ascii.endsWithIgnoreCase(s, suffix)) return .{ .text = t.trim(s[0 .. s.len - suffix.len]), .recommended = true };
    }
    return .{ .text = s, .recommended = false };
}

pub fn isPermissionApproval(method: []const u8) bool {
    return b.contains(method, "permissions/requestApproval") or b.contains(method, "requestPermission") or b.contains(method, "permissions");
}

pub fn isQuestion(method: []const u8) bool {
    return b.same(method, "item/tool/requestUserInput") or isAsyncUserInput(method);
}

pub fn isAsyncUserInput(method: []const u8) bool {
    return b.contains(method, "request_user_input_async") or b.contains(method, "async");
}

pub fn isAsyncUserInputEvent(e: b.p.Entry) bool {
    return b.same(e.Kind, "event") and std.ascii.eqlIgnoreCase(t.trim(e.Title), "async_user_input");
}

pub fn asyncDraftId(e: b.p.Entry) u64 {
    return if (e.ID.len > 0) b.keyId(b.id("ask.async"), e.ID) else b.keyId(b.id("ask.async"), std.mem.asBytes(&e.Seq));
}

fn skipJsonWs(s: []const u8, pos: usize) usize {
    var i = pos;
    while (i < s.len and (s[i] == ' ' or s[i] == '\t' or s[i] == '\r' or s[i] == '\n')) : (i += 1) {}
    return i;
}

fn skipJsonString(s: []const u8, pos: usize) ?usize {
    if (pos >= s.len or s[pos] != '"') return null;
    var i = pos + 1;
    while (i < s.len) : (i += 1) {
        if (s[i] == '\\') {
            i += 1;
            if (i >= s.len) return null;
        } else if (s[i] == '"') {
            return i + 1;
        }
    }
    return null;
}

fn skipJsonValue(s: []const u8, start: usize) ?usize {
    var i = skipJsonWs(s, start);
    if (i >= s.len) return null;
    switch (s[i]) {
        '"' => return skipJsonString(s, i),
        '{', '[' => {
            var depth: usize = 0;
            while (i < s.len) {
                switch (s[i]) {
                    '"' => i = skipJsonString(s, i) orelse return null,
                    '{', '[' => {
                        depth += 1;
                        i += 1;
                    },
                    '}', ']' => {
                        depth -= 1;
                        i += 1;
                        if (depth == 0) return i;
                    },
                    else => i += 1,
                }
            }
            return null;
        },
        else => {
            while (i < s.len) : (i += 1) {
                switch (s[i]) {
                    ',', '}', ']', ' ', '\t', '\r', '\n' => return i,
                    else => {},
                }
            }
            return i;
        },
    }
}

fn findTopLevelJsonBool(raw: []const u8, key: []const u8) ?bool {
    var i = skipJsonWs(raw, 0);
    if (i >= raw.len or raw[i] != '{') return null;
    i += 1;
    while (true) {
        i = skipJsonWs(raw, i);
        if (i >= raw.len or raw[i] == '}') return null;
        if (raw[i] == ',') {
            i += 1;
            continue;
        }
        if (raw[i] != '"') return null;
        const key_end = skipJsonString(raw, i) orelse return null;
        const k = raw[i + 1 .. key_end - 1];
        i = skipJsonWs(raw, key_end);
        if (i >= raw.len or raw[i] != ':') return null;
        i = skipJsonWs(raw, i + 1);
        if (std.mem.eql(u8, k, key)) {
            const val_end = skipJsonValue(raw, i) orelse return null;
            const val = raw[i..val_end];
            if (std.mem.eql(u8, val, "false")) return false;
            if (std.mem.eql(u8, val, "true")) return true;
            return null;
        }
        i = skipJsonValue(raw, i) orelse return null;
    }
}

pub fn isNonblockingApproval(item: b.p.Approval) bool {
    if (isAsyncUserInput(item.Method)) return true;
    if (!b.same(item.Method, "item/tool/requestUserInput") or std.mem.indexOf(u8, item.Summary, "\"isBlocking\"") == null) return false;
    return findTopLevelJsonBool(item.Summary, "isBlocking") == false;
}

test "blocking and asynchronous Codex approvals carry the same method" {
    const method = "item/tool/requestUserInput";
    try std.testing.expect(isNonblockingApproval(.{ .Method = method, .Summary = "{\"questions\":[],\"isBlocking\":false}" }));
    try std.testing.expect(!isNonblockingApproval(.{ .Method = method, .Summary = "{\"questions\":[],\"isBlocking\":true}" }));
    try std.testing.expect(!isNonblockingApproval(.{ .Method = method, .Summary = "{\"questions\":[]}" }));
    // Large (>1KB) multi-option JSON must not fail due to small stack scratch limits.
    const big = "{\"itemId\":\"nb-big\",\"questions\":[{\"id\":\"q1\",\"header\":\"Architecture\",\"question\":\"Choose the persistence and synchronization approach for the new multi-window workspace engine across macOS, Linux and Windows platforms with offline support and conflict recovery\",\"options\":[{\"label\":\"Option A (Recommended)\",\"description\":\"Full WAL-backed SQLite store with deterministic sequence numbers and incremental timeline pagination across sessions\"},{\"label\":\"Option B\",\"description\":\"Append-only event log with background compaction and periodic snapshot checkpoints for low write amplification\"},{\"label\":\"Option C\",\"description\":\"Hybrid in-memory projection with durable journaled mutations and optimistic local state reconciliation\"}]}],\"isBlocking\":false}";
    try std.testing.expect(big.len > 600);
    try std.testing.expect(isNonblockingApproval(.{ .Method = method, .Summary = big }));
    // Nested "isBlocking":false inside a question string must NOT mark a blocking ask as non-blocking.
    try std.testing.expect(!isNonblockingApproval(.{ .Method = method, .Summary = "{\"questions\":[{\"question\":\"Check \\\"isBlocking\\\":false flag\"}],\"isBlocking\":true}" }));
}

test "parseAsyncQuestions supports string options, title fallback, default custom input, and answer text formatting" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const ev = b.p.Entry{
        .ID = "async-ask-m1",
        .Kind = "event",
        .Title = "async_user_input",
        .Text = "{\"itemId\":\"m1\",\"isBlocking\":false,\"questions\":[{\"title\":\"Keep cache?\",\"options\":[\"Yes\",\"No\"]},{\"id\":\"mode\",\"question\":\"Mode?\",\"options\":[{\"label\":\"Fast\"},{\"label\":\"Safe\"}]}]}",
    };
    try std.testing.expect(isAsyncUserInputEvent(ev));
    try std.testing.expectEqualStrings("m1", try asyncItemId(alloc, ev.Text));
    try std.testing.expectEqualStrings("Keep cache?", try firstQuestionPreview(alloc, ev.Text));
    const qs = try parseAsyncQuestions(alloc, ev);
    try std.testing.expectEqual(@as(usize, 2), qs.len);
    try std.testing.expectEqualStrings("Keep cache?", qs[0].question);
    try std.testing.expectEqualStrings("Yes", qs[0].options.?[0].label);
    try std.testing.expect(customAllowed(qs[0]));

    var draft = Draft{ .digest = 1 };
    defer draft.deinit(std.testing.allocator);
    const key: u64 = 12345;
    const q0_key = b.keyId(key, try questionId(alloc, qs[0], 0));
    var a0: Answer = .{};
    try a0.selected.put(std.testing.allocator, b.keyId(q0_key, "Yes"), {});
    try draft.answers.put(std.testing.allocator, q0_key, a0);
    try std.testing.expectEqualStrings("Keep cache?: Yes", try formatAnswersText(alloc, qs, key, &draft));

    const q1_key = b.keyId(key, try questionId(alloc, qs[1], 1));
    var a1: Answer = .{};
    try a1.selected.put(std.testing.allocator, b.keyId(q1_key, "Safe"), {});
    try draft.answers.put(std.testing.allocator, q1_key, a1);
    try std.testing.expectEqualStrings("- Keep cache?: Yes\n- Mode?: Safe", try formatAnswersText(alloc, qs, key, &draft));
    const lines = try choiceLines(alloc, qs, key, &draft);
    try std.testing.expectEqualStrings("Yes", lines[0]);
    try std.testing.expectEqualStrings("Safe", lines[1]);
    const secret = try alloc.dupe(Q, qs);
    secret[1].isSecret = true;
    try std.testing.expectEqualStrings("••••", (try choiceLines(alloc, secret, key, &draft))[1]);
    const prior = (try legacyChoices(alloc, ev, try formatAnswersText(alloc, qs, key, &draft))).?;
    try std.testing.expectEqualStrings("Yes", prior[0]);
    try std.testing.expectEqualStrings("Safe", prior[1]);
}

fn parseExpiresUnix(raw: []const u8) ?i64 {
    return (b.app.time.parse(raw, .{ .allow_missing_zone = true }) orelse return null).seconds;
}

pub const ExpiryBadge = struct { label: []const u8, tone: b.w.Tone };

pub fn formatExpiry(a: A, s: *const b.WorkbenchState, expires_at: []const u8, now_unix: i64) !?ExpiryBadge {
    if (expires_at.len == 0 or now_unix <= 0) return null;
    const exp = parseExpiresUnix(expires_at) orelse return null;
    const remain = exp - now_unix;
    if (remain <= 0) return .{ .label = s.tr("Expired", "已过期"), .tone = .danger };
    const tone: b.w.Tone = if (remain <= 30) .warning else .neutral;
    if (remain < 60) {
        const lbl = if (s.language == .en)
            try std.fmt.allocPrint(a, "{d}s left", .{remain})
        else
            try std.fmt.allocPrint(a, "剩余 {d} 秒", .{remain});
        return .{ .label = lbl, .tone = tone };
    }
    const total: u64 = @intCast(remain);
    const hours = total / 3600;
    const mins = (total / 60) % 60;
    const secs = total % 60;
    const lbl = if (hours > 0)
        (if (s.language == .en)
            try std.fmt.allocPrint(a, "{d}h {d:0>2}m {d:0>2}s left", .{ hours, mins, secs })
        else
            try std.fmt.allocPrint(a, "剩余 {d} 小时 {d:0>2} 分 {d:0>2} 秒", .{ hours, mins, secs }))
    else if (s.language == .en)
        try std.fmt.allocPrint(a, "{d}m {d:0>2}s left", .{ mins, secs })
    else
        try std.fmt.allocPrint(a, "剩余 {d} 分 {d:0>2} 秒", .{ mins, secs });
    return .{ .label = lbl, .tone = tone };
}

fn other(label: []const u8) bool {
    return t.oneOf(t.trim(label), &.{ "Other", "Other...", "Other…", "Other (specify)", "其他", "其他…", "其他...", "其他 / 自定义回答" });
}

fn multi(q: Q) bool {
    return q.multi_select or q.multiSelect or q.is_multi_select or q.isMultiSelect;
}
fn customAllowed(q: Q) bool {
    const opts = q.options orelse &.{};
    for (opts) |opt| if (other(opt.label)) return true;
    return opts.len == 0 or (q.allow_custom orelse q.isOther orelse q.is_other orelse false);
}

fn jsonBoolOpt(v: std.json.Value, names: []const []const u8) ?bool {
    const val = t.field(v, names);
    return if (val == .bool) val.bool else null;
}

fn parseQuestionsInner(a: A, raw: []const u8, default_custom: bool) ![]const Q {
    if (!b.contains(raw, "\"questions\"")) return &.{};
    const root = std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{ .duplicate_field_behavior = .use_last }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return &.{},
    };
    const qv = t.field(root, &.{"questions"});
    if (qv != .array or qv.array.items.len == 0) return &.{};
    var out: std.ArrayList(Q) = .empty;
    for (qv.array.items) |item| {
        if (item != .object) continue;
        const header = t.trim(t.string(item, &.{"header"}));
        const qtext = t.trim(t.string(item, &.{ "question", "title", "prompt", "text" }));
        var opts: std.ArrayList(b.p.AskUserOption) = .empty;
        const ov = t.field(item, &.{"options"});
        if (ov == .array) {
            for (ov.array.items) |opt| {
                switch (opt) {
                    .string => {
                        const lbl = t.trim(opt.string);
                        if (lbl.len > 0) try opts.append(a, .{ .label = lbl });
                    },
                    .object => {
                        const lbl = t.trim(t.string(opt, &.{ "label", "title", "value" }));
                        const desc = t.trim(t.string(opt, &.{"description"}));
                        if (lbl.len > 0) try opts.append(a, .{ .label = lbl, .description = desc });
                    },
                    else => {},
                }
            }
        }
        if (qtext.len == 0 and header.len == 0 and opts.items.len == 0) continue;
        const allow_custom = jsonBoolOpt(item, &.{"allow_custom"});
        const is_other_camel = jsonBoolOpt(item, &.{"isOther"});
        const is_other_snake = jsonBoolOpt(item, &.{"is_other"});
        const resolved_other: ?bool = if (allow_custom == null and is_other_camel == null and is_other_snake == null and default_custom) true else is_other_camel;
        try out.append(a, .{
            .id = t.trim(t.string(item, &.{"id"})),
            .header = header,
            .question = qtext,
            .options = if (opts.items.len > 0) opts.items else null,
            .multi_select = jsonBoolOpt(item, &.{"multi_select"}) orelse false,
            .multiSelect = jsonBoolOpt(item, &.{"multiSelect"}) orelse false,
            .is_multi_select = jsonBoolOpt(item, &.{"is_multi_select"}) orelse false,
            .isMultiSelect = jsonBoolOpt(item, &.{"isMultiSelect"}) orelse false,
            .allow_custom = allow_custom,
            .isOther = resolved_other,
            .is_other = is_other_snake,
            .secret = jsonBoolOpt(item, &.{"secret"}) orelse false,
            .isSecret = jsonBoolOpt(item, &.{"isSecret"}) orelse false,
        });
    }
    return out.items;
}

fn questions(a: A, raw: []const u8) ![]const Q {
    return parseQuestionsInner(a, raw, false);
}

pub fn parseAsyncQuestions(a: A, e: b.p.Entry) ![]const Q {
    if (!isAsyncUserInputEvent(e)) return &.{};
    return parseQuestionsInner(a, e.Text, true);
}

/// Older cards wrote only formatAnswersText. Require the entire question and
/// exact option labels in their original order. Never guess from a colon or
/// from a free-form message alone.
fn legacyChoices(a: A, event: b.p.Entry, text: []const u8) !?[]const []const u8 {
    const qs = try parseAsyncQuestions(a, event);
    if (qs.len == 0) return null;
    const lines = try a.alloc([]const u8, qs.len);
    var rest = text;
    for (qs, lines, 0..) |q, *line, i| {
        const label = t.trim(b.fallback(q.question, q.header));
        if (label.len == 0) return null;
        const prefix = if (qs.len == 1) "" else if (i == 0) "- " else "\n- ";
        if (!std.mem.startsWith(u8, rest, prefix)) return null;
        rest = rest[prefix.len..];
        if (!std.mem.startsWith(u8, rest, label)) return null;
        rest = rest[label.len..];
        if (!std.mem.startsWith(u8, rest, ": ")) return null;
        rest = rest[2..];
        var chosen: std.ArrayList([]const u8) = .empty;
        for (q.options orelse &.{}) |option| {
            const value = option.label;
            if (other(value) or !std.mem.startsWith(u8, rest, value)) continue;
            const tail = rest[value.len..];
            const more = multi(q) and std.mem.startsWith(u8, tail, ", ");
            if (tail.len != 0 and !more and !std.mem.startsWith(u8, tail, "\n- ")) continue;
            try chosen.append(a, optionLabel(value).text);
            rest = tail;
            if (!more) break;
            rest = rest[2..];
            if (rest.len == 0 or std.mem.startsWith(u8, rest, "\n- ")) return null;
        }
        if (chosen.items.len == 0) return null;
        line.* = if (q.secret or q.isSecret) "••••" else try std.mem.join(a, " · ", chosen.items);
    }
    return if (rest.len == 0) lines else null;
}

test "legacy cards require exact choices, not pasted questions, unrelated messages or attachments" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const event = b.p.Entry{ .ID = "q", .Seq = 1, .Kind = "event", .Title = "async_user_input", .Text =
        \\{"questions":[{"question":"发布到哪里？","multiSelect":true,"options":["测试（推荐）","生产"]}]}
    };
    const answer = "发布到哪里？: 测试（推荐）, 生产";
    const result = (try legacyChoices(a, event, answer)).?;
    try std.testing.expectEqualStrings("测试 · 生产", result[0]);
    for ([_][]const u8{ "测试", "发布到哪里？: 生产环境", "发布到哪里？: 测试（推荐）, ", "其他问题: 生产" }) |text| {
        try std.testing.expect(try legacyChoices(a, event, text) == null);
    }
    var links: ReplyLinks = .empty;
    const entries = [_]b.p.Entry{
        event,
        .{ .Kind = "steer", .Text = answer, .Attachments = &.{.{ .name = "notes.txt" }} },
        .{ .Kind = "input", .Text = answer },
    };
    try indexReplies(&links, a, a, &entries, null);
    try std.testing.expectEqual(0, links.count());

    const split = [_]b.p.Entry{ event, .{}, .{ .Kind = "input", .Text = answer } };
    try indexReplies(&links, a, a, &split, null);
    try std.testing.expectEqual(2, links.count());
    try indexReplies(&links, a, a, &split, 1);
    try std.testing.expectEqual(0, links.count());
}

pub fn choicesFor(a: A, event: b.p.Entry, reply: b.p.Entry) !?[]const []const u8 {
    if (reply.AskReply) |info| return if (info.Choices.len > 0) info.Choices else null;
    return legacyChoices(a, event, reply.Text);
}

/// Store indices in both directions. Snapshot strings belong to the store and
/// may move even when a streaming update leaves this pair unchanged.
pub const ReplyLinks = std.AutoHashMapUnmanaged(usize, usize);

pub fn indexReplies(links: *ReplyLinks, a: A, tmp: A, entries: []const b.p.Entry, gap: ?usize) !void {
    links.clearRetainingCapacity();
    var by_id: std.StringHashMapUnmanaged(usize) = .empty;
    var by_seq: std.AutoHashMapUnmanaged(i64, usize) = .empty;
    var previous: ?usize = null;
    for (entries, 0..) |e, i| {
        // The intervening page may already contain a reply. Do not consume
        // an input from the live tail on behalf of an older question.
        if (gap == i) {
            previous = null;
            by_id.clearRetainingCapacity();
            by_seq.clearRetainingCapacity();
            continue;
        }
        if (isAsyncUserInputEvent(e)) {
            if (e.ID.len != 0) try by_id.put(tmp, e.ID, i);
            if (e.Seq != 0) try by_seq.put(tmp, e.Seq, i);
            previous = i;
            continue;
        }
        if (!b.same(e.Kind, "steer") and !b.same(e.Kind, "input") and !b.same(e.Kind, "user")) continue;
        const candidate = previous;
        previous = null;
        if ((e.Attachments != null and e.Attachments.?.len > 0) or (e.Skills != null and e.Skills.?.len > 0) or
            (e.Delegations != null and e.Delegations.?.len > 0)) continue;
        const ask = if (e.AskReply) |info| blk: {
            if (info.Choices.len == 0) continue;
            break :blk (if (info.QuestionID.len > 0) by_id.get(info.QuestionID) else by_seq.get(info.QuestionSeq)) orelse continue;
        } else blk: {
            const j = candidate orelse continue;
            if (try legacyChoices(tmp, entries[j], e.Text) == null) continue;
            break :blk j;
        };
        if (links.contains(ask)) continue;
        try links.put(a, ask, i);
        try links.put(a, i, ask);
    }
}

pub fn asyncItemId(a: A, raw: []const u8) ![]const u8 {
    if (!b.contains(raw, "\"itemId\"")) return "";
    const root = std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{ .duplicate_field_behavior = .use_last }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return "",
    };
    return t.trim(t.string(root, &.{"itemId"}));
}

pub fn firstQuestionPreview(a: A, raw: []const u8) ![]const u8 {
    const qs = try parseQuestionsInner(a, raw, false);
    for (qs) |q| {
        const txt = t.trim(b.fallback(q.question, q.header));
        if (txt.len > 0) return txt;
    }
    return "";
}

pub fn formatAnswersText(a: A, qs: []const Q, key: u64, draft: *const Draft) ![]const u8 {
    const Row = struct { label: []const u8, value: []const u8 };
    var rows: std.ArrayList(Row) = .empty;
    for (qs, 0..) |q, i| {
        const qid = try questionId(a, q, i);
        const qkey = b.keyId(key, qid);
        const answer = draft.answers.getPtr(qkey) orelse continue;
        var values: std.ArrayList([]const u8) = .empty;
        for (q.options orelse &.{}) |opt| {
            if (!other(opt.label) and answer.selected.contains(b.keyId(qkey, opt.label))) try values.append(a, opt.label);
        }
        if (answer.text().len > 0) try values.append(a, answer.text());
        if (values.items.len == 0) continue;
        try rows.append(a, .{
            .label = t.trim(b.fallback(q.question, b.fallback(q.header, qid))),
            .value = try std.mem.join(a, ", ", values.items),
        });
    }
    if (rows.items.len == 0) return "";
    if (rows.items.len == 1) {
        const row = rows.items[0];
        return if (row.label.len > 0) try std.fmt.allocPrint(a, "{s}: {s}", .{ row.label, row.value }) else row.value;
    }
    var lines: std.ArrayList([]const u8) = .empty;
    for (rows.items) |row| {
        if (row.label.len > 0) {
            try lines.append(a, try std.fmt.allocPrint(a, "- {s}: {s}", .{ row.label, row.value }));
        } else {
            try lines.append(a, try std.fmt.allocPrint(a, "- {s}", .{row.value}));
        }
    }
    return try std.mem.join(a, "\n", lines.items);
}

fn questionId(a: A, q: Q, i: usize) ![]const u8 {
    return if (q.id.len > 0) q.id else try std.fmt.allocPrint(a, "q-{d}", .{i});
}

fn answered(draft: *const Draft, key: u64, q: Q) bool {
    const answer = draft.answers.getPtr(key) orelse return false;
    if (answer.text().len > 0) return true;
    for (q.options orelse &.{}) |opt| if (!other(opt.label) and answer.selected.contains(b.keyId(key, opt.label))) return true;
    return false;
}

fn submit(f: *b.Frame, a: b.p.Approval, key: u64, draft: *const Draft, qs: []const Q) !void {
    const alloc = f.c.temp();
    var answers: b.p.Map([]const []const u8) = .{};
    for (qs, 0..) |q, i| {
        const qid = try questionId(alloc, q, i);
        const qkey = b.keyId(key, qid);
        const answer = draft.answers.getPtr(qkey) orelse continue;
        var values: std.ArrayList([]const u8) = .empty;
        for (q.options orelse &.{}) |opt| {
            if (!other(opt.label) and answer.selected.contains(b.keyId(qkey, opt.label))) try values.append(alloc, opt.label);
        }
        if (answer.text().len > 0) try values.append(alloc, answer.text());
        if (values.items.len == 0) continue;
        try answers.map.put(alloc, qid, values.items);
    }
    const json = try std.json.Stringify.valueAlloc(alloc, answers, .{});
    try f.emit(.{ .answer_ask_user = .{ .ID = a.ID, .Digest = a.Digest, .Decision = try std.mem.concat(alloc, u8, &.{ "answer:", json }) } });
}

fn wrapped(c: *b.C, text: []const u8, width: f32, px: f32, weight: b.w.FontWeight, mono: bool) !b.ui.text.Layout {
    return c.text.layoutLines(c.temp(), text, .{ .px = px * c.scale, .weight = weight, .mono = mono }, @max(1, width * c.scale), .word, false);
}

fn decision(f: *b.Frame, a: b.p.Approval, value: []const u8) !void {
    try f.emit(.{ .decide_approval = .{ .ID = a.ID, .Digest = a.Digest, .Decision = value } });
}

fn extractPermissionScopes(alloc: A, args: std.json.Value) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    const perms = t.field(args, &.{ "permissions", "scopes", "grants", "requested" });
    switch (perms) {
        .array => for (perms.array.items) |item| {
            if (item == .string and item.string.len > 0) try out.append(alloc, item.string) else if (item == .object) {
                const name = b.fallback(t.string(item, &.{ "scope", "permission", "type", "name", "tool" }), t.string(item, &.{ "path", "target" }));
                if (name.len > 0) try out.append(alloc, name);
            }
        },
        .object => {
            var it = perms.object.iterator();
            while (it.next()) |kv| {
                if (kv.key_ptr.len > 0) try out.append(alloc, kv.key_ptr.*);
            }
        },
        .string => if (perms.string.len > 0) try out.append(alloc, perms.string),
        else => {},
    }
    return out.items;
}

fn firstLineCompact(raw: []const u8) []const u8 {
    const trimmed = t.trim(raw);
    if (std.mem.indexOfAny(u8, trimmed, "\r\n")) |nl| return t.trim(trimmed[0..nl]);
    return trimmed;
}

fn choiceLines(a: A, qs: []const Q, key: u64, draft: *const Draft) ![]const []const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    for (qs, 0..) |q, i| {
        const qid = try questionId(a, q, i);
        const qkey = b.keyId(key, qid);
        const answer = draft.answers.getPtr(qkey) orelse continue;
        if (q.secret or q.isSecret) {
            try lines.append(a, "••••");
            continue;
        }
        var picks: std.ArrayList([]const u8) = .empty;
        for (q.options orelse &.{}) |opt| {
            if (!other(opt.label) and answer.selected.contains(b.keyId(qkey, opt.label))) {
                const clean = optionLabel(opt.label).text;
                if (clean.len > 0) try picks.append(a, clean);
            }
        }
        if (answer.text().len > 0) try picks.append(a, answer.text());
        if (picks.items.len > 0) try lines.append(a, try std.mem.join(a, " · ", picks.items));
    }
    return lines.items;
}

fn choicePulse(c: *b.C, key: u64, selected: bool) !f32 {
    const m = try c.memory(b.keyId(key, "sel.pulse"));
    if (m.index == 0) {
        m.index = 1;
        m.flag = selected;
        m.tween = .init(0, 0, 0, .easeOut);
        m.stamp = @floatFromInt(c.serial);
        return 0;
    }
    const became_selected = selected and !m.flag;
    m.flag = selected;
    if (became_selected and !c.scheduler.reduce_motion and !c.instant_transition and !c.paused()) {
        m.tween = .init(1, 0, 0.26, .easeOut);
        m.stamp = @floatFromInt(c.serial);
        c.animate();
        return 1;
    }
    if (m.tween) |*tw| {
        if (c.instant_transition or c.scheduler.reduce_motion) {
            tw.snap();
        } else if (!c.paused() and m.stamp != @as(f64, @floatFromInt(c.serial))) {
            _ = tw.step(c.dt);
        }
        m.stamp = @floatFromInt(c.serial);
        if (tw.active) c.animate();
        return @floatCast(tw.value);
    }
    return 0;
}

/// Apply the GPU entrance pose + opacity to a freshly painted dock card.
pub fn applyCardEntrance(c: *b.C, card: b.R, enter_p: f32, first_item: usize, first_clip: usize) void {
    if (enter_p >= 0.999) return;
    if (c.scheduler.reduce_motion) {
        c.scene.applyPoseAndOpacity(first_item, first_clip, 0, 0, 1, 1, 0, 0, std.math.clamp(enter_p, 0, 1));
        return;
    }
    const ty = (1.0 - enter_p) * 18.0 * c.scale;
    const sc = 0.96 + 0.04 * enter_p;
    const op = std.math.clamp(enter_p * 1.28, 0.0, 1.0);
    c.scene.applyPoseAndOpacity(
        first_item,
        first_clip,
        0,
        ty,
        sc,
        sc,
        (card.x + card.w * 0.5) * c.scale,
        card.bottom() * c.scale,
        op,
    );
}

/// Paint a non-interactive Liquid Glass confirmation morph + smooth exit card.
pub fn paintExitingCard(f: *b.Frame, r: b.R, card: *const ExitingCard) !void {
    const c = f.c;
    const p = c.palette;
    const theme = b.ui.theme;
    const paint_h = card.paintHeight();
    const res_h = card.reservedHeight();
    if (paint_h <= 0.5 or res_h <= 0.5 or r.w <= 1) return;

    const card_y = r.y + res_h - paint_h;
    const card_r = rect(r.x, card_y, r.w, paint_h);
    const first_item = c.scene.items.items.len;
    const first_clip = c.scene.clips.items.len;

    const tone: b.w.Color = switch (card.outcome) {
        .submitted, .approved, .session_approved => p.success,
        .declined => p.danger,
        .skipped => p.text_muted,
    };
    const icon_id: b.w.IconId = switch (card.outcome) {
        .submitted, .approved => .check,
        .session_approved => .shield_check,
        .declined => .x,
        .skipped => .chevron_right,
    };
    const border_col: b.w.Color = switch (card.outcome) {
        .submitted, .approved, .session_approved => theme.withAlpha(p.success, 0.52),
        .declined => theme.withAlpha(p.danger, 0.48),
        .skipped => b.ui.glass.floatingDockGlassBorder(p),
    };
    const badge_bg: b.w.Color = switch (card.outcome) {
        .submitted, .approved, .session_approved => theme.withAlpha(p.success, 0.16),
        .declined => theme.withAlpha(p.danger, 0.15),
        .skipped => b.ui.glass.glassControlBg(p, false),
    };

    try approvalGlass(c, card_r, 14, border_col);

    const morph_t: f32 = if (card.reduce_motion)
        1.0
    else
        @floatCast(b.core.motion.Easing.sample(.disclosureOpen, std.math.clamp(card.elapsed / ExitingCard.morph_dur, 0, 1)));
    const flash = if (card.reduce_motion) @as(f32, 0) else (1.0 - morph_t) * 0.14;
    if (flash > 0.004) {
        try c.box(card_r.inset(.all(1)), 13, theme.withAlpha(tone, flash));
    }

    const row_cy = card_r.y + card_r.h * 0.5;
    const badge_r = rect(card_r.x + 14, row_cy - 13, 26, 26);
    const icon_first = c.scene.items.items.len;
    const icon_clip = c.scene.clips.items.len;
    try c.box(badge_r, 13, badge_bg);
    try c.icon(icon_id, badge_r.inset(.all(6)), tone);
    if (!card.reduce_motion) {
        const pop: f32 = @floatCast(b.core.motion.Easing.sample(.easeOutBack, std.math.clamp(card.elapsed / 0.22, 0, 1)));
        const icon_sc = std.math.clamp(0.58 + 0.42 * pop, 0.58, 1.14);
        const icon_op = std.math.clamp(card.elapsed / 0.10, 0.0, 1.0);
        c.scene.applyPoseAndOpacity(
            icon_first,
            icon_clip,
            0,
            0,
            icon_sc,
            icon_sc,
            (badge_r.x + badge_r.w * 0.5) * c.scale,
            (badge_r.y + badge_r.h * 0.5) * c.scale,
            @floatCast(icon_op),
        );
    }

    const text_x = badge_r.right() + 10;
    const avail_w = @max(0, card_r.right() - 14 - text_x);
    if (avail_w > 12) {
        const heading = if (card.title().len > 0) card.title() else switch (card.outcome) {
            .submitted => f.s.tr("Answer submitted", "已提交回答"),
            .approved => f.s.tr("Approved", "已允许执行"),
            .session_approved => f.s.tr("Allowed for session", "本会话已允许"),
            .declined => f.s.tr("Declined", "已拒绝"),
            .skipped => f.s.tr("Skipped", "已跳过"),
        };
        const detail_s = card.detail();
        const text_first = c.scene.items.items.len;
        const text_clip = c.scene.clips.items.len;
        if (detail_s.len > 0) {
            const head_w = @min(avail_w * 0.52, try b.textWidth(c, heading, 13, b.weight(620)) + 2);
            try c.labelWeight(rect(text_x, row_cy - 10, head_w, 20), heading, 13, b.weight(620), p.text, false);
            const sep_x = text_x + head_w + 8;
            if (card_r.right() - 14 - sep_x > 24) {
                try c.box(rect(sep_x, row_cy - 1.5, 3, 3), 1.5, p.text_subtle);
                const det_x = sep_x + 11;
                try c.labelWeight(rect(det_x, row_cy - 10, @max(0, card_r.right() - 14 - det_x), 20), detail_s, 12.5, .regular, p.text_muted, false);
            }
        } else {
            try c.labelWeight(rect(text_x, row_cy - 10, avail_w, 20), heading, 13, b.weight(620), p.text, false);
        }
        if (!card.reduce_motion and morph_t < 0.995) {
            c.scene.applyPoseAndOpacity(text_first, text_clip, (1.0 - morph_t) * 6.0 * c.scale, 0, 1, 1, 0, 0, std.math.clamp(0.25 + 0.75 * morph_t, 0, 1));
        }
    }

    if (card.reduce_motion) {
        const rm_t: f32 = @floatCast(b.core.motion.Easing.sample(.easeOut, std.math.clamp(card.elapsed / ExitingCard.rm_dur, 0, 1)));
        c.scene.applyPoseAndOpacity(first_item, first_clip, 0, 0, 1, 1, 0, 0, 1.0 - rm_t);
        return;
    }

    const exit_start = ExitingCard.morph_dur + ExitingCard.hold_dur;
    if (card.elapsed > exit_start) {
        const et: f32 = @floatCast(b.core.motion.Easing.sample(.exitEase, std.math.clamp((card.elapsed - exit_start) / ExitingCard.exit_dur, 0, 1)));
        const rem = 1.0 - et;
        c.scene.applyPoseAndOpacity(
            first_item,
            first_clip,
            0,
            et * 14.0 * c.scale,
            1.0 - 0.035 * et,
            1.0 - 0.035 * et,
            (card_r.x + card_r.w * 0.5) * c.scale,
            card_r.bottom() * c.scale,
            rem,
        );
    }
}

fn localizeForegroundSummary(a: A, lang: b.app.i18n.Language, summary: []const u8) ![]const u8 {
    const raw = t.trim(summary);
    if (raw.len == 0) return "";
    const sep = std.mem.indexOf(u8, raw, "·");
    const head = t.trim(if (sep) |i| raw[0..i] else raw);
    if (t.computerToolMeta(head)) |meta| {
        const name = if (lang == .en) meta.verb_en else meta.verb_zh;
        if (sep) |i| {
            const tail = t.trim(raw[i + "·".len ..]);
            if (tail.len > 0) return std.fmt.allocPrint(a, "{s}  ·  {s}", .{ name, tail });
        }
        return name;
    }
    return raw;
}

fn approvalMethodLabel(lang: b.app.i18n.Language, method: []const u8) []const u8 {
    if (method.len == 0) return "";
    if (b.same(method, "computer.foreground")) return if (lang == .en) "Desktop control" else "桌面控制";
    if (b.same(method, "bot.edit_file")) return if (lang == .en) "File change" else "文件修改";
    const leaf = b.p.agent_events.leaf(method);
    if (t.computerToolMeta(leaf)) |m| return if (lang == .en) m.verb_en else m.verb_zh;
    if (t.browserToolMeta(leaf)) |m| return if (lang == .en) m.verb_en else m.verb_zh;
    if (t.kephalToolMeta(leaf)) |m| return if (lang == .en) m.verb_en else m.verb_zh;
    if (t.builtinToolMeta(leaf)) |m| return if (lang == .en) m.verb_en else m.verb_zh;
    if (t.oneOf(leaf, &.{ "shell", "bash", "run_command", "commandExecution", "exec_command" })) return if (lang == .en) "Run command" else "执行命令";
    if (t.oneOf(leaf, &.{ "edit", "edit_file", "write_file", "apply_patch", "fileChange" })) return if (lang == .en) "Edit file" else "编辑文件";
    if (t.oneOf(leaf, &.{ "read", "read_file" })) return if (lang == .en) "Read file" else "读取文件";
    return method;
}

fn toolApprovalContent(f: *b.Frame, a: b.p.Approval, doc: t.Payload) ![]const u8 {
    if (b.same(a.Method, "computer.foreground")) {
        const localized = try localizeForegroundSummary(f.c.temp(), f.s.language, a.Summary);
        return std.fmt.allocPrint(f.c.temp(), "{s}\n{s}", .{
            localized,
            if (std.mem.startsWith(u8, a.Summary, "bring_to_front"))
                f.s.tr("This window will stay in front and receive your keyboard input.", "目标窗口会保留在前台，并接收你的键盘输入。")
            else if (b.same(a.Summary, "replay_trajectory"))
                f.s.tr("Replaying the entire recording may take over your keyboard and pointer.", "将回放整段操作记录，可能占用你的键盘和鼠标。")
            else
                f.s.tr("This action may switch windows or move your pointer.", "本次操作可能切换窗口或移动你的鼠标。"),
        });
    }
    return b.fallback(
        t.string(doc.args, &.{ "command", "cmd", "commandLine", "reason", "description", "summary", "path" }),
        b.fallback(doc.trailing, b.fallback(a.Summary, a.Method)),
    );
}

pub fn paintThinScrollbar(c: *b.C, area: b.R, scroll: f32, content_h: f32) !void {
    if (content_h <= area.h + 0.5 or area.h < 24) return;
    const track_h = @max(1, area.h - 10);
    const thumb_h = std.math.clamp(track_h * (area.h / content_h), 20, track_h);
    const max_scroll = @max(1, content_h - area.h);
    const frac = std.math.clamp(scroll / max_scroll, 0, 1);
    const thumb_y = area.y + 5 + (track_h - thumb_h) * frac;
    const ink = b.ui.theme.withAlpha(c.palette.text_subtle, if (c.palette.dark) 0.42 else 0.34);
    try c.box(rect(area.right() - 5.5, thumb_y, 3.5, thumb_h), 1.75, ink);
}

const tool_footer_h: f32 = 60; // 10 gap + 1 divider + 7 gap + 30 button + 12 bottom pad
const tool_header_h: f32 = 46; // 12 top pad + 24 icon row + 10 gap
const tool_max_cmd_h: f32 = 180;

fn toolApproval(f: *b.Frame, state: *AskState, r: b.R, a: b.p.Approval, id: u64, key: u64) !f32 {
    const c = f.c;
    const p = c.palette;
    const theme = b.ui.theme;
    const is_perm = isPermissionApproval(a.Method);
    const foreground = b.same(a.Method, "computer.foreground");
    const doc = try t.payload(c.temp(), a.Summary);
    const content = try toolApprovalContent(f, a, doc);
    const scopes = if (is_perm) try extractPermissionScopes(c.temp(), doc.args) else &.{};
    const edit_files = try diffs.stepFiles(c.temp(), .{ .Kind = "tool", .Title = a.Method, .Text = a.Summary }, t.string(doc.args, &.{ "file_path", "path" }));
    const expiry = try formatExpiry(c.temp(), f.s, a.ExpiresAt, f.s.now_unix);

    const x = r.x + 14;
    const width = @max(1, r.w - 28);
    var lines = try wrapped(c, content, @max(1, width - 22), 12, .regular, !is_perm);
    defer lines.deinit();

    const scope_h: f32 = if (scopes.len > 0) 28 else 0;
    const box_y = r.y + tool_header_h + scope_h;
    const natural_box_h = if (edit_files.len == 0) lines.metrics.height / c.scale + 20 else 0;
    const max_cmd_h: f32 = if (r.h > 0)
        @min(tool_max_cmd_h, @max(@as(f32, 48), r.h - tool_header_h - scope_h - tool_footer_h))
    else
        tool_max_cmd_h;
    const box_h = @min(natural_box_h, max_cmd_h);
    var body_bottom = box_y + box_h;

    if (edit_files.len > 0) {
        const first = edit_files[0];
        const diff_h = try diffs.measureInlineDiffForPath(c.temp(), first.diff, 12);
        body_bottom = box_y + 22 + diff_h;
    }

    const total_h = body_bottom - r.y + tool_footer_h;
    const card = rect(r.x, r.y, r.w, total_h);
    try approvalGlass(c, card, 14, theme.withAlpha(p.warning, if (is_perm) 0.42 else 0.46));

    // Header: 24x24 circular warning icon badge matching ExitingCard + title + expiry/method badges
    const badge_r = rect(x, r.y + 12, 24, 24);
    try c.box(badge_r, 12, theme.withAlpha(p.warning, if (p.dark) 0.18 else 0.14));
    try c.icon(if (is_perm) .key_round else .shield_alert, badge_r.inset(.all(5)), p.warning);

    var badge_edge = x + width;
    const bot_edit = b.same(a.Method, "bot.edit_file");
    if (a.Method.len > 0 and !bot_edit) {
        const method_lbl = approvalMethodLabel(f.s.language, a.Method);
        const badge_w = @min(width * 0.36, try b.textWidth(c, method_lbl, 10.5, .medium) + 16);
        try b.w.badge(c, rect(badge_edge - badge_w, r.y + 14, badge_w, 20), method_lbl, if (is_perm) .accent else .warning);
        badge_edge -= badge_w + 6;
    }
    if (expiry) |exp| {
        const ew = @min(width * 0.28, try b.textWidth(c, exp.label, 10.5, .medium) + 14);
        if (badge_edge - ew > x + 120) {
            try b.w.badge(c, rect(badge_edge - ew, r.y + 14, ew, 20), exp.label, exp.tone);
            badge_edge -= ew + 6;
        }
    }

    const heading = if (foreground) f.s.tr("Allow foreground control?", "允许前台操作？") else if (bot_edit) f.s.tr("Review file change", "确认文件修改") else if (is_perm) f.s.tr("Permission request", "权限请求") else f.s.tr("Approval required", "请求批准执行");
    try c.labelWeight(rect(badge_r.right() + 9, r.y + 12, @max(0, badge_edge - badge_r.right() - 13), 24), heading, 13.5, b.weight(620), p.text, false);

    // Permission scope pills
    if (scopes.len > 0) {
        var sx = x;
        for (scopes) |sc| {
            const sw = @min(x + width - sx, 16 + try b.textWidth(c, sc, 11, .medium));
            if (sw < 24) break;
            try b.w.badge(c, rect(sx, r.y + tool_header_h, sw, 20), sc, .info);
            sx += sw + 6;
        }
    }

    // Body: either colored inline diff preview or concentric bordered (and scrollable if tall) command/description box
    if (edit_files.len > 0) {
        const first = edit_files[0];
        try c.labelStyled(rect(x + 2, box_y, width - 4, 18), b.fallback(first.path, f.s.tr("File edit", "文件修改")), .{ .px = 11.5, .mono = true, .color = p.text_muted });
        _ = try diffs.paintInlineDiffForPath(f, b.keyId(key, "diff"), rect(x, box_y + 22, width, 0), first.path, first.diff, 12);
    } else {
        const box = rect(x, box_y, width, box_h);
        try c.border(box, 10, p.code_bg, p.code_border, 1);
        const cmd_max_scroll = @max(@as(f32, 0), natural_box_h - box_h);
        var cmd_scroll: f32 = 0;
        if (cmd_max_scroll > 0.5) {
            const scroll_id = b.keyId(key, "cmd.scroll");
            const mem = try c.memory(scroll_id);
            const old_wheel = c.layer.wheel;
            c.layer.wheel = scroll_id;
            defer c.layer.wheel = old_wheel;
            try c.region(scroll_id, box, false, .default);
            const sres = try c.smoothScroll(scroll_id, &mem.scroll_x, cmd_max_scroll, .{ .hit_rect = box, .keyboard_page = box.h, .keyboard_line = 28 });
            cmd_scroll = sres.snapped;
        }
        const inner_box = box.inset(.all(1));
        try c.scene.pushClip(c.pixels(inner_box), 9 * c.scale);
        try lines.emitGlyphs(c.scene, (box.x + 11) * c.scale, (box.y + 10 - cmd_scroll) * c.scale, p.text);
        try c.scene.popClip();
        if (cmd_max_scroll > 0.5) try paintThinScrollbar(c, inner_box, cmd_scroll, natural_box_h);
    }

    // Footer separator + full-capsule action buttons (h=30, R=15)
    try c.box(rect(x, body_bottom + 10, width, 1), 0, theme.withAlpha(p.border_subtle, 0.72));
    const btn_h: f32 = 30;
    const btn_y = body_bottom + 18;
    const summary_detail = firstLineCompact(content);
    var bx = x;
    const allow_lbl = if (is_perm) f.s.tr("Allow for turn", "本轮允许") else f.s.tr("Allow once", "允许一次");
    const approve_w = @min(width * 0.44, if (bot_edit) 48 + try b.textWidth(c, allow_lbl, 12.5, .semibold) else 38 + try b.textWidth(c, allow_lbl, 12.5, b.weight(600)));
    if ((try b.w.button(c, b.keyId(key, "submit"), rect(bx, btn_y, approve_w, btn_h), .{ .label = allow_lbl, .leading = .check, .variant = .primary })).clicked) {
        try decision(f, a, "accept");
        try state.markDecided(id, key, c.now);
        try state.beginExit(c, id, .approved, total_h, if (is_perm) f.s.tr("Allowed for turn", "本轮已允许") else f.s.tr("Approved", "已允许执行"), summary_detail);
    }
    bx += approve_w + 8;

    const decline_lbl = f.s.tr("Decline", "拒绝");
    const decline_w = @min(width * 0.32, 38 + try b.textWidth(c, decline_lbl, 12, b.weight(580)));
    const decline_r = rect(x + width - decline_w, btn_y, decline_w, btn_h);

    const session_lbl = f.s.tr("Allow for session", "本会话允许");
    const session_w = @min(@max(0, decline_r.x - bx - 8), 38 + try b.textWidth(c, session_lbl, 12, b.weight(560)));
    if (!bot_edit and !foreground and session_w >= 84) {
        if ((try b.w.button(c, b.keyId(key, "session"), rect(bx, btn_y, session_w, btn_h), .{ .label = session_lbl, .leading = .shield_check, .variant = .secondary })).clicked) {
            try decision(f, a, "acceptForSession");
            try state.markDecided(id, key, c.now);
            try state.beginExit(c, id, .session_approved, total_h, f.s.tr("Allowed for session", "本会话已允许"), summary_detail);
        }
    }
    // Right-aligned soft-danger full-capsule Decline button with unified ButtonPress optics
    const dec_key = b.keyId(key, "decline");
    const dec_hit = try c.control(dec_key, decline_r, true);
    {
        const dec_press = try b.w.ButtonPress.begin(c, dec_key, dec_hit);
        defer dec_press.apply(c, decline_r);
        dec_press.trackPointer(c, decline_r);
        const dec_rad = b.w.ControlMetrics.radius(decline_r.h);
        const dec_hov = dec_press.hover;
        const dec_prs = std.math.clamp(dec_press.amount, 0, 1);
        const dec_bg_a = (if (p.dark) @as(f32, 0.14) else 0.10) + 0.06 * dec_hov + 0.09 * dec_prs;
        const dec_rim_a = (if (p.dark) @as(f32, 0.36) else 0.32) + 0.16 * @max(dec_hov, dec_prs);
        const dec_bg = theme.withAlpha(p.danger, dec_bg_a);
        const dec_rim = if (dec_hit.focused and c.focus_visible) p.focus else theme.withAlpha(p.danger, dec_rim_a);
        try c.border(decline_r, dec_rad, dec_bg, dec_rim, 1);
        try b.ui.glass.paintLiquidGlassBevel(c, decline_r, dec_rad, false);
        try b.ui.glass.paintPressLight(c, decline_r, dec_rad, dec_press.light);
        const icon_s: f32 = 13;
        const gap: f32 = 5;
        const tw = @min(@max(0, decline_r.w - 20 - icon_s - gap), try b.textWidth(c, decline_lbl, 12, b.weight(580)));
        const start_x = decline_r.x + @max(10, (decline_r.w - (icon_s + gap + tw)) * 0.5);
        try c.icon(.x, rect(start_x, decline_r.y + (btn_h - icon_s) * 0.5, icon_s, icon_s), p.danger);
        try c.labelWeight(rect(start_x + icon_s + gap, decline_r.y, tw + 2, btn_h), decline_lbl, 12, b.weight(580), p.danger, false);
    }
    if (dec_hit.clicked) {
        try decision(f, a, "decline");
        try state.markDecided(id, key, c.now);
        try state.beginExit(c, id, .declined, total_h, f.s.tr("Declined", "已拒绝"), summary_detail);
    }
    return total_h;
}

const ChoiceLayout = struct {
    badge_label: []const u8,
    badge_w: f32,
    title_w: f32,
    desc_w: f32,
};

fn choiceLayout(f: *b.Frame, width: f32, recommended: bool) !ChoiceLayout {
    const c = f.c;
    const badge_label = f.s.tr("Recommended", "推荐");
    const raw_badge_w = if (recommended) 16 + try b.textWidth(c, badge_label, 10.5, .medium) else 0;
    const badge_w = if (recommended and width >= 150) @min(raw_badge_w, width * 0.36) else 0;
    const right_pad: f32 = if (badge_w > 0) badge_w + 18 else 12;
    return .{
        .badge_label = badge_label,
        .badge_w = badge_w,
        .title_w = @max(48, width - 36 - right_pad),
        .desc_w = @max(48, width - 36 - 12),
    };
}

fn choiceHeight(f: *b.Frame, width: f32, label: []const u8, description: []const u8, recommended: bool) !f32 {
    const c = f.c;
    const m = try choiceLayout(f, width, recommended);
    var title = try wrapped(c, label, m.title_w, 13, .medium, false);
    defer title.deinit();
    var desc = try wrapped(c, description, m.desc_w, 12, .regular, false);
    defer desc.deinit();
    const th = title.metrics.height / c.scale;
    const dh = if (description.len > 0) desc.metrics.height / c.scale + 3 else 0;
    return @max(38, th + dh + 16);
}

fn choice(f: *b.Frame, r: b.R, key: u64, label: []const u8, description: []const u8, recommended: bool, is_multi: bool, selected: bool) !struct { height: f32, clicked: bool } {
    const c = f.c;
    const theme = b.ui.theme;
    const m = try choiceLayout(f, r.w, recommended);
    var title = try wrapped(c, label, m.title_w, 13, .medium, false);
    defer title.deinit();
    var desc = try wrapped(c, description, m.desc_w, 12, .regular, false);
    defer desc.deinit();
    const th = title.metrics.height / c.scale;
    const first_line_h = @min(th, title.line_height / c.scale);
    const dh = if (description.len > 0) desc.metrics.height / c.scale + 3 else 0;
    const content_h = th + dh;
    const h = @max(38, content_h + 16);
    const top_y = r.y + (h - content_h) * 0.5;
    const row = rect(r.x, r.y, r.w, h);
    const v = try c.control(key, row, true);
    const p = c.palette;

    const sel_p = try c.tweenInteractive(b.keyId(key, "sel"), if (selected) 1.0 else 0.0, 0.17, .disclosureOpen);
    const hov_p = try c.tween(b.keyId(key, "hov"), if (v.hovered and !v.pressed) 1.0 else 0.0, 0.11, .easeOut);
    const prs_p = try c.tweenInteractive(b.keyId(key, "prs"), if (v.pressed) 1.0 else 0.0, 0.09, .easeOut);
    const mark_pop = try c.tweenInteractive(b.keyId(key, "pop"), if (selected) 1.0 else 0.0, 0.22, .easeOutBack);
    const pulse = try choicePulse(c, key, selected);

    const row_first = c.scene.items.items.len;
    const row_clip = c.scene.clips.items.len;

    const base_bg = theme.mix(b.ui.glass.glassControlBg(p, false), b.ui.glass.glassHoverBg(p), hov_p);
    const sel_bg = theme.mix(base_bg, p.accent_surface, sel_p);
    const row_bg = theme.mix(sel_bg, p.surface_pressed, prs_p * 0.65);
    const base_bd = theme.mix(b.ui.glass.glassCardBorder(p), b.ui.glass.glassHoverBorder(p), hov_p);
    const sel_bd = theme.mix(base_bd, theme.withAlpha(p.accent, 0.62), sel_p);
    const row_bd = if (v.focused and c.focus_visible) p.focus else sel_bd;
    try c.border(row, 10, row_bg, row_bd, 1);

    if (sel_p > 0.01 or hov_p > 0.01) {
        const sheen_a = @max(sel_p * (if (p.dark) @as(f32, 0.08) else 0.36), hov_p * (if (p.dark) @as(f32, 0.05) else 0.22));
        try b.ui.glass.paintGlassOpticalSheen(c, row, 10, theme.withAlpha(theme.hex(0xffffff), sheen_a), @splat(0));
    }

    if (pulse > 0.004) {
        try c.box(row.inset(.all(1)), 9, theme.withAlpha(p.accent, 0.14 * pulse));
    }

    const mark = rect(r.x + 12, top_y + (first_line_h - 16) * 0.5, 16, 16);
    const mark_cx = (mark.x + mark.w * 0.5) * c.scale;
    const mark_cy = (mark.y + mark.h * 0.5) * c.scale;
    if (is_multi) {
        if (sel_p < 0.98) {
            try c.border(mark, 5, @splat(0), theme.mix(p.icon_muted, p.accent_fill, sel_p), 1.4);
        }
        if (sel_p > 0.01) {
            const mk_first = c.scene.items.items.len;
            const mk_clip = c.scene.clips.items.len;
            const mq = c.pixels(mark);
            try c.scene.linearOklab(mq, 5 * c.scale, .{ mq[0], mq[1], mq[0] + mq[2], mq[1] + mq[3] }, &.{
                .{ .at = 0, .color = p.send_grad[0] },
                .{ .at = 1, .color = p.send_grad[1] },
            });
            try c.icon(.check, mark.inset(.all(3)), theme.hex(0xffffff));
            const sc: f32 = if (c.scheduler.reduce_motion) 1.0 else std.math.clamp(0.55 + 0.45 * mark_pop, 0.55, 1.14);
            c.scene.applyPoseAndOpacity(mk_first, mk_clip, 0, 0, sc, sc, mark_cx, mark_cy, std.math.clamp(sel_p, 0, 1));
        }
    } else {
        try c.border(mark, 8, @splat(0), theme.mix(p.icon_muted, p.accent_fill, sel_p), 1.4);
        if (sel_p > 0.01) {
            const dot_first = c.scene.items.items.len;
            const dot_clip = c.scene.clips.items.len;
            try c.box(mark.inset(.all(4.25)), 3.75, p.accent_fill);
            const sc: f32 = if (c.scheduler.reduce_motion) 1.0 else std.math.clamp(0.25 + 0.75 * mark_pop, 0.25, 1.16);
            c.scene.applyPoseAndOpacity(dot_first, dot_clip, 0, 0, sc, sc, mark_cx, mark_cy, std.math.clamp(sel_p, 0, 1));
        }
    }
    try title.emitGlyphs(c.scene, (r.x + 36) * c.scale, top_y * c.scale, p.text);
    if (description.len > 0) try desc.emitGlyphs(c.scene, (r.x + 36) * c.scale, (top_y + th + 3) * c.scale, p.text_muted);
    if (m.badge_w > 0) {
        const badge_y = top_y + (first_line_h - 20) * 0.5;
        try b.w.badge(c, rect(r.right() - m.badge_w - 10, badge_y, m.badge_w, 20), m.badge_label, .success);
    }

    if (prs_p > 0.01 and !c.scheduler.reduce_motion) {
        const sc = 1.0 - 0.012 * prs_p;
        c.scene.applyPoseAndOpacity(
            row_first,
            row_clip,
            0,
            0,
            sc,
            sc,
            (row.x + row.w * 0.5) * c.scale,
            (row.y + row.h * 0.5) * c.scale,
            1,
        );
    }
    return .{ .height = h, .clicked = v.clicked };
}

// Match the credential editor used by settings. Secret answers only paint dots.
fn secretInput(c: *b.C, key: u64, r: b.R, editor: *Editor, placeholder: []const u8) !bool {
    try c.region(key, r, true, .text);
    var had_interaction = false;
    var submitted = false;
    for (c.events.items) |event| if (event.target == key) switch (event.input) {
        .down => {
            had_interaction = true;
            editor.moveDocEnd(false);
        },
        .text => |bytes| if (editor.composition() == null) {
            had_interaction = true;
            try editor.insertText(bytes);
        },
        .preedit => |ime| {
            had_interaction = true;
            try editor.imeUpdate(ime.bytes, ime.caret);
        },
        .commit => |bytes| {
            had_interaction = true;
            try editor.imeCommit(bytes);
        },
        .blur, .cancel_ime => editor.imeCancel(),
        .key => |k| {
            had_interaction = true;
            switch (k.code) {
                .enter => if (editor.composition() == null) {
                    submitted = true;
                },
                .a => if (k.mods.primary()) {
                    editor.selectAll();
                },
                .v => if (k.mods.primary()) {
                    const paste: ?[]u8 = if (c.clipboard) |cb| cb.read(cb.context, c.a) catch null else if (c.window) |window| window.clipboardRead(c.a) catch null else null;
                    if (paste) |value| {
                        defer c.a.free(value);
                        try editor.paste(value);
                    }
                },
                .left => editor.moveLeft(k.mods.shift),
                .right => editor.moveRight(k.mods.shift),
                .home => editor.moveDocStart(k.mods.shift),
                .end => editor.moveDocEnd(k.mods.shift),
                .backspace => try editor.backspace(),
                .delete => try editor.deleteForward(),
                .escape => editor.imeCancel(),
                else => {},
            }
        },
        else => {},
    };
    const focused = c.layout.focused == key;
    if (!focused) editor.imeCancel();
    const show_caret = try c.caretBlink(key, focused, editor.caret, had_interaction, editor.composition() != null);
    const rad = b.w.ControlMetrics.radius(r.h);
    try c.border(r, rad, b.ui.glass.glassControlBg(c.palette, c.hovered == key), if (focused) c.palette.accent else b.ui.glass.glassCardBorder(c.palette), 1);
    const inner = r.inset(.symmetric(13, 1));
    if (inner.isEmpty()) return submitted;
    try c.scene.pushClip(c.pixels(inner), 0);
    defer c.scene.popClip() catch unreachable;
    const count = try std.unicode.utf8CountCodepoints(editor.text());
    const before = try std.unicode.utf8CountCodepoints(editor.text()[0..editor.caret]);
    const capacity: usize = @intFromFloat(@max(0, (inner.w - 2) / 9));
    const offset = if (focused) before -| capacity else 0;
    if (count == 0) try c.label(inner, placeholder, 13, c.palette.text_subtle, false);
    for (0..@min(capacity, count - offset)) |i| try c.box(rect(inner.x + 2 + b.num(i) * 9, r.y + r.h / 2 - 2.5, 5, 5), 2.5, c.palette.text);
    if (focused) {
        const caret_h = @min(@max(12, r.h - 12), 18);
        const caret_w = @max(1, @round(1.5 * c.scale)) / c.scale;
        const caret = rect(inner.x + b.num(before - offset) * 9, r.y + (r.h - caret_h) / 2, caret_w, caret_h);
        c.setImeCaret(key, c.pixels(caret), .{ .password = true });
        if (show_caret and (editor.composition() != null or !editor.hasSelection())) {
            try c.box(caret, 0, c.palette.accent);
        }
    }
    return submitted;
}

fn approvalGlass(c: *b.C, r: b.R, radius: f32, border: b.w.Color) !void {
    if (r.isEmpty()) return;
    const p = c.palette;
    const theme = b.ui.theme;
    const white = theme.hex(0xffffff);
    const q = c.pixels(r);
    var shadow = q;
    shadow[1] += 8 * c.scale;
    try c.scene.shadow(shadow, radius * c.scale, b.ui.glass.floatingDockGlassShadow(p), 14 * c.scale, q, false);
    if (p.glass_level <= 0.005) {
        const base = if (p.dark) theme.mix(p.panel_opaque, white, 0.04) else if (p.surface_raised[3] >= 200.0 / 255.0) p.surface_raised else white;
        return c.border(r, radius, theme.withAlpha(base, 1), border, 1);
    }
    // Bottom-docked Liquid Glass optical lens matching the floating composer dock:
    // true edge refraction + translucent frosted veil + sculpted bevel + top catchlight.
    const tint = b.ui.glass.floatingDockGlassTint(p, true);
    const base_a: f32 = if (p.preset == .graphite)
        (if (p.dark) @as(f32, 0.50) else 0.56)
    else if (p.dark)
        0.36
    else
        0.28;
    const fill = theme.withAlpha(tint, theme.glassTint(base_a, p.glass_level));
    var lens = theme.regularGlass(p, @min(q[2], q[3]), c.scale, fill, 0.60, @splat(0));
    lens.blur = theme.glassBlur(6.5, p.glass_level) * c.scale;
    b.ui.glass.shapeLens(&lens, radius, c.scale, 1.72);
    try c.scene.backdropGlassLens(q, radius * c.scale, lens);
    try b.ui.glass.paintFrostedLiquidRimWithBorder(c, r, radius, true, border);
    try b.ui.glass.paintFloatingDockTopCatchlight(c, r, radius, 1.0);
}

// Measure and paint with the same padding, icon advance and text style.
// Leave two DIP for the label's pixel rounding at fractional display scales.
const AskActionMetrics = struct {
    const icon_size: f32 = 13;
    const gap: f32 = 5.5;
    const pad: f32 = 13;
    const label_slack: f32 = 2;

    font_px: f32,
    weight: b.w.FontWeight,

    fn style(primary: bool) AskActionMetrics {
        return if (primary)
            .{ .font_px = 12.5, .weight = b.weight(600) }
        else
            .{ .font_px = 12, .weight = b.weight(560) };
    }

    fn width(c: *b.C, label: []const u8, primary: bool, with_icon: bool) !f32 {
        const metrics = style(primary);
        const text = try b.textWidth(c, label, metrics.font_px, metrics.weight);
        return @ceil(2 * pad + text + label_slack + (if (with_icon) icon_size + gap else 0));
    }
};

fn askAction(c: *b.C, key: u64, r: b.R, label: []const u8, icon: ?b.w.IconId, primary: bool, enabled: bool) !bool {
    const hit = try c.control(key, r, enabled);
    const p = c.palette;
    const theme = b.ui.theme;
    const rad = b.w.ControlMetrics.radius(r.h);
    const en_p = try c.tweenInteractive(b.keyId(key, "en"), if (enabled) 1.0 else 0.0, 0.16, .disclosureOpen);

    const press = try b.w.ButtonPress.begin(c, key, hit);
    defer press.apply(c, r);
    if (enabled) press.trackPointer(c, r);

    const lean = press.lean(c, r);
    const pressure = std.math.clamp(press.amount, 0, 1);
    if (primary) {
        try b.ui.glass.paintLiquidButtonEx(
            c,
            r,
            rad,
            if (en_p > 0.5) .accent else .subtle,
            enabled and hit.hovered,
            enabled and hit.pressed,
            hit.focused,
            !enabled,
            press.hover,
            lean,
            pressure,
            press.light,
        );
    } else {
        try b.ui.glass.paintLiquidButtonEx(
            c,
            r,
            rad,
            .glass,
            enabled and hit.hovered,
            enabled and hit.pressed,
            hit.focused,
            !enabled,
            press.hover,
            lean,
            pressure,
            press.light,
        );
    }

    const ink = if (primary)
        theme.mix(theme.withAlpha(p.text_subtle, 0.72), theme.hex(0xffffff), en_p)
    else
        theme.mix(theme.withAlpha(p.text_subtle, 0.65), p.text, en_p);
    const icon_s = AskActionMetrics.icon_size;
    const gap = AskActionMetrics.gap;
    const inner = r.inset(.symmetric(@min(AskActionMetrics.pad, r.w * 0.25), 0));
    const metrics = AskActionMetrics.style(primary);
    const font_px = metrics.font_px;
    const weight = metrics.weight;
    if (icon) |glyph| {
        const leading = glyph == .chevron_left or glyph == .check;
        const avail_w = @max(0, inner.w - icon_s - gap);
        const tw = @min(avail_w, try b.textWidth(c, label, font_px, weight));
        const content_w = icon_s + gap + tw;
        const start_x = inner.x + @max(0, (inner.w - content_w) * 0.5);
        if (leading) {
            try c.icon(glyph, rect(start_x, r.y + (r.h - icon_s) * 0.5, icon_s, icon_s), ink);
            try c.labelWeight(rect(start_x + icon_s + gap, inner.y, @min(avail_w, @ceil(tw) + AskActionMetrics.label_slack), inner.h), label, font_px, weight, ink, false);
        } else {
            try c.labelWeight(rect(start_x, inner.y, @min(avail_w, @ceil(tw) + AskActionMetrics.label_slack), inner.h), label, font_px, weight, ink, false);
            try c.icon(glyph, rect(start_x + tw + gap, r.y + (r.h - icon_s) * 0.5, icon_s, icon_s), ink);
        }
    } else {
        try c.labelWeight(inner, label, font_px, weight, ink, true);
    }
    return hit.clicked;
}

pub const AsyncPaintResult = struct {
    height: f32,
    dismissed: bool,
};

const CardMode = union(enum) {
    approval: b.p.Approval,
    async_event: b.p.Entry,
};

fn hasVisibleOptions(q: Q) bool {
    for (q.options orelse &.{}) |opt| {
        if (!other(opt.label)) return true;
    }
    return false;
}

fn measureToolApproval(f: *b.Frame, width: f32, max_h: f32, a: b.p.Approval) !f32 {
    const c = f.c;
    const is_perm = isPermissionApproval(a.Method);
    const doc = try t.payload(c.temp(), a.Summary);
    const content = try toolApprovalContent(f, a, doc);
    const scopes = if (is_perm) try extractPermissionScopes(c.temp(), doc.args) else &.{};
    const edit_files = try diffs.stepFiles(c.temp(), .{ .Kind = "tool", .Title = a.Method, .Text = a.Summary }, t.string(doc.args, &.{ "file_path", "path" }));
    const inner_w = @max(1, width - 28);
    var lines = try wrapped(c, content, @max(1, inner_w - 22), 12, .regular, !is_perm);
    defer lines.deinit();
    const scope_h: f32 = if (scopes.len > 0) 28 else 0;
    const box_y: f32 = tool_header_h + scope_h;
    const natural_box_h = if (edit_files.len == 0) lines.metrics.height / c.scale + 20 else 0;
    const max_cmd_h: f32 = if (max_h > 0)
        @min(tool_max_cmd_h, @max(@as(f32, 48), max_h - tool_header_h - scope_h - tool_footer_h))
    else
        tool_max_cmd_h;
    const box_h = @min(natural_box_h, max_cmd_h);
    var body_bottom = box_y + box_h;
    if (edit_files.len > 0) {
        const first = edit_files[0];
        const diff_h = try diffs.measureInlineDiffForPath(c.temp(), first.diff, 12);
        body_bottom = box_y + 22 + diff_h;
    }
    return body_bottom + tool_footer_h;
}

const QuestionsLayout = struct {
    width: f32,
    step: usize,
    q: Q,
    qkey: u64,
    answer: *Answer,
    direct_input: bool,
    custom_p: f32,
    question_line_h: f32,
    question_h: f32,
    async_h: f32,
    header_h: f32,
    tabs_cols: usize,
    tabs_h: f32,
    body_h: f32,
    footer_h: f32,
    natural_h: f32,
    target_h: f32,
    last: bool,
    primary_label: []const u8,
    primary_w: f32,
    skip_label: []const u8,
    skip_w: f32,
    prev_label: []const u8,
    prev_w: f32,
    wrap_footer: bool,
};

fn computeQuestionsLayout(
    f: *b.Frame,
    state: *AskState,
    draft: *Draft,
    card_w: f32,
    max_h: f32,
    key: u64,
    qs: []const Q,
    is_async: bool,
) !QuestionsLayout {
    const c = f.c;
    draft.active = @min(draft.active, qs.len - 1);
    const width = @max(1, card_w - 28);
    const step = draft.active;
    const q = qs[step];
    const qkey = b.keyId(key, try questionId(c.temp(), q, step));
    const slot = try draft.answers.getOrPut(state.allocator, qkey);
    if (!slot.found_existing) slot.value_ptr.* = .{};
    const answer = slot.value_ptr;
    const direct_input = !hasVisibleOptions(q) and customAllowed(q);
    if (direct_input and !answer.custom) {
        answer.custom = true;
        answer.custom_tween = .init(1, 1, 0, .disclosureOpen);
        answer.custom_serial = c.serial;
    }
    var question = try wrapped(c, b.fallback(q.question, q.header), width, 14.5, b.weight(620), false);
    defer question.deinit();
    const question_line_h: f32 = 14.5 * 1.42;
    const question_h = question_line_h * b.num(@max(1, question.metrics.line_count));
    const last = step + 1 == qs.len;
    const primary_label = if (last) f.s.tr("Submit answer", "提交回答") else f.s.tr("Next", "下一题");
    const primary_w = @min(width, try AskActionMetrics.width(c, primary_label, true, true));
    const skip_label = f.s.tr("Skip", "跳过");
    const skip_w = @min(width, try AskActionMetrics.width(c, skip_label, false, false));
    const prev_label = f.s.tr("Previous", "上一题");
    const prev_w = if (step > 0) @min(width, try AskActionMetrics.width(c, prev_label, false, true)) else 0;
    const wrap_footer = skip_w + primary_w + prev_w + (if (step > 0) @as(f32, 16) else 8) > width;
    const async_text = f.s.tr("Agent keeps running in the background — reply anytime or skip.", "Agent 正在后台继续执行，可随时回复或跳过。");
    var async_lines = try wrapped(c, if (is_async) async_text else "", width, 11.5, .regular, false);
    defer async_lines.deinit();
    const async_h = if (is_async) async_lines.metrics.height / c.scale + 9 else 0;
    const header_h: f32 = 12 + 24 + 10 + async_h;
    var tabs_cols: usize = 1;
    var tabs_h: f32 = 0;
    if (qs.len > 1) {
        tabs_cols = @min(qs.len, @as(usize, @intFromFloat(@max(1, @floor((width + 6) / 84)))));
        tabs_h = 31 * b.num((qs.len + tabs_cols - 1) / tabs_cols) + 2;
    }
    var body_h: f32 = question_h + 9;
    for (q.options orelse &.{}) |opt| {
        if (other(opt.label)) continue;
        const lbl = optionLabel(opt.label);
        body_h += try choiceHeight(f, width, lbl.text, opt.description, lbl.recommended) + 6;
    }
    const custom_p: f32 = if (direct_input) 1.0 else if (customAllowed(q)) answer.customOpen(c) else 0;
    if (customAllowed(q)) {
        if (!direct_input) {
            body_h += try choiceHeight(f, width, f.s.tr("Other / custom answer", "其他 / 自定义回答"), "", false) + 6;
        }
        body_h += 40.0 * custom_p;
    }
    const footer_h: f32 = 10 + 30 + 12 + (if (wrap_footer) @as(f32, 36) else 0);
    const natural_h = header_h + tabs_h + body_h + 4 + footer_h;
    const target_h = if (max_h > 0) @min(natural_h, max_h) else natural_h;
    return .{
        .width = width,
        .step = step,
        .q = q,
        .qkey = qkey,
        .answer = answer,
        .direct_input = direct_input,
        .custom_p = custom_p,
        .question_line_h = question_line_h,
        .question_h = question_h,
        .async_h = async_h,
        .header_h = header_h,
        .tabs_cols = tabs_cols,
        .tabs_h = tabs_h,
        .body_h = body_h,
        .footer_h = footer_h,
        .natural_h = natural_h,
        .target_h = target_h,
        .last = last,
        .primary_label = primary_label,
        .primary_w = primary_w,
        .skip_label = skip_label,
        .skip_w = skip_w,
        .prev_label = prev_label,
        .prev_w = prev_w,
        .wrap_footer = wrap_footer,
    };
}

fn measureQuestionsCard(f: *b.Frame, state: *AskState, card_w: f32, max_h: f32, id: u64, key: u64, qs: []const Q, is_async: bool) !f32 {
    const draft = try state.get(id, key);
    const lay = try computeQuestionsLayout(f, state, draft, card_w, max_h, key, qs, is_async);
    return draft.animatedHeight(f.c, lay.width, lay.target_h);
}

pub fn measureApproval(f: *b.Frame, state: *AskState, width: f32, a: b.p.Approval) !f32 {
    return measureApprovalBounded(f, state, width, 0, a);
}

pub fn measureApprovalBounded(f: *b.Frame, state: *AskState, width: f32, max_h: f32, a: b.p.Approval) !f32 {
    const qs = try questions(f.c.temp(), a.Summary);
    const id = b.keyId(b.id("ask"), a.ID);
    const key = b.keyId(id, a.Digest);
    if (qs.len == 0) return measureToolApproval(f, width, max_h, a);
    return measureQuestionsCard(f, state, width, max_h, id, key, qs, isNonblockingApproval(a));
}

pub fn measureAsyncEvent(f: *b.Frame, state: *AskState, width: f32, e: b.p.Entry) !f32 {
    return measureAsyncEventBounded(f, state, width, 0, e);
}

pub fn measureAsyncEventBounded(f: *b.Frame, state: *AskState, width: f32, max_h: f32, e: b.p.Entry) !f32 {
    const qs = try parseAsyncQuestions(f.c.temp(), e);
    if (qs.len == 0) return 0;
    const id = asyncDraftId(e);
    try state.restoreAnswer(b.fallback(f.thread.ID, f.store.active_thread), id);
    const key = b.keyId(id, e.Text);
    return measureQuestionsCard(f, state, width, max_h, id, key, qs, true);
}

pub fn paintApproval(f: *b.Frame, state: *AskState, r: b.R, a: b.p.Approval) !f32 {
    const c = f.c;
    const qs = try questions(c.temp(), a.Summary);
    const id = b.keyId(b.id("ask"), a.ID);
    const key = b.keyId(id, a.Digest);
    if (qs.len == 0) return toolApproval(f, state, r, a, id, key);
    const expiry = try formatExpiry(c.temp(), f.s, a.ExpiresAt, f.s.now_unix);
    const res = try paintQuestionsCard(f, state, r, id, key, qs, isNonblockingApproval(a), expiry, .{ .approval = a });
    return res.height;
}

pub fn paintAsyncEvent(f: *b.Frame, state: *AskState, r: b.R, e: b.p.Entry) !AsyncPaintResult {
    const c = f.c;
    const qs = try parseAsyncQuestions(c.temp(), e);
    if (qs.len == 0) return .{ .height = 0, .dismissed = false };
    const id = asyncDraftId(e);
    try state.restoreAnswer(b.fallback(f.thread.ID, f.store.active_thread), id);
    const key = b.keyId(id, e.Text);
    return paintQuestionsCard(f, state, r, id, key, qs, true, null, .{ .async_event = e });
}

fn paintQuestionsCard(
    f: *b.Frame,
    state: *AskState,
    r: b.R,
    id: u64,
    key: u64,
    qs: []const Q,
    is_async: bool,
    expiry: ?ExpiryBadge,
    mode: CardMode,
) !AsyncPaintResult {
    const c = f.c;
    const p = c.palette;
    const theme = b.ui.theme;
    const draft = try state.get(id, key);
    const lay = try computeQuestionsLayout(f, state, draft, r.w, r.h, key, qs, is_async);
    const x = r.x + 14;
    const width = lay.width;
    const step = lay.step;
    const q = lay.q;
    const qkey = lay.qkey;
    const answer = lay.answer;
    var y = r.y + 12;
    var dismissed = false;

    const async_text = f.s.tr("Agent keeps running in the background — reply anytime or skip.", "Agent 正在后台继续执行，可随时回复或跳过。");
    var async_lines = try wrapped(c, if (is_async) async_text else "", width, 11.5, .regular, false);
    defer async_lines.deinit();
    var question = try wrapped(c, b.fallback(q.question, q.header), width, 14.5, b.weight(620), false);
    defer question.deinit();
    question.line_height = lay.question_line_h * c.scale;

    const card_h = draft.animatedHeight(c, width, lay.target_h);
    const card = rect(r.x, r.y, r.w, card_h);
    try approvalGlass(c, card, 14, b.ui.glass.floatingDockGlassBorder(p));
    const resizing_card = @abs(card_h - lay.target_h) > 0.5;
    if (resizing_card) try c.scene.pushClip(c.pixels(card), 14 * c.scale);
    defer if (resizing_card) c.scene.popClip() catch unreachable;

    // Header: 24x24 circular accent icon badge matching ExitingCard & toolApproval
    const icon_badge = rect(x, y, 24, 24);
    try c.box(icon_badge, 12, p.accent_surface);
    try c.icon(.circle_help, icon_badge.inset(.all(5)), p.accent);
    var right_edge = x + width;
    if (qs.len > 1) {
        const count = try std.fmt.allocPrint(c.temp(), "{d} / {d}", .{ step + 1, qs.len });
        var digits = try c.text.layoutLines(c.temp(), count, .{ .px = 11.5 * c.scale, .weight = b.weight(560), .tnum = true }, 0, .none, false);
        defer digits.deinit();
        right_edge -= digits.metrics.width / c.scale;
        try digits.emitGlyphs(c.scene, right_edge * c.scale, (y + 12) * c.scale - digits.line_height / 2, p.text_muted);
        right_edge -= 8;
    }
    if (expiry) |exp| {
        const ew = @min(width * 0.28, try b.textWidth(c, exp.label, 10.5, .medium) + 14);
        if (right_edge - ew > x + 130) {
            try b.w.badge(c, rect(right_edge - ew, y + 2, ew, 20), exp.label, exp.tone);
            right_edge -= ew + 6;
        }
    }
    if (is_async) {
        const async_lbl = f.s.tr("Non-blocking", "后台继续运行");
        const aw = @min(width * 0.28, try b.textWidth(c, async_lbl, 10.5, .medium) + 14);
        if (right_edge - aw > x + 120) {
            try b.w.badge(c, rect(right_edge - aw, y + 2, aw, 20), async_lbl, .info);
            right_edge -= aw + 6;
        }
    }
    const ask_title = if (is_async) f.s.tr("Async question", "异步提问") else f.s.tr("Input requested", "需要你的输入");
    try c.labelWeight(rect(icon_badge.right() + 9, y, @max(0, right_edge - icon_badge.right() - 11), 24), ask_title, 13.5, b.weight(620), p.text, false);
    y += 24 + 10;
    if (is_async) {
        try async_lines.emitGlyphs(c.scene, x * c.scale, y * c.scale, p.text_muted);
        y += lay.async_h;
    }
    if (qs.len > 1) {
        const columns = lay.tabs_cols;
        const tw = (width + 6) / b.num(columns) - 6;
        for (qs, 0..) |item, i| {
            const tab = rect(x + b.num(i % columns) * (tw + 6), y + b.num(i / columns) * 31, tw, 26);
            const tab_id = b.w.childId(b.keyId(key, "tab"), i);
            const v = try c.control(tab_id, tab, true);
            if (v.clicked) draft.setStep(i, c);
            const is_active = step == i;
            const tab_p = try c.tweenInteractive(b.keyId(tab_id, "act"), if (is_active) 1.0 else 0.0, 0.16, .disclosureOpen);
            const tab_bg = theme.mix(b.ui.glass.glassControlBg(p, v.hovered), p.accent_surface, tab_p);
            const idle_tab_bd = if (v.hovered) b.ui.glass.glassHoverBorder(p) else b.ui.glass.glassCardBorder(p);
            const tab_bd = if (v.focused and c.focus_visible) p.focus else theme.mix(idle_tab_bd, theme.withAlpha(p.accent, 0.65), tab_p);
            try c.border(tab, 13, tab_bg, tab_bd, 1);
            const qid = try questionId(c.temp(), item, i);
            const is_ans = answered(draft, b.keyId(key, qid), item);
            const ans_p = try c.tweenInteractive(b.keyId(tab_id, "ans"), if (is_ans) 1.0 else 0.0, 0.20, .easeOutBack);
            if (ans_p > 0.01) {
                const dot_first = c.scene.items.items.len;
                const dot_clip = c.scene.clips.items.len;
                const dot_r = rect(tab.x + 9, tab.y + (tab.h - 5.5) * 0.5, 5.5, 5.5);
                try c.box(dot_r, 2.75, p.success);
                const dot_sc: f32 = if (c.scheduler.reduce_motion) 1.0 else std.math.clamp(0.2 + 0.8 * ans_p, 0.2, 1.2);
                c.scene.applyPoseAndOpacity(dot_first, dot_clip, 0, 0, dot_sc, dot_sc, (dot_r.x + 2.75) * c.scale, (dot_r.y + 2.75) * c.scale, std.math.clamp(ans_p, 0, 1));
            }
            const label = if (item.header.len > 0) item.header else try std.fmt.allocPrint(c.temp(), "{d}", .{i + 1});
            const left_pad = 10 + 8 * std.math.clamp(ans_p, 0, 1);
            try c.labelWeight(tab.inset(.{ .left = left_pad, .right = 9 }), label, 11.5, if (is_active) .medium else .regular, theme.mix(p.text_muted, p.text, tab_p), false);
        }
        y += lay.tabs_h;
    }

    const footer_top = r.y + card_h - lay.footer_h;
    const body_top = y;
    const body_avail = @max(0, footer_top - body_top - 4);
    const body_max_scroll = @max(@as(f32, 0), lay.body_h - body_avail);
    const body_scrollable = body_max_scroll > 0.5 and body_avail > 16;
    const body_rect = rect(r.x + 1, body_top, @max(0, r.w - 2), body_avail);

    var scroll_y: f32 = 0;
    const old_wheel = c.layer.wheel;
    const old_clip = c.layer.clip;
    const old_hit_clip = c.layer.hit_clip;
    if (body_scrollable) {
        const body_scroll_id = b.keyId(key, "body.scroll");
        c.layer.wheel = body_scroll_id;
        try c.region(body_scroll_id, body_rect, false, .default);
        const sres = try c.smoothScroll(body_scroll_id, &draft.body_scroll, body_max_scroll, .{
            .hit_rect = body_rect,
            .keyboard_page = body_avail,
            .keyboard_line = 38,
        });
        scroll_y = sres.snapped;
    } else {
        draft.body_scroll = 0;
    }
    defer c.layer.wheel = old_wheel;

    const body_clipped = (body_scrollable or resizing_card) and body_avail > 0;
    if (body_clipped) {
        c.layer.clip = old_clip.intersect(body_rect);
        c.layer.hit_clip = c.layer.hitClip().intersect(body_rect);
        try c.scene.pushClip(c.pixels(body_rect), 0);
    }
    const body_first = c.scene.items.items.len;
    const body_clip = c.scene.clips.items.len;
    const step_p = draft.stepProgress(c);

    var by = body_top - scroll_y;
    try question.emitGlyphs(c.scene, x * c.scale, by * c.scale + (question.line_height - question.metrics.ascent - question.metrics.descent) / 2, p.text);
    by += lay.question_h + 9;
    const is_multi = multi(q);
    for (q.options orelse &.{}) |opt| {
        if (other(opt.label)) continue;
        const oid = b.keyId(qkey, opt.label);
        const label = optionLabel(opt.label);
        const row = try choice(f, rect(x, by, width, 0), oid, label.text, opt.description, label.recommended, is_multi, answer.selected.contains(oid));
        if (row.clicked) {
            if (!is_multi) {
                answer.selected.clearRetainingCapacity();
                answer.custom = false;
                if (answer.editor) |*ed| try ed.setText("");
            }
            if (!is_multi or !answer.selected.remove(oid)) try answer.selected.put(state.allocator, oid, {});
            c.requestFrame();
        }
        by += row.height + 6;
    }
    var input_submitted = false;
    if (customAllowed(q)) {
        const input = b.keyId(qkey, "custom-input");
        if (!lay.direct_input) {
            const row = try choice(f, rect(x, by, width, 0), b.keyId(qkey, "custom-choice"), f.s.tr("Other / custom answer", "其他 / 自定义回答"), "", false, is_multi, answer.custom);
            if (row.clicked) {
                answer.custom = !answer.custom;
                if (answer.custom) {
                    if (!is_multi) answer.selected.clearRetainingCapacity();
                    c.layout.focused = input;
                    if (body_scrollable) draft.body_scroll = body_max_scroll + 40;
                }
                c.requestFrame();
            }
            by += row.height + 6;
        }
        if (lay.custom_p > 0.01) {
            if (answer.custom and answer.editor == null) answer.editor = try Editor.init(state.allocator, .{ .multiline = false });
            const slot_h = 40.0 * lay.custom_p;
            if (answer.editor != null) {
                const anim_clip = lay.custom_p < 0.995;
                const field_h: f32 = 34;
                if (anim_clip) try c.scene.pushClip(c.pixels(rect(x, by, width, slot_h)), b.w.ControlMetrics.radius(field_h) * c.scale);
                defer if (anim_clip) c.scene.popClip() catch unreachable;
                const saved_events = c.events;
                if (!answer.custom) c.events = .empty;
                defer c.events = saved_events;
                const field_first = c.scene.items.items.len;
                const field_clip = c.scene.clips.items.len;
                const field_rect = rect(x, by, width, field_h);
                const placeholder = f.s.tr("Type your answer…", "输入你的回答…");
                if (q.secret or q.isSecret) {
                    if (try secretInput(c, input, field_rect, &answer.editor.?, placeholder)) input_submitted = true;
                } else {
                    const res = try b.w.textInput(c, input, field_rect, &answer.editor.?, .{ .placeholder = placeholder });
                    if (res.submitted) input_submitted = true;
                }
                if (anim_clip) {
                    const dy = if (c.scheduler.reduce_motion) @as(f32, 0) else -(1.0 - lay.custom_p) * 6.0 * c.scale;
                    c.scene.applyPoseAndOpacity(field_first, field_clip, 0, dy, 1, 1, 0, 0, std.math.clamp(lay.custom_p, 0, 1));
                }
            }
            by += slot_h;
        }
    }
    if (step_p < 0.999) {
        const op = std.math.clamp(0.16 + (step_p / 0.62) * 0.84, 0.16, 1.0);
        if (c.scheduler.reduce_motion) {
            c.scene.applyPoseAndOpacity(body_first, body_clip, 0, 0, 1, 1, 0, 0, op);
        } else {
            const sc: f32 = 0.970 + 0.030 * step_p;
            const tx = (1.0 - step_p) * 6.0 * draft.step_dir * c.scale;
            const px = (body_rect.x + body_rect.w * (0.5 + 0.14 * draft.step_dir)) * c.scale;
            const py = (body_rect.y + body_rect.h * 0.45) * c.scale;
            c.scene.applyPoseAndOpacity(body_first, body_clip, tx, 0, sc, sc, px, py, op);
        }
    }
    if (body_clipped) {
        try c.scene.popClip();
        c.layer.clip = old_clip;
        c.layer.hit_clip = old_hit_clip;
    }
    if (body_scrollable) {
        if (scroll_y > 1) try c.box(rect(x, body_top, width, 1), 0, theme.withAlpha(p.border_subtle, 0.72));
        try paintThinScrollbar(c, body_rect, scroll_y, lay.body_h);
    }

    y = footer_top;
    try c.box(rect(x, y, width, 1), 0, theme.withAlpha(p.border_subtle, 0.72));
    y += 10;
    const btn_h: f32 = 30;
    var forget_draft = false;
    if (try askAction(c, b.keyId(key, "decline"), rect(x, y, lay.skip_w, btn_h), lay.skip_label, null, false, true)) {
        const skip_detail = firstLineCompact(b.fallback(q.header, q.question));
        switch (mode) {
            .approval => |ap| {
                try decision(f, ap, "decline");
                try state.markDecided(id, key, c.now);
                try state.beginExit(c, id, .skipped, card_h, f.s.tr("Skipped", "已跳过"), skip_detail);
                forget_draft = true;
            },
            .async_event => {
                try state.beginExit(c, id, .skipped, card_h, f.s.tr("Skipped", "已跳过"), skip_detail);
                forget_draft = true;
                dismissed = true;
            },
        }
    }
    if (lay.wrap_footer) y += 36;
    const primary_x = x + width - lay.primary_w;
    if (step > 0 and try askAction(c, b.keyId(key, "prev"), rect(primary_x - 8 - lay.prev_w, y, lay.prev_w, btn_h), lay.prev_label, .chevron_left, false, !forget_draft)) {
        draft.setStep(step - 1, c);
    }
    const action_key = if (lay.last) b.keyId(key, "submit") else b.keyId(key, "next");
    const can_advance = !dismissed and !forget_draft and answered(draft, qkey, q);
    const advance_clicked = try askAction(c, action_key, rect(primary_x, y, lay.primary_w, btn_h), lay.primary_label, if (lay.last) .check else .chevron_right, true, can_advance);
    if (can_advance and (advance_clicked or input_submitted)) {
        if (lay.last) {
            const choices = try choiceLines(c.temp(), qs, key, draft);
            const confirm_detail = try std.mem.join(c.temp(), " · ", choices);
            switch (mode) {
                .approval => |ap| {
                    try submit(f, ap, key, draft, qs);
                    try state.markDecided(id, key, c.now);
                    try state.beginExit(c, id, .submitted, card_h, f.s.tr("Answer submitted", "已提交回答"), confirm_detail);
                    forget_draft = true;
                },
                .async_event => |event| {
                    const formatted = try formatAnswersText(c.temp(), qs, key, draft);
                    if (formatted.len > 0) {
                        const thread_id = b.fallback(f.thread.ID, f.store.active_thread);
                        try state.submitted.ensureUnusedCapacity(state.allocator, 1);
                        try f.emit(.{ .answer_async_ask = .{
                            .ThreadID = thread_id,
                            .RunID = if (f.run) |run| run.ID else "",
                            .Text = formatted,
                            .AskReply = .{ .QuestionID = event.ID, .QuestionSeq = event.Seq, .Choices = choices },
                        } });
                        const submitted = state.drafts.fetchRemove(id).?.value;
                        if (state.submitted.fetchPutAssumeCapacity(b.keyId(id, thread_id), submitted)) |prev| {
                            var old = prev.value;
                            old.deinit(state.allocator);
                        }
                        try state.beginExit(c, id, .submitted, card_h, f.s.tr("Sending answer…", "正在提交回答…"), confirm_detail);
                        dismissed = true;
                    }
                },
            }
        } else {
            draft.setStep(step + 1, c);
        }
    }
    if (forget_draft) state.forgetKey(id);
    return .{ .height = card_h, .dismissed = dismissed };
}

test "formatExpiry pads seconds without a signed plus prefix" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var state = try b.WorkbenchState.init(std.testing.allocator);
    defer state.deinit();
    state.language = .zh_CN;
    const zh = (try formatExpiry(alloc, &state, "2026-12-15T04:40:32Z", parseExpiresUnix("2026-12-15T04:33:00Z").?)).?;
    try std.testing.expectEqualStrings("剩余 7 分 32 秒", zh.label);
    const zh_pad = (try formatExpiry(alloc, &state, "2026-12-15T04:40:05Z", parseExpiresUnix("2026-12-15T04:33:00Z").?)).?;
    try std.testing.expectEqualStrings("剩余 7 分 05 秒", zh_pad.label);
    state.language = .en;
    const en = (try formatExpiry(alloc, &state, "2026-12-15T04:40:05Z", parseExpiresUnix("2026-12-15T04:33:00Z").?)).?;
    try std.testing.expectEqualStrings("7m 05s left", en.label);
    const en_hr = (try formatExpiry(alloc, &state, "2026-12-15T05:33:00Z", parseExpiresUnix("2026-12-15T04:33:00Z").?)).?;
    try std.testing.expectEqualStrings("1h 00m 00s left", en_hr.label);
    state.language = .zh_CN;
    const zh_hr = (try formatExpiry(alloc, &state, "2026-12-15T05:33:00Z", parseExpiresUnix("2026-12-15T04:33:00Z").?)).?;
    try std.testing.expectEqualStrings("剩余 1 小时 00 分 00 秒", zh_hr.label);
}

test "question footer reserves the full label plus glyph and insets at fractional scales" {
    const a = std.testing.allocator;
    const c = try b.C.init(a, null);
    defer c.deinit();
    var store = try b.Store.init(a, "ask-footer");
    defer store.deinit();
    var work = try b.WorkbenchState.init(a);
    defer work.deinit();
    var f = b.Frame{ .c = c, .s = &work, .store = &store, .snap = .{} };
    const ap = b.p.Approval{
        .ID = "footer",
        .Digest = "d",
        .Method = "item/tool/requestUserInput",
        .Summary =
        \\{"questions":[{"question":"Pick one","options":[{"label":"Yes"}]},{"question":"Confirm","options":[{"label":"OK"}]}]}
        ,
    };
    const id = b.keyId(b.id("ask"), ap.ID);
    const key = b.keyId(id, ap.Digest);
    const state = &work.timeline.ask;
    const draft = try state.get(id, key);
    for ([_]f32{ 1, 1.25, 1.5, 2 }) |scale| {
        try c.beginFrame(1600, 1100, scale, scale);
        const qs = try questions(c.temp(), ap.Summary);
        for (0..2) |lang| {
            work.language = if (lang == 0) .zh_CN else .en;
            for (0..2) |step| {
                draft.active = step;
                const lay = try computeQuestionsLayout(&f, state, draft, 420, 340, key, qs, false);
                try std.testing.expect(lay.primary_w - 2 * 13 - 13 - 5.5 >= try b.textWidth(c, lay.primary_label, 12.5, b.weight(600)));
                if (step > 0) try std.testing.expect(lay.prev_w - 2 * 13 - 13 - 5.5 >= try b.textWidth(c, lay.prev_label, 12, b.weight(560)));
                try std.testing.expect(lay.skip_w + lay.primary_w + lay.prev_w + 16 <= lay.width);
            }
        }
        _ = try c.finishFrame(false);
    }
}

test "human approval and question cards remain idle throughout a running turn" {
    const a = std.testing.allocator;
    const c = try b.C.init(a, null);
    defer c.deinit();
    var store = try b.Store.init(a, "ask-card");
    defer store.deinit();
    store.connected = true;
    var state = try b.WorkbenchState.init(a);
    defer state.deinit();
    var asks = AskState.init(a);
    defer asks.deinit();
    var frame = b.Frame{ .c = c, .s = &state, .store = &store, .snap = .{}, .run = .{ .ID = "r", .State = "running" }, .thread_model = .{ .model = "", .runtime = "codex" } };
    for ([_]b.p.Approval{
        .{ .ID = "tool", .Method = "shell", .Summary = "{\"command\":\"pwd\"}" },
        .{ .ID = "foreground", .Method = "computer.foreground", .Summary = "bring_to_front  ·  Finder (PID 23)" },
        .{ .ID = "ask", .Method = "item/tool/requestUserInput", .Summary = "{\"questions\":[{\"question\":\"Continue?\",\"options\":[{\"label\":\"Yes\"}]}]}" },
    }, 0..) |item, i| {
        try c.beginFrame(640, 480, 1, b.num(i + 1));
        _ = try paintApproval(&frame, &asks, rect(8, 8, 600, 0), item);
        try std.testing.expect(!c.needsFrame());
        try std.testing.expectEqual(@as(f64, 0), c.next_wake_at);
        _ = try c.finishFrame(false);
    }
}

test "ask dock animates card pop-in and settles cleanly to 0 FPS" {
    const a = std.testing.allocator;
    const c = try b.C.init(a, null);
    defer c.deinit();
    var store = try b.Store.init(a, "ask-dock-enter");
    defer store.deinit();
    store.connected = true;
    store.active_thread = try a.dupe(u8, "t1");
    var state = try b.WorkbenchState.init(a);
    defer state.deinit();
    const approvals = [_]b.p.Approval{
        .{ .ID = "ask-enter", .ThreadID = "t1", .Digest = "d1", .Method = "item/tool/requestUserInput", .Summary = "{\"questions\":[{\"question\":\"Choose mode?\",\"options\":[{\"label\":\"Fast\"},{\"label\":\"Safe\"}]}]}" },
    };
    var frame = b.Frame{
        .c = c,
        .s = &state,
        .store = &store,
        .snap = .{ .Approvals = &approvals },
        .thread = .{ .ID = "t1" },
        .thread_model = .{ .model = "", .runtime = "codex" },
    };
    // Frame 1 (cold mount empty) advances serial past 1.
    try c.beginFrame(800, 600, 1, 1.0);
    try std.testing.expectEqual(@as(f32, 0), try b.chat.askDockHeight(&frame, 560, 400));
    _ = try c.finishFrame(false);

    // Frame 2: ask card arrives dynamically in the dock -> entrance starts from 0 -> 1.
    try state.timeline.approvals.append(a, 0);
    const id = b.keyId(b.id("ask"), approvals[0].ID);
    try c.beginFrame(800, 600, 1, 1.016);
    const h0 = try b.chat.askDockHeight(&frame, 560, 400);
    try std.testing.expect(h0 > 0);
    try std.testing.expectEqual(@as(f32, 0), state.timeline.ask.enterProgress(id));
    try b.chat.paintAskDock(&frame, rect(120, 580 - h0, 560, h0));
    try std.testing.expect(c.needsFrame());
    _ = try c.finishFrame(false);

    // Mid-animation: height grows and entrance progresses smoothly.
    var t_now: f64 = 1.016;
    var saw_mid = false;
    for (0..30) |_| {
        t_now += 0.016;
        try c.beginFrame(800, 600, 1, t_now);
        const h = try b.chat.askDockHeight(&frame, 560, 400);
        try b.chat.paintAskDock(&frame, rect(120, 580 - h, 560, h));
        const ep = state.timeline.ask.enterProgress(id);
        if (ep > 0.1 and ep < 0.99) {
            saw_mid = true;
            try std.testing.expect(h > h0);
        }
        _ = try c.finishFrame(false);
    }
    try std.testing.expect(saw_mid);
    try std.testing.expectEqual(@as(f32, 1), state.timeline.ask.enterProgress(id));
    try std.testing.expect(!state.timeline.ask.isAnimating());

    // Final idle frame verifies 0 FPS at rest.
    t_now += 0.016;
    try c.beginFrame(800, 600, 1, t_now);
    const h_settled = try b.chat.askDockHeight(&frame, 560, 400);
    try b.chat.paintAskDock(&frame, rect(120, 580 - h_settled, 560, h_settled));
    try std.testing.expect(h_settled > h0 * 2.0);
    try std.testing.expect(!c.needsFrame());
    try std.testing.expectEqual(@as(f64, 0), c.next_wake_at);
    _ = try c.finishFrame(false);

    // Also verify reduce_motion uses fade-only without height shrink and settles to 0 FPS.
    state.timeline.ask.clearTransient();
    c.scheduler.reduce_motion = true;
    t_now += 0.016;
    try c.beginFrame(800, 600, 1, t_now);
    const h_rm = try b.chat.askDockHeight(&frame, 560, 400);
    try std.testing.expectApproxEqAbs(h_settled, h_rm, 0.5);
    try b.chat.paintAskDock(&frame, rect(120, 580 - h_rm, 560, h_rm));
    try std.testing.expect(c.needsFrame());
    _ = try c.finishFrame(false);
    for (0..15) |_| {
        t_now += 0.016;
        try c.beginFrame(800, 600, 1, t_now);
        const h = try b.chat.askDockHeight(&frame, 560, 400);
        try b.chat.paintAskDock(&frame, rect(120, 580 - h, 560, h));
        _ = try c.finishFrame(false);
    }
    t_now += 0.016;
    try c.beginFrame(800, 600, 1, t_now);
    const h_rm_done = try b.chat.askDockHeight(&frame, 560, 400);
    try b.chat.paintAskDock(&frame, rect(120, 580 - h_rm_done, 560, h_rm_done));
    try std.testing.expect(!c.needsFrame());
    _ = try c.finishFrame(false);
}

test "selecting an option and advancing steps animate smoothly and settle to 0 FPS" {
    const a = std.testing.allocator;
    const c = try b.C.init(a, null);
    defer c.deinit();
    var store = try b.Store.init(a, "ask-select-step");
    defer store.deinit();
    store.connected = true;
    var state = try b.WorkbenchState.init(a);
    defer state.deinit();
    var asks = AskState.init(a);
    defer asks.deinit();
    const ap = b.p.Approval{
        .ID = "ask-multi",
        .ThreadID = "t1",
        .Digest = "d2",
        .Method = "item/tool/requestUserInput",
        .Summary = "{\"questions\":[{\"id\":\"q1\",\"header\":\"Step 1\",\"question\":\"Pick one\",\"options\":[{\"label\":\"Alpha\"},{\"label\":\"Beta\"}]},{\"id\":\"q2\",\"header\":\"Step 2\",\"question\":\"Confirm?\",\"options\":[{\"label\":\"Yes\"},{\"label\":\"No\"},{\"label\":\"Later\"}]}]}",
    };
    var frame = b.Frame{ .c = c, .s = &state, .store = &store, .snap = .{}, .thread = .{ .ID = "t1" }, .thread_model = .{ .model = "", .runtime = "codex" } };

    const id = b.keyId(b.id("ask"), ap.ID);
    const key = b.keyId(id, ap.Digest);
    const q1_key = b.keyId(key, "q1");
    const opt_alpha = b.keyId(q1_key, "Alpha");
    const next_btn = b.keyId(key, "next");

    // Frame 1: initial idle paint -> 0 FPS.
    try c.beginFrame(640, 480, 1, 1.0);
    _ = try paintApproval(&frame, &asks, rect(8, 8, 560, 0), ap);
    try std.testing.expect(!c.needsFrame());
    _ = try c.finishFrame(false);

    // Frame 2: click Option Alpha -> mutates selection and requests animation frames.
    try c.beginFrame(640, 480, 1, 1.016);
    try c.events.append(c.temp(), .{ .target = opt_alpha, .input = .{ .up = .{} }, .clicked = true });
    _ = try paintApproval(&frame, &asks, rect(8, 8, 560, 0), ap);
    try std.testing.expect(c.needsFrame());
    _ = try c.finishFrame(false);

    // Frame 3: selection animation & pulse active, then settles after ~0.35s.
    var t_now: f64 = 1.016;
    for (0..28) |step_i| {
        t_now += 0.016;
        try c.beginFrame(640, 480, 1, t_now);
        _ = try paintApproval(&frame, &asks, rect(8, 8, 560, 0), ap);
        if (step_i == 0) try std.testing.expect(c.needsFrame());
        _ = try c.finishFrame(false);
    }
    t_now += 0.016;
    try c.beginFrame(640, 480, 1, t_now);
    _ = try paintApproval(&frame, &asks, rect(8, 8, 560, 0), ap);
    try std.testing.expect(!c.needsFrame());
    _ = try c.finishFrame(false);

    // Click Next -> triggers step slide/fade transition to Q2, then settles to 0 FPS.
    t_now += 0.016;
    try c.beginFrame(640, 480, 1, t_now);
    try c.events.append(c.temp(), .{ .target = next_btn, .input = .{ .up = .{} }, .clicked = true });
    _ = try paintApproval(&frame, &asks, rect(8, 8, 560, 0), ap);
    const draft = asks.drafts.getPtr(id).?;
    try std.testing.expectEqual(@as(usize, 1), draft.active);
    try std.testing.expect(draft.step_tween.active);
    try std.testing.expect(c.needsFrame());
    _ = try c.finishFrame(false);

    for (0..22) |_| {
        t_now += 0.016;
        try c.beginFrame(640, 480, 1, t_now);
        _ = try paintApproval(&frame, &asks, rect(8, 8, 560, 0), ap);
        _ = try c.finishFrame(false);
    }
    t_now += 0.016;
    try c.beginFrame(640, 480, 1, t_now);
    _ = try paintApproval(&frame, &asks, rect(8, 8, 560, 0), ap);
    try std.testing.expect(!draft.step_tween.active);
    try std.testing.expect(!c.needsFrame());
    _ = try c.finishFrame(false);
}

test "submitting a nonblocking choice sends the full context and a display-only choice" {
    const a = std.testing.allocator;
    const c = try b.C.init(a, null);
    defer c.deinit();
    var store = try b.Store.init(a, "ask-choice");
    defer store.deinit();
    store.connected = true;
    try store.select("project", "t1");
    var state = try b.WorkbenchState.init(a);
    defer state.deinit();
    const question = b.p.Entry{ .Seq = 9, .ID = "ask-9", .Kind = "event", .Title = "async_user_input", .Text =
        \\{"questions":[{"id":"target","question":"Build for which system?","options":["macOS (Recommended)","Linux"]}]}
    };
    var frame = b.Frame{
        .c = c,
        .s = &state,
        .store = &store,
        .snap = .{},
        .thread = .{ .ID = "t1" },
        .run = .{ .ID = "run-1", .State = "running" },
    };
    const key = b.keyId(asyncDraftId(question), question.Text);
    const option = b.keyId(b.keyId(key, "target"), "macOS (Recommended)");
    for ([_]?u64{ null, option, b.keyId(key, "submit") }, 0..) |target, i| {
        try c.beginFrame(800, 600, 1, 1.0 + @as(f64, @floatFromInt(i)) * 0.02);
        if (target) |id| try c.events.append(c.temp(), .{ .target = id, .input = .{ .up = .{} }, .clicked = true });
        const result = try paintAsyncEvent(&frame, &state.timeline.ask, rect(10, 10, 520, 0), question);
        if (i == 2) {
            try std.testing.expect(result.dismissed);
            try std.testing.expectEqual(1, frame.actions.items.len);
            const answer = frame.actions.items[0].answer_async_ask;
            try std.testing.expectEqualStrings("Build for which system?: macOS (Recommended)", answer.Text);
            try std.testing.expectEqualStrings("ask-9", answer.AskReply.?.QuestionID);
            try std.testing.expectEqual(9, answer.AskReply.?.QuestionSeq);
            try std.testing.expectEqualStrings("macOS", answer.AskReply.?.Choices[0]);
            try std.testing.expectEqual(1, state.timeline.ask.submitted.count());
            state.timeline.ask.retainPending(&.{}, &.{});
            state.timeline.ask.finishAnswer("t1", asyncDraftId(question), false);
            try state.timeline.ask.restoreAnswer("different", asyncDraftId(question));
            try std.testing.expectEqual(1, state.timeline.ask.submitted.count());
            state.timeline.ask.retainPending(&.{}, &.{});
            try state.timeline.ask.restoreAnswer("t1", asyncDraftId(question));
            try std.testing.expectEqual(0, state.timeline.ask.submitted.count());
            try std.testing.expect(!state.timeline.ask.hasExiting());
            const restored = state.timeline.ask.drafts.getPtr(asyncDraftId(question)).?;
            try std.testing.expectEqualStrings(answer.Text, try formatAnswersText(c.temp(), try parseAsyncQuestions(c.temp(), question), key, restored));
        }
        _ = try c.finishFrame(false);
    }
}

test "submitting ask card transitions into confirmation morph and glides out cleanly" {
    const a = std.testing.allocator;
    const c = try b.C.init(a, null);
    defer c.deinit();
    var store = try b.Store.init(a, "ask-submit-exit");
    defer store.deinit();
    store.connected = true;
    store.active_thread = try a.dupe(u8, "t1");
    var state = try b.WorkbenchState.init(a);
    defer state.deinit();
    const approvals = [_]b.p.Approval{
        .{ .ID = "ask-exit", .ThreadID = "t1", .Digest = "d3", .Method = "item/tool/requestUserInput", .Summary = "{\"questions\":[{\"id\":\"q1\",\"question\":\"Deploy?\",\"options\":[{\"label\":\"Production (Recommended)\"},{\"label\":\"Staging\"}]}]}" },
    };
    var frame = b.Frame{
        .c = c,
        .s = &state,
        .store = &store,
        .snap = .{ .Approvals = &approvals },
        .thread = .{ .ID = "t1" },
        .thread_model = .{ .model = "", .runtime = "codex" },
    };
    try state.timeline.approvals.append(a, 0);
    const id = b.keyId(b.id("ask"), approvals[0].ID);
    const key = b.keyId(id, approvals[0].Digest);
    const q1_key = b.keyId(key, "q1");
    const opt_prod = b.keyId(q1_key, "Production (Recommended)");
    const submit_btn = b.keyId(key, "submit");

    // Cold frame 1 (settled).
    try c.beginFrame(800, 600, 1, 1.0);
    const full_h = try b.chat.askDockHeight(&frame, 560, 400);
    try b.chat.paintAskDock(&frame, rect(120, 580 - full_h, 560, full_h));
    _ = try c.finishFrame(false);

    // Frame 2: select Production.
    try c.beginFrame(800, 600, 1, 1.016);
    try c.events.append(c.temp(), .{ .target = opt_prod, .input = .{ .up = .{} }, .clicked = true });
    const h_sel = try b.chat.askDockHeight(&frame, 560, 400);
    try b.chat.paintAskDock(&frame, rect(120, 580 - h_sel, 560, h_sel));
    _ = try c.finishFrame(false);

    // Frame 3: click Submit -> emits answer_ask_user immediately and enters confirmation exit.
    try c.beginFrame(800, 600, 1, 1.032);
    try c.events.append(c.temp(), .{ .target = submit_btn, .input = .{ .up = .{} }, .clicked = true });
    const h_sub = try b.chat.askDockHeight(&frame, 560, 400);
    try b.chat.paintAskDock(&frame, rect(120, 580 - h_sub, 560, h_sub));
    var saw_answer_action = false;
    for (frame.actions.items) |act| {
        if (act == .answer_ask_user) saw_answer_action = true;
    }
    try std.testing.expect(saw_answer_action);
    try std.testing.expect(state.timeline.ask.hasExiting());
    try std.testing.expectEqualStrings("Production", state.timeline.ask.exiting.items[0].detail());
    try std.testing.expect(state.timeline.ask.isOptimisticallyHidden(id, key, c.now));
    _ = try c.finishFrame(false);

    // Step through morph -> hold -> glide-out while approval is still in snapshot (optimistically hidden).
    var t_now: f64 = 1.032;
    var saw_morphed = false;
    var saw_collapsing = false;
    for (0..45) |_| {
        t_now += 0.016;
        try c.beginFrame(800, 600, 1, t_now);
        const h = try b.chat.askDockHeight(&frame, 560, 400);
        if (h > 0) try b.chat.paintAskDock(&frame, rect(120, 580 - h, 560, h));
        if (h > ExitingCard.confirm_h - 1 and h < full_h - 5) saw_morphed = true;
        if (h > 0 and h < ExitingCard.confirm_h - 4) saw_collapsing = true;
        _ = try c.finishFrame(false);
    }
    try std.testing.expect(saw_morphed);
    try std.testing.expect(saw_collapsing);
    try std.testing.expect(!state.timeline.ask.hasExiting());

    // Final idle check: dock is 0 height and 0 FPS.
    t_now += 0.016;
    try c.beginFrame(800, 600, 1, t_now);
    try std.testing.expectEqual(@as(f32, 0), try b.chat.askDockHeight(&frame, 560, 400));
    try std.testing.expect(!c.needsFrame());
    _ = try c.finishFrame(false);
}

test "copyTruncated respects UTF-8 boundaries and clearTransient resets animations" {
    var buf: [10]u8 = undefined;
    const len = copyTruncated(&buf, "中文选项测试名称");
    try std.testing.expect(std.unicode.utf8ValidateSlice(buf[0..len]));
    try std.testing.expect(std.mem.endsWith(u8, buf[0..len], "…"));

    const a = std.testing.allocator;
    const c = try b.C.init(a, null);
    defer c.deinit();
    try c.beginFrame(640, 480, 1, 1.0);
    _ = try c.finishFrame(false);
    try c.beginFrame(640, 480, 1, 1.016);
    var asks = AskState.init(a);
    defer asks.deinit();
    try asks.stepDockMotion(c, &.{42});
    try asks.markDecided(42, 99, c.now);
    try asks.beginExit(c, 42, .approved, 160, "Approved", "git status");
    try std.testing.expect(asks.hasExiting());
    asks.clearTransient();
    try std.testing.expect(!asks.hasExiting());
    try std.testing.expect(!asks.isAnimating());
    try std.testing.expect(!asks.isOptimisticallyHidden(42, 99, c.now));
    _ = try c.finishFrame(false);
}

test "toolApproval measure matches paint for foreground CUA, long commands and diffs" {
    const a = std.testing.allocator;
    const c = try b.C.init(a, null);
    defer c.deinit();
    var store = try b.Store.init(a, "ask-tool-parity");
    defer store.deinit();
    store.connected = true;
    var state = try b.WorkbenchState.init(a);
    defer state.deinit();
    var asks = AskState.init(a);
    defer asks.deinit();
    var frame = b.Frame{ .c = c, .s = &state, .store = &store, .snap = .{}, .thread = .{ .ID = "t1" } };

    const long_cmd = "{\"command\":\"echo 1\\necho 2\\necho 3\\necho 4\\necho 5\\necho 6\\necho 7\\necho 8\\necho 9\\necho 10\\necho 11\\necho 12\\necho 13\\necho 14\\necho 15\\necho 16\\necho 17\\necho 18\"}";
    const diff_payload = "{\"file_path\":\"src/app.zig\",\"diff\":\"diff --git a/src/app.zig b/src/app.zig\\n--- a/src/app.zig\\n+++ b/src/app.zig\\n@@ -1,3 +1,4 @@\\n const std = @import(\\\"std\\\");\\n-const old = 1;\\n+const new = 2;\\n+const more = 3;\\n\"}";
    const cases = [_]b.p.Approval{
        .{ .ID = "fg", .Digest = "d1", .Method = "computer.foreground", .Summary = "bring_to_front · Kephal (PID 42)" },
        .{ .ID = "cmd", .Digest = "d2", .Method = "shell", .Summary = long_cmd },
        .{ .ID = "dif", .Digest = "d3", .Method = "edit_file", .Summary = diff_payload },
    };
    for (cases, 0..) |ap, i| {
        try c.beginFrame(640, 480, 1, 1.0 + @as(f64, @floatFromInt(i)));
        const measured = try measureApprovalBounded(&frame, &asks, 520, 260, ap);
        const painted = try paintApproval(&frame, &asks, rect(20, 20, 520, 260), ap);
        try std.testing.expectApproxEqAbs(measured, painted, 0.5);
        // Long command stays capped within the card budget so Approve/Decline buttons remain visible.
        if (i == 1) try std.testing.expect(painted <= 260.5);
        _ = try c.finishFrame(false);
    }
}

test "tall question card pins footer within max_h and zero-option question submits on Enter" {
    const a = std.testing.allocator;
    const c = try b.C.init(a, null);
    defer c.deinit();
    var store = try b.Store.init(a, "ask-scroll-direct");
    defer store.deinit();
    store.connected = true;
    var state = try b.WorkbenchState.init(a);
    defer state.deinit();
    var asks = AskState.init(a);
    defer asks.deinit();
    var frame = b.Frame{ .c = c, .s = &state, .store = &store, .snap = .{}, .thread = .{ .ID = "t1" } };

    // 1. Tall 6-option card bounded by max_h=220 keeps header & footer pinned and scrollable.
    const tall = b.p.Approval{
        .ID = "tall",
        .Digest = "d1",
        .Method = "item/tool/requestUserInput",
        .Summary =
        \\{"questions":[{"id":"q1","question":"Pick an option","options":[
        \\{"label":"Option 1 (Recommended)","description":"First detailed description"},
        \\{"label":"Option 2","description":"Second detailed description"},
        \\{"label":"Option 3","description":"Third detailed description"},
        \\{"label":"Option 4","description":"Fourth detailed description"},
        \\{"label":"Option 5","description":"Fifth detailed description"},
        \\{"label":"Option 6","description":"Sixth detailed description"}]}]}
        ,
    };
    const tall_id = b.keyId(b.id("ask"), tall.ID);
    const tall_key = b.keyId(tall_id, tall.Digest);
    try c.beginFrame(640, 480, 1, 1.0);
    const measured = try measureApprovalBounded(&frame, &asks, 500, 220, tall);
    const painted = try paintApproval(&frame, &asks, rect(20, 20, 500, 220), tall);
    try std.testing.expectApproxEqAbs(measured, painted, 0.5);
    try std.testing.expect(painted <= 220.5);
    var found_submit = false;
    var found_decline = false;
    for (c.layer.regions.items) |reg| {
        if (reg.hit.id == b.keyId(tall_key, "submit")) {
            found_submit = true;
            try std.testing.expect(reg.hit.rect.bottom() <= 20 + painted);
            try std.testing.expect(reg.hit.rect.y >= 20);
        } else if (reg.hit.id == b.keyId(tall_key, "decline")) {
            found_decline = true;
            try std.testing.expect(reg.hit.rect.bottom() <= 20 + painted);
        }
    }
    try std.testing.expect(found_submit and found_decline);
    _ = try c.finishFrame(false);

    // 2. Zero-option free-text question opens direct input immediately at 0 FPS and submits on Enter.
    const open_q = b.p.Approval{
        .ID = "free",
        .Digest = "d2",
        .Method = "item/tool/requestUserInput",
        .Summary = "{\"questions\":[{\"id\":\"ver\",\"question\":\"Target release version?\"}]}",
    };
    const free_id = b.keyId(b.id("ask"), open_q.ID);
    const free_key = b.keyId(free_id, open_q.Digest);
    const q_key = b.keyId(free_key, "ver");
    const input_id = b.keyId(q_key, "custom-input");
    const toggle_id = b.keyId(q_key, "custom-choice");

    try c.beginFrame(640, 480, 1, 2.0);
    _ = try paintApproval(&frame, &asks, rect(20, 20, 500, 0), open_q);
    var saw_input = false;
    var saw_toggle = false;
    for (c.layer.regions.items) |reg| {
        if (reg.hit.id == input_id) saw_input = true;
        if (reg.hit.id == toggle_id) saw_toggle = true;
    }
    try std.testing.expect(saw_input);
    try std.testing.expect(!saw_toggle);
    try std.testing.expect(!c.needsFrame());
    _ = try c.finishFrame(false);

    // Type text and hit Enter -> immediately submits answer_ask_user.
    try c.beginFrame(640, 480, 1, 2.016);
    c.layout.focused = input_id;
    try c.events.append(c.temp(), .{ .target = input_id, .input = .{ .text = "v2.4.0" } });
    try c.events.append(c.temp(), .{ .target = input_id, .input = .{ .key = .{ .code = .enter } } });
    _ = try paintApproval(&frame, &asks, rect(20, 20, 500, 0), open_q);
    var submitted_free = false;
    for (frame.actions.items) |act| {
        if (act == .answer_ask_user) submitted_free = true;
    }
    try std.testing.expect(submitted_free);
    _ = try c.finishFrame(false);
}
