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

const Answer = struct {
    selected: std.AutoHashMapUnmanaged(u64, void) = .empty,
    custom: bool = false,
    editor: ?Editor = null,
    fn text(self: *const Answer) []const u8 {
        return if (self.custom and self.editor != null) t.trim(self.editor.?.text()) else "";
    }
    fn deinit(self: *Answer, a: A) void {
        self.selected.deinit(a);
        if (self.editor) |*ed| ed.deinit();
    }
};

const Draft = struct {
    digest: u64,
    active: usize = 0,
    answers: std.AutoHashMapUnmanaged(u64, Answer) = .empty,
    fn deinit(self: *Draft, a: A) void {
        var iter = self.answers.valueIterator();
        while (iter.next()) |v| v.deinit(a);
        self.answers.deinit(a);
    }
};

pub const AskState = struct {
    allocator: A,
    drafts: std.AutoHashMapUnmanaged(u64, Draft) = .empty,
    pub fn init(a: A) AskState {
        return .{ .allocator = a };
    }
    pub fn deinit(self: *AskState) void {
        var it = self.drafts.valueIterator();
        while (it.next()) |draft| draft.deinit(self.allocator);
        self.drafts.deinit(self.allocator);
        self.* = undefined;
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
}

fn parseExpiresUnix(raw: []const u8) ?i64 {
    if (raw.len < 19 or raw[4] != '-' or raw[7] != '-' or raw[10] != 'T' or raw[13] != ':' or raw[16] != ':') return null;
    const year = std.fmt.parseUnsigned(u16, raw[0..4], 10) catch return null;
    const month = std.fmt.parseUnsigned(u8, raw[5..7], 10) catch return null;
    const day = std.fmt.parseUnsigned(u8, raw[8..10], 10) catch return null;
    const h = std.fmt.parseUnsigned(u8, raw[11..13], 10) catch return null;
    const m = std.fmt.parseUnsigned(u8, raw[14..16], 10) catch return null;
    const sec = std.fmt.parseUnsigned(u8, raw[17..19], 10) catch return null;
    if (year <= 1 or month == 0 or month > 12 or day == 0 or day > 31 or h > 23 or m > 59 or sec > 59) return null;
    var pos: usize = 19;
    if (pos < raw.len and raw[pos] == '.') {
        pos += 1;
        while (pos < raw.len and std.ascii.isDigit(raw[pos])) : (pos += 1) {}
    }
    var offset: i64 = 0;
    const zone = raw[pos..];
    if (zone.len == 6 and (zone[0] == '+' or zone[0] == '-') and zone[3] == ':') {
        const oh = std.fmt.parseUnsigned(u8, zone[1..3], 10) catch return null;
        const om = std.fmt.parseUnsigned(u8, zone[4..6], 10) catch return null;
        offset = @as(i64, oh) * 3600 + @as(i64, om) * 60;
        if (zone[0] == '-') offset = -offset;
    }
    const y = @as(i64, year) - @intFromBool(month <= 2);
    const mo = @as(i64, month) + (if (month <= 2) @as(i64, 9) else -3);
    const days = 365 * y + @divFloor(y, 4) - @divFloor(y, 100) + @divFloor(y, 400) + @divFloor(153 * mo + 2, 5) + day - 719469;
    return days * 86400 + @as(i64, h) * 3600 + @as(i64, m) * 60 + sec - offset;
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
    const mins: u64 = @intCast(@divTrunc(remain, 60));
    const secs: u64 = @intCast(@mod(remain, 60));
    const lbl = if (s.language == .en)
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

fn toolApproval(f: *b.Frame, r: b.R, a: b.p.Approval, key: u64) !f32 {
    const c = f.c;
    const is_perm = isPermissionApproval(a.Method);
    const doc = try t.payload(c.temp(), a.Summary);
    const content = b.fallback(
        t.string(doc.args, &.{ "command", "cmd", "commandLine", "reason", "description", "summary", "path" }),
        b.fallback(doc.trailing, b.fallback(a.Summary, a.Method)),
    );
    const scopes = if (is_perm) try extractPermissionScopes(c.temp(), doc.args) else &.{};
    const edit_files = try diffs.stepFiles(c.temp(), .{ .Kind = "tool", .Title = a.Method, .Text = a.Summary }, t.string(doc.args, &.{ "file_path", "path" }));
    const expiry = try formatExpiry(c.temp(), f.s, a.ExpiresAt, f.s.now_unix);

    var lines = try wrapped(c, content, r.w - 44, 12, .regular, !is_perm);
    defer lines.deinit();

    const scope_h: f32 = if (scopes.len > 0) 28 else 0;
    const box_y = r.y + 40 + scope_h;
    const box_h = if (edit_files.len == 0) lines.metrics.height / c.scale + 18 else 0;
    var body_bottom = box_y + box_h;

    // Reserve exact height matching paintInlineDiffForPath (header 34 + lines*22 + pad) to prevent overflow.
    var diff_h: f32 = 0;
    if (edit_files.len > 0) {
        const first = edit_files[0];
        const line_count = @min(std.mem.count(u8, first.diff, "\n") + 1, 12);
        diff_h = 20 + @as(f32, @floatFromInt(line_count)) * 22 + 48;
        body_bottom = box_y + diff_h;
    }

    const card_first = c.scene.items.items.len;
    const h = body_bottom - r.y + 49;
    const card = rect(r.x, r.y, r.w, h);
    try approvalGlass(c, card, 14, b.ui.theme.withAlpha(c.palette.warning, if (is_perm) 0.42 else 0.45));

    // Header icon + title + expiry countdown + method badge (Go: KeyRound 15px for perm, ShieldAlert 16px for tool)
    if (is_perm) {
        try c.icon(.key_round, rect(r.x + 12, r.y + 11.5, 15, 15), c.palette.warning);
    } else {
        try c.icon(.shield_alert, rect(r.x + 12, r.y + 11, 16, 16), c.palette.warning);
    }

    var badge_edge = r.right() - 12;
    if (a.Method.len > 0) {
        const badge_w = @min(r.w * 0.36, try b.textWidth(c, a.Method, 11, .regular) + 16);
        try b.w.badge(c, rect(badge_edge - badge_w, r.y + 9, badge_w, 20), a.Method, if (is_perm) .accent else .warning);
        badge_edge -= badge_w + 6;
    }
    if (expiry) |exp| {
        const ew = @min(r.w * 0.28, try b.textWidth(c, exp.label, 10.5, .medium) + 14);
        if (badge_edge - ew > r.x + 130) {
            try b.w.badge(c, rect(badge_edge - ew, r.y + 9, ew, 20), exp.label, exp.tone);
            badge_edge -= ew + 6;
        }
    }

    const heading = if (is_perm) f.s.tr("Permission request", "权限请求") else f.s.tr("Approval required", "请求批准执行");
    try c.labelWeight(rect(r.x + 36, r.y, @max(0, badge_edge - r.x - 40), 38), heading, 14, .semibold, c.palette.text, false);

    // Permission scope pills
    if (scopes.len > 0) {
        var sx = r.x + 12;
        for (scopes) |sc| {
            const sw = @min(r.right() - sx - 12, 16 + try b.textWidth(c, sc, 11, .medium));
            if (sw < 24) break;
            try b.w.badge(c, rect(sx, r.y + 39, sw, 20), sc, .info);
            sx += sw + 6;
        }
    }

    // Body: either colored inline diff preview or bordered command/description box
    if (edit_files.len > 0) {
        const first = edit_files[0];
        try c.labelStyled(rect(r.x + 14, box_y, r.w - 28, 18), b.fallback(first.path, f.s.tr("File edit", "文件修改")), .{ .px = 11.5, .mono = true, .color = c.palette.text_muted });
        const painted_diff_h = try diffs.paintInlineDiffForPath(f, b.keyId(key, "diff"), rect(r.x + 12, box_y + 20, r.w - 24, 0), first.path, first.diff, 12);
        body_bottom = box_y + 20 + painted_diff_h;
        // Adjust painted card backdrop rect height to match actual rendered diff height without clipping buttons.
        const actual_h = body_bottom - r.y + 49;
        if (@abs(actual_h - h) > 0.5 and card_first < c.scene.items.items.len) {
            const dh_px = (actual_h - h) * c.scale;
            for (c.scene.items.items[card_first..@min(card_first + 8, c.scene.items.items.len)]) |*it| {
                if (@abs(it.i.rect[3] - h * c.scale) < 4 * c.scale) it.i.rect[3] += dh_px;
            }
        }
    } else {
        const box = rect(r.x + 12, box_y, r.w - 24, box_h);
        try c.border(box, 8, c.palette.code_bg, c.palette.code_border, 1);
        try lines.emitGlyphs(c.scene, (box.x + 10) * c.scale, (box.y + 9) * c.scale, c.palette.text);
        body_bottom = box.bottom();
    }

    // Action buttons (Go parity): [Check] Allow once (SendGrad h=30) + [ShieldCheck] Allow for session + right-aligned soft-danger [X] Decline
    const btn_y = body_bottom + 8;
    const btn_h: f32 = if (is_perm) 28 else 30;
    var bx = r.x + 12;
    const allow_lbl = if (is_perm) f.s.tr("Allow for turn", "本轮允许") else f.s.tr("Allow once", "允许一次");
    const approve_w = @min(r.w * 0.42, 34 + try b.textWidth(c, allow_lbl, 12, b.weight(600)));
    if ((try b.w.button(c, b.keyId(key, "submit"), rect(bx, btn_y, approve_w, btn_h), .{ .label = allow_lbl, .leading = .check, .variant = .primary })).clicked) try decision(f, a, "accept");
    bx += approve_w + 6;

    const decline_lbl = f.s.tr("Decline", "拒绝");
    const decline_w = @min(r.w * 0.30, 34 + try b.textWidth(c, decline_lbl, 12, b.weight(560)));
    const decline_r = rect(r.right() - 12 - decline_w, btn_y, decline_w, btn_h);

    const session_lbl = f.s.tr("Allow for session", "本会话允许");
    const session_w = @min(@max(0, decline_r.x - bx - 8), 34 + try b.textWidth(c, session_lbl, 12, b.weight(560)));
    if (session_w >= 80) {
        if ((try b.w.button(c, b.keyId(key, "session"), rect(bx, btn_y, session_w, btn_h), .{ .label = session_lbl, .leading = .shield_check, .variant = .secondary })).clicked) try decision(f, a, "acceptForSession");
    }
    // Right-aligned soft-danger Decline button matching Go runtime_events.go:1716
    const dec_hit = try c.control(b.keyId(key, "decline"), decline_r, true);
    const dec_bg = b.ui.theme.withAlpha(c.palette.danger, if (dec_hit.pressed) 0.24 else if (dec_hit.hovered) 0.18 else 0.12);
    const dec_rim = if (dec_hit.focused and c.focus_visible) c.palette.focus else b.ui.theme.withAlpha(c.palette.danger, if (dec_hit.hovered) 0.52 else 0.38);
    try c.border(decline_r, 8, dec_bg, dec_rim, 1);
    try c.icon(.x, rect(decline_r.x + 9, decline_r.y + (btn_h - 13) / 2, 13, 13), c.palette.danger);
    try c.labelWeight(rect(decline_r.x + 25, decline_r.y, @max(0, decline_r.w - 32), btn_h), decline_lbl, 12, b.weight(560), c.palette.danger, false);
    if (dec_hit.clicked) try decision(f, a, "decline");
    return body_bottom - r.y + 49;
}

fn choiceHeight(f: *b.Frame, width: f32, label: []const u8, description: []const u8, recommended: bool) !f32 {
    const c = f.c;
    const badge_label = f.s.tr("Recommended", "推荐");
    const badge_w = if (recommended) 14 + try b.textWidth(c, badge_label, 11, .regular) else 0;
    var title = try wrapped(c, label, width - 48 - badge_w, 13, .medium, false);
    defer title.deinit();
    var desc = try wrapped(c, description, width - 42, 12, .regular, false);
    defer desc.deinit();
    const th = title.metrics.height / c.scale;
    const dh = if (description.len > 0) desc.metrics.height / c.scale + 3 else 0;
    return @max(34, th + dh + 14);
}

fn choice(f: *b.Frame, r: b.R, key: u64, label: []const u8, description: []const u8, recommended: bool, is_multi: bool, selected: bool) !struct { height: f32, clicked: bool } {
    const c = f.c;
    const badge_label = f.s.tr("Recommended", "推荐");
    const badge_w = if (recommended) 14 + try b.textWidth(c, badge_label, 11, .regular) else 0;
    var title = try wrapped(c, label, r.w - 48 - badge_w, 13, .medium, false);
    defer title.deinit();
    var desc = try wrapped(c, description, r.w - 42, 12, .regular, false);
    defer desc.deinit();
    const th = title.metrics.height / c.scale;
    const dh = if (description.len > 0) desc.metrics.height / c.scale + 3 else 0;
    const h = @max(34, th + dh + 14);
    const row = rect(r.x, r.y, r.w, h);
    const v = try c.control(key, row, true);
    const p = c.palette;
    const row_bg = if (v.pressed) p.surface_pressed else if (selected) p.accent_surface else if (v.hovered) b.ui.glass.glassHoverBg(p) else b.ui.glass.glassControlBg(p, false);
    const row_bd = if (v.focused and c.focus_visible) p.focus else if (selected) b.ui.theme.withAlpha(p.accent, 0.55) else if (v.hovered) b.ui.glass.glassHoverBorder(p) else b.ui.glass.glassCardBorder(p);
    try c.border(row, 8, row_bg, row_bd, 1);
    const mark = rect(r.x + 10, r.y + 7 + (th - 15) / 2, 15, 15);
    if (selected and is_multi) {
        const mq = c.pixels(mark);
        try c.scene.linearOklab(mq, 4 * c.scale, .{ mq[0], mq[1], mq[0] + mq[2], mq[1] + mq[3] }, &.{
            .{ .at = 0, .color = p.send_grad[0] },
            .{ .at = 1, .color = p.send_grad[1] },
        });
        try c.icon(.check, mark.inset(.all(2.5)), b.ui.theme.hex(0xffffff));
    } else {
        try c.border(mark, if (is_multi) 4 else 7.5, @splat(0), if (selected) p.accent_fill else p.icon_muted, 1.4);
        if (selected) try c.box(mark.inset(.all(3.75)), 4, p.accent_fill);
    }
    try title.emitGlyphs(c.scene, (r.x + 33) * c.scale, (r.y + 7) * c.scale, p.text);
    if (description.len > 0) try desc.emitGlyphs(c.scene, (r.x + 33) * c.scale, (r.y + 10 + th) * c.scale, p.text_muted);
    if (recommended) try b.w.badge(c, rect(r.right() - badge_w - 8, r.y + 6, badge_w, 19), badge_label, .success);
    return .{ .height = h, .clicked = v.clicked };
}

// Match the credential editor used by settings. Secret answers only paint dots.
fn secretInput(c: *b.C, key: u64, r: b.R, editor: *Editor, placeholder: []const u8) !void {
    try c.region(key, r, true, .text);
    var had_interaction = false;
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
    try c.border(r, 8, b.ui.glass.glassControlBg(c.palette, c.hovered == key), if (focused) c.palette.accent else b.ui.glass.glassCardBorder(c.palette), 1);
    const inner = r.inset(.symmetric(9, 1));
    if (inner.isEmpty()) return;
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
    try c.scene.backdropGlassLens(q, radius * c.scale, lens);
    try c.border(r, radius, @splat(0), border, 1);
    try b.ui.glass.paintLiquidGlassBevel(c, r, radius, true);
    try b.ui.glass.paintFloatingDockTopCatchlight(c, r, radius, 1.0);
}

fn askAction(c: *b.C, key: u64, r: b.R, label: []const u8, icon: ?b.w.IconId, primary: bool, enabled: bool) !bool {
    const hit = try c.control(key, r, enabled);
    const p = c.palette;
    const fill = if (primary and enabled) p.primary_fill else b.ui.glass.glassControlBg(p, hit.hovered);
    const rim = if (hit.focused and c.focus_visible) p.focus else if (primary and enabled) fill else if (hit.hovered) b.ui.glass.glassHoverBorder(p) else b.ui.glass.glassCardBorder(p);
    const ink = if (!enabled) p.text_subtle else if (primary) p.primary_fg else p.text;
    try c.border(r, 8, fill, rim, 1);
    var text_r = r.inset(.symmetric(11, 0));
    if (icon) |glyph| {
        const leading = glyph == .chevron_left;
        try c.icon(glyph, rect(if (leading) text_r.x else text_r.right() - 12, r.y + 8, 12, 12), ink);
        if (leading) text_r.x += 17;
        text_r.w -= 17;
    }
    try c.labelWeight(text_r, label, 12, b.weight(580), ink, true);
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

fn measureToolApproval(f: *b.Frame, width: f32, a: b.p.Approval) !f32 {
    const c = f.c;
    const is_perm = isPermissionApproval(a.Method);
    const doc = try t.payload(c.temp(), a.Summary);
    const content = b.fallback(
        t.string(doc.args, &.{ "command", "cmd", "commandLine", "reason", "description", "summary", "path" }),
        b.fallback(doc.trailing, b.fallback(a.Summary, a.Method)),
    );
    const scopes = if (is_perm) try extractPermissionScopes(c.temp(), doc.args) else &.{};
    const edit_files = try diffs.stepFiles(c.temp(), .{ .Kind = "tool", .Title = a.Method, .Text = a.Summary }, t.string(doc.args, &.{ "file_path", "path" }));
    var lines = try wrapped(c, content, @max(1, width - 44), 12, .regular, !is_perm);
    defer lines.deinit();
    const scope_h: f32 = if (scopes.len > 0) 28 else 0;
    const box_y: f32 = 40 + scope_h;
    const box_h = if (edit_files.len == 0) lines.metrics.height / c.scale + 18 else 0;
    var body_bottom = box_y + box_h;
    if (edit_files.len > 0) {
        const first = edit_files[0];
        const line_count = @min(std.mem.count(u8, first.diff, "\n") + 1, 12);
        const diff_h = 20 + @as(f32, @floatFromInt(line_count)) * 22 + 48;
        body_bottom = box_y + diff_h;
    }
    return body_bottom + 49;
}

fn measureQuestionsCard(f: *b.Frame, state: *AskState, card_w: f32, id: u64, key: u64, qs: []const Q, is_async: bool) !f32 {
    const c = f.c;
    const draft = try state.get(id, key);
    draft.active = @min(draft.active, qs.len - 1);
    const width = @max(1, card_w - 28);
    const step = draft.active;
    const q = qs[step];
    const qkey = b.keyId(key, try questionId(c.temp(), q, draft.active));
    const slot = try draft.answers.getOrPut(state.allocator, qkey);
    if (!slot.found_existing) slot.value_ptr.* = .{};
    const answer = slot.value_ptr;
    var question = try wrapped(c, b.fallback(q.question, q.header), width, 14.5, b.weight(620), false);
    defer question.deinit();
    const question_line_h = 14.5 * 1.4;
    const question_h = question_line_h * b.num(question.metrics.line_count);
    const last = step + 1 == qs.len;
    const primary_label = if (last) f.s.tr("Submit answer", "提交回答") else f.s.tr("Next", "下一题");
    const primary_w = 39 + try b.textWidth(c, primary_label, 12, b.weight(580));
    const skip_label = f.s.tr("Skip", "跳过");
    const skip_w = 22 + try b.textWidth(c, skip_label, 12, b.weight(580));
    const prev_label = f.s.tr("Previous", "上一题");
    const prev_w = if (step > 0) 39 + try b.textWidth(c, prev_label, 12, b.weight(580)) else 0;
    const wrap_footer = skip_w + primary_w + prev_w + (if (step > 0) @as(f32, 12) else 6) > width;
    const async_text = f.s.tr("Agent keeps running in the background — reply anytime or skip.", "Agent 正在后台继续执行，可随时回复或跳过。");
    var async_lines = try wrapped(c, if (is_async) async_text else "", width, 11.5, .regular, false);
    defer async_lines.deinit();
    const async_h = if (is_async) async_lines.metrics.height / c.scale + 9 else 0;
    var est_h: f32 = 12 + 24 + 9 + async_h;
    if (qs.len > 1) {
        const columns = @min(qs.len, @as(usize, @intFromFloat(@max(1, @floor((width + 5) / 82)))));
        est_h += 27 * b.num((qs.len + columns - 1) / columns);
    }
    est_h += question_h + 7;
    for (q.options orelse &.{}) |opt| {
        if (other(opt.label)) continue;
        const lbl = optionLabel(opt.label);
        est_h += try choiceHeight(f, width, lbl.text, opt.description, lbl.recommended) + 5;
    }
    if (customAllowed(q)) {
        est_h += try choiceHeight(f, width, f.s.tr("Other / custom answer", "其他 / 自定义回答"), "", false) + 5;
        if (answer.custom) est_h += 38;
    }
    est_h += 4 + 10 + 28 + 12;
    if (wrap_footer) est_h += 34;
    return est_h;
}

pub fn measureApproval(f: *b.Frame, state: *AskState, width: f32, a: b.p.Approval) !f32 {
    const qs = try questions(f.c.temp(), a.Summary);
    const id = b.keyId(b.id("ask"), a.ID);
    const key = b.keyId(id, a.Digest);
    if (qs.len == 0) return measureToolApproval(f, width, a);
    return measureQuestionsCard(f, state, width, id, key, qs, isNonblockingApproval(a));
}

pub fn measureAsyncEvent(f: *b.Frame, state: *AskState, width: f32, e: b.p.Entry) !f32 {
    const qs = try parseAsyncQuestions(f.c.temp(), e);
    if (qs.len == 0) return 0;
    const id = asyncDraftId(e);
    const key = b.keyId(id, e.Text);
    return measureQuestionsCard(f, state, width, id, key, qs, true);
}

pub fn paintApproval(f: *b.Frame, state: *AskState, r: b.R, a: b.p.Approval) !f32 {
    const c = f.c;
    const qs = try questions(c.temp(), a.Summary);
    const id = b.keyId(b.id("ask"), a.ID);
    const key = b.keyId(id, a.Digest);
    if (qs.len == 0) return toolApproval(f, r, a, key);
    const expiry = try formatExpiry(c.temp(), f.s, a.ExpiresAt, f.s.now_unix);
    const res = try paintQuestionsCard(f, state, r, id, key, qs, isNonblockingApproval(a), expiry, .{ .approval = a });
    return res.height;
}

pub fn paintAsyncEvent(f: *b.Frame, state: *AskState, r: b.R, e: b.p.Entry) !AsyncPaintResult {
    const c = f.c;
    const qs = try parseAsyncQuestions(c.temp(), e);
    if (qs.len == 0) return .{ .height = 0, .dismissed = false };
    const id = asyncDraftId(e);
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
    const draft = try state.get(id, key);
    draft.active = @min(draft.active, qs.len - 1);
    const x = r.x + 14;
    const width = @max(1, r.w - 28);
    var y = r.y + 12;
    const p = c.palette;
    var dismissed = false;

    // Pre-compute total card height so floating frosted glass renders cleanly beneath all content.
    const step = draft.active;
    const q = qs[step];
    const qkey = b.keyId(key, try questionId(c.temp(), q, draft.active));
    const slot = try draft.answers.getOrPut(state.allocator, qkey);
    if (!slot.found_existing) slot.value_ptr.* = .{};
    const answer = slot.value_ptr;
    var question = try wrapped(c, b.fallback(q.question, q.header), width, 14.5, b.weight(620), false);
    defer question.deinit();
    const question_line_h = 14.5 * 1.4;
    question.line_height = question_line_h * c.scale;
    const question_h = question_line_h * b.num(question.metrics.line_count);
    const last = step + 1 == qs.len;
    const primary_label = if (last) f.s.tr("Submit answer", "提交回答") else f.s.tr("Next", "下一题");
    const primary_w = 39 + try b.textWidth(c, primary_label, 12, b.weight(580));
    const skip_label = f.s.tr("Skip", "跳过");
    const skip_w = 22 + try b.textWidth(c, skip_label, 12, b.weight(580));
    const prev_label = f.s.tr("Previous", "上一题");
    const prev_w = if (step > 0) 39 + try b.textWidth(c, prev_label, 12, b.weight(580)) else 0;
    const wrap_footer = skip_w + primary_w + prev_w + (if (step > 0) @as(f32, 12) else 6) > width;
    const async_text = f.s.tr("Agent keeps running in the background — reply anytime or skip.", "Agent 正在后台继续执行，可随时回复或跳过。");
    var async_lines = try wrapped(c, if (is_async) async_text else "", width, 11.5, .regular, false);
    defer async_lines.deinit();
    const async_h = if (is_async) async_lines.metrics.height / c.scale + 9 else 0;
    var est_h: f32 = 12 + 24 + 9 + async_h;
    if (qs.len > 1) {
        const columns = @min(qs.len, @as(usize, @intFromFloat(@max(1, @floor((width + 5) / 82)))));
        est_h += 27 * b.num((qs.len + columns - 1) / columns);
    }
    est_h += question_h + 7;
    for (q.options orelse &.{}) |opt| {
        if (other(opt.label)) continue;
        const lbl = optionLabel(opt.label);
        est_h += try choiceHeight(f, width, lbl.text, opt.description, lbl.recommended) + 5;
    }
    if (customAllowed(q)) {
        est_h += try choiceHeight(f, width, f.s.tr("Other / custom answer", "其他 / 自定义回答"), "", false) + 5;
        if (answer.custom) est_h += 38;
    }
    est_h += 4 + 10 + 28 + 12;
    if (wrap_footer) est_h += 34;
    const card = rect(r.x, r.y, r.w, est_h);
    try approvalGlass(c, card, 14, b.ui.glass.floatingDockGlassBorder(p));
    try c.box(rect(x, y, 24, 24), 6, p.accent_surface);
    try c.icon(.circle_help, rect(x + 5, y + 5, 14, 14), p.accent);
    var right_edge = x + width;
    if (qs.len > 1) {
        const count = try std.fmt.allocPrint(c.temp(), "{d} / {d}", .{ step + 1, qs.len });
        var digits = try c.text.layoutLines(c.temp(), count, .{ .px = 11.5 * c.scale, .weight = b.weight(550), .tnum = true }, 0, .none, false);
        defer digits.deinit();
        right_edge -= digits.metrics.width / c.scale;
        try digits.emitGlyphs(c.scene, right_edge * c.scale, (y + 12) * c.scale - digits.line_height / 2, p.text_muted);
        right_edge -= 7;
    }
    if (expiry) |exp| {
        const ew = @min(width * 0.28, try b.textWidth(c, exp.label, 10.5, .medium) + 14);
        if (right_edge - ew > x + 140) {
            try b.w.badge(c, rect(right_edge - ew, y + 2, ew, 20), exp.label, exp.tone);
            right_edge -= ew + 6;
        }
    }
    if (is_async) {
        const async_lbl = f.s.tr("Non-blocking", "后台继续运行");
        const aw = @min(width * 0.28, try b.textWidth(c, async_lbl, 10.5, .medium) + 14);
        if (right_edge - aw > x + 130) {
            try b.w.badge(c, rect(right_edge - aw, y + 2, aw, 20), async_lbl, .info);
            right_edge -= aw + 6;
        }
    }
    const ask_title = if (is_async) f.s.tr("Async question", "异步提问") else f.s.tr("Input requested", "需要你的输入");
    try c.labelWeight(rect(x + 31, y, @max(0, right_edge - x - 31), 24), ask_title, 13, b.weight(620), p.text, false);
    y += 24 + 9;
    if (is_async) {
        try async_lines.emitGlyphs(c.scene, x * c.scale, y * c.scale, p.text_muted);
        y += async_h;
    }
    if (qs.len > 1) {
        const columns = @min(qs.len, @as(usize, @intFromFloat(@max(1, @floor((width + 5) / 82)))));
        const tw = (width + 5) / b.num(columns) - 5;
        for (qs, 0..) |item, i| {
            const tab = rect(x + b.num(i % columns) * (tw + 5), y + b.num(i / columns) * 27, tw, 23);
            const v = try c.control(b.w.childId(b.keyId(key, "tab"), i), tab, true);
            if (v.clicked) {
                draft.active = i;
                c.requestFrame();
            }
            const is_active = draft.active == i;
            const tab_bg = if (is_active) p.accent_surface else b.ui.glass.glassControlBg(p, v.hovered);
            const tab_bd = if (v.focused and c.focus_visible) p.focus else if (is_active) b.ui.theme.withAlpha(p.accent, 0.65) else if (v.hovered) b.ui.glass.glassHoverBorder(p) else b.ui.glass.glassCardBorder(p);
            try c.border(tab, 11.5, tab_bg, tab_bd, 1);
            const qid = try questionId(c.temp(), item, i);
            const is_ans = answered(draft, b.keyId(key, qid), item);
            if (is_ans) try c.box(rect(tab.x + 8, tab.y + 9, 5, 5), 2.5, p.success);
            const label = if (item.header.len > 0) item.header else try std.fmt.allocPrint(c.temp(), "{d}", .{i + 1});
            try c.labelWeight(tab.inset(.{ .left = if (is_ans) 17 else 10, .right = 8 }), label, 11.5, if (is_active) .medium else .regular, if (is_active) p.text else p.text_muted, false);
        }
        y += 27 * b.num((qs.len + columns - 1) / columns);
    }
    try question.emitGlyphs(c.scene, x * c.scale, y * c.scale + (question.line_height - question.metrics.ascent - question.metrics.descent) / 2, p.text);
    y += question_h + 7;
    const is_multi = multi(q);
    for (q.options orelse &.{}) |opt| {
        if (other(opt.label)) continue;
        const oid = b.keyId(qkey, opt.label);
        const label = optionLabel(opt.label);
        const row = try choice(f, rect(x, y, width, 0), oid, label.text, opt.description, label.recommended, is_multi, answer.selected.contains(oid));
        if (row.clicked) {
            if (!is_multi) {
                answer.selected.clearRetainingCapacity();
                answer.custom = false;
                if (answer.editor) |*ed| try ed.setText("");
            }
            if (!is_multi or !answer.selected.remove(oid)) try answer.selected.put(state.allocator, oid, {});
            c.requestFrame();
        }
        y += row.height + 5;
    }
    if (customAllowed(q)) {
        const input = b.keyId(qkey, "custom-input");
        const row = try choice(f, rect(x, y, width, 0), b.keyId(qkey, "custom-choice"), f.s.tr("Other / custom answer", "其他 / 自定义回答"), "", false, is_multi, answer.custom);
        if (row.clicked) {
            answer.custom = !answer.custom;
            if (answer.custom) {
                if (!is_multi) answer.selected.clearRetainingCapacity();
                c.layout.focused = input;
            }
            c.requestFrame();
        }
        y += row.height + 5;
        if (answer.custom) {
            if (answer.editor == null) answer.editor = try Editor.init(state.allocator, .{ .multiline = false });
            const field_rect = rect(x, y, width, 32);
            const placeholder = f.s.tr("Type your answer…", "输入你的回答…");
            if (q.secret or q.isSecret) {
                try secretInput(c, input, field_rect, &answer.editor.?, placeholder);
            } else {
                _ = try b.w.textInput(c, input, field_rect, &answer.editor.?, .{ .placeholder = placeholder });
            }
            y += 38;
        }
    }
    y += 4;
    try c.box(rect(x, y, width, 1), 0, p.border_subtle);
    y += 10;
    if (try askAction(c, b.keyId(key, "decline"), rect(x, y, skip_w, 28), skip_label, null, false, true)) {
        switch (mode) {
            .approval => |ap| try decision(f, ap, "decline"),
            .async_event => {
                state.forgetKey(id);
                dismissed = true;
            },
        }
    }
    if (wrap_footer) y += 34;
    const primary_x = x + width - primary_w;
    if (step > 0 and try askAction(c, b.keyId(key, "prev"), rect(primary_x - 6 - prev_w, y, prev_w, 28), prev_label, .chevron_left, false, true)) {
        draft.active = step - 1;
        c.requestFrame();
    }
    const action_key = if (last) b.keyId(key, "submit") else b.keyId(key, "next");
    if (try askAction(c, action_key, rect(primary_x, y, primary_w, 28), primary_label, if (last) .check else .chevron_right, true, !dismissed and answered(draft, qkey, q))) {
        if (last) {
            switch (mode) {
                .approval => |ap| try submit(f, ap, key, draft, qs),
                .async_event => {
                    const formatted = try formatAnswersText(c.temp(), qs, key, draft);
                    if (formatted.len > 0) {
                        try f.emit(.{ .answer_async_ask = .{
                            .thread_id = f.thread.ID,
                            .run_id = if (f.run) |run| run.ID else "",
                            .text = formatted,
                        } });
                    }
                    state.forgetKey(id);
                    dismissed = true;
                },
            }
        } else {
            draft.active = step + 1;
            c.requestFrame();
        }
    }
    return .{ .height = y + 28 + 12 - r.y, .dismissed = dismissed };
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
        .{ .ID = "ask", .Method = "item/tool/requestUserInput", .Summary = "{\"questions\":[{\"question\":\"Continue?\",\"options\":[{\"label\":\"Yes\"}]}]}" },
    }, 0..) |item, i| {
        try c.beginFrame(640, 480, 1, b.num(i + 1));
        _ = try paintApproval(&frame, &asks, rect(8, 8, 600, 0), item);
        try std.testing.expect(!c.needsFrame());
        try std.testing.expectEqual(@as(f64, 0), c.next_wake_at);
        _ = try c.finishFrame(false);
    }
}
