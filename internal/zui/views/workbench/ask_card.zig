//! One AskState per workbench. Drafts survive timeline virtualization and are
//! invalidated when an approval's digest changes. Actions borrow the frame arena.
const std = @import("std");
const b = @import("mod.zig");
const t = @import("tool_classify.zig");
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
        if (self.drafts.fetchRemove(b.keyId(b.id("ask"), id))) |removed| {
            var draft = removed.value;
            draft.deinit(self.allocator);
        }
    }
    pub fn retainPending(self: *AskState, approvals: []const b.p.Approval, pending: []const usize) void {
        var it = self.drafts.iterator();
        while (it.next()) |entry| {
            for (pending) |i| {
                const key = b.keyId(b.id("ask"), approvals[i].ID);
                if (key == entry.key_ptr.* and entry.value_ptr.digest == b.keyId(key, approvals[i].Digest)) break;
            } else {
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

fn other(label: []const u8) bool {
    return t.oneOf(t.trim(label), &.{ "Other", "Other...", "Other…", "Other (specify)", "其他", "其他…", "其他...", "其他 / 自定义回答" });
}

fn multi(q: Q) bool {
    return q.multi_select or q.multiSelect or q.is_multi_select or q.isMultiSelect;
}
fn customAllowed(q: Q) bool {
    const opts = q.options orelse &.{};
    for (opts) |opt| if (other(opt.label)) return true;
    return opts.len == 0 or (q.allow_custom orelse q.isOther orelse q.is_other orelse true);
}

fn questions(a: A, raw: []const u8) ![]const Q {
    if (!b.contains(raw, "\"questions\"")) return &.{};
    const Body = struct { questions: ?[]const Q = null };
    const value = std.json.parseFromSliceLeaky(Body, a, raw, b.p.parse_options) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return &.{},
    };
    return value.questions orelse &.{};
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
        const answer = draft.answers.getPtr(qkey) orelse return;
        var values: std.ArrayList([]const u8) = .empty;
        for (q.options orelse &.{}) |opt| {
            if (!other(opt.label) and answer.selected.contains(b.keyId(qkey, opt.label))) try values.append(alloc, opt.label);
        }
        if (answer.text().len > 0) try values.append(alloc, answer.text());
        if (values.items.len == 0) return;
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

fn toolApproval(f: *b.Frame, r: b.R, a: b.p.Approval, key: u64) !f32 {
    const c = f.c;
    const doc = try t.payload(c.temp(), a.Summary);
    const content = b.fallback(t.string(doc.args, &.{ "command", "cmd", "commandLine", "description", "summary", "path" }), b.fallback(doc.trailing, b.fallback(a.Summary, a.Method)));
    var lines = try wrapped(c, content, r.w - 44, 12, .regular, true);
    defer lines.deinit();
    const box = rect(r.x + 12, r.y + 40, r.w - 24, lines.metrics.height / c.scale + 18);
    const h = box.bottom() - r.y + 49;
    try b.w.sectionCard(c, rect(r.x, r.y, r.w, h), .{ .radius = 12 });
    try b.thinking_orb.paintPhase(f, rect(r.x + 12, r.y + 10, 19, 19), f.thread_model.runtime, .approval, f.run != null);
    const badge_w = if (a.Method.len == 0) 0 else @min(r.w * 0.4, try b.textWidth(c, a.Method, 11, .regular) + 16);
    try c.labelWeight(rect(r.x + 40, r.y, r.w - 54 - badge_w, 38), f.s.tr("Approval required", "请求批准执行"), 14, .semibold, c.palette.text, false);
    if (badge_w > 0) try b.w.badge(c, rect(r.right() - 12 - badge_w, r.y + 9, badge_w, 20), a.Method, .warning);
    try c.border(box, 8, c.palette.code_bg, c.palette.code_border, 1);
    try lines.emitGlyphs(c.scene, (box.x + 10) * c.scale, (box.y + 9) * c.scale, c.palette.text);
    if ((try b.w.button(c, b.keyId(key, "submit"), rect(r.x + 12, box.bottom() + 8, 85, 30), .{ .label = f.s.tr("Approve", "批准"), .variant = .primary })).clicked) try decision(f, a, "accept");
    if ((try b.w.button(c, b.keyId(key, "decline"), rect(r.x + 103, box.bottom() + 8, 75, 30), .{ .label = f.s.tr("Deny", "拒绝"), .variant = .ghost })).clicked) try decision(f, a, "decline");
    return h;
}

fn choice(f: *b.Frame, r: b.R, key: u64, label: []const u8, description: []const u8, recommended: bool, is_multi: bool, selected: bool) !struct { height: f32, clicked: bool } {
    const c = f.c;
    const badge_label = f.s.tr("Recommended", "推荐");
    const badge_w = if (recommended) 14 + try b.textWidth(c, badge_label, 11, .regular) else 0;
    var title = try wrapped(c, label, r.w - 48 - badge_w, 13, .semibold, false);
    defer title.deinit();
    var desc = try wrapped(c, description, r.w - 42, 12, .regular, false);
    defer desc.deinit();
    const th = title.metrics.height / c.scale;
    const dh = if (description.len > 0) desc.metrics.height / c.scale + 3 else 0;
    const h = @max(34, th + dh + 14);
    const row = rect(r.x, r.y, r.w, h);
    const v = try c.control(key, row, true);
    const p = c.palette;
    try c.border(row, 9, if (v.pressed) p.surface_pressed else if (selected) p.accent_surface else if (v.hovered) p.surface_hover else p.surface, if (v.focused and c.focus_visible) p.focus else if (selected) p.accent else p.border, 1);
    const mark = rect(r.x + 10, r.y + 7 + (th - 14) / 2, 14, 14);
    try c.border(mark, if (is_multi) 4 else 7, if (selected and is_multi) p.accent_fill else @splat(0), if (selected) p.accent_fill else p.icon_muted, 1.4);
    if (selected) {
        if (is_multi) try c.icon(.check, mark.inset(.all(2)), p.accent_fg) else try c.box(mark.inset(.all(3.5)), 4, p.accent_fill);
    }
    try title.emitGlyphs(c.scene, (r.x + 33) * c.scale, (r.y + 7) * c.scale, p.text);
    if (description.len > 0) try desc.emitGlyphs(c.scene, (r.x + 33) * c.scale, (r.y + 10 + th) * c.scale, p.text_muted);
    if (recommended) try b.w.badge(c, rect(r.right() - badge_w - 8, r.y + 6, badge_w, 19), badge_label, .success);
    return .{ .height = h, .clicked = v.clicked };
}

// Match the credential editor used by settings. Secret answers only paint dots.
fn secretInput(c: *b.C, key: u64, r: b.R, editor: *Editor, placeholder: []const u8) !void {
    try c.region(key, r, true, .text);
    for (c.events.items) |event| if (event.target == key) switch (event.input) {
        .down => editor.moveDocEnd(false),
        .text => |bytes| if (editor.composition() == null) {
            try editor.insertText(bytes);
        },
        .preedit => |ime| try editor.imeUpdate(ime.bytes, ime.caret),
        .commit => |bytes| try editor.imeCommit(bytes),
        .blur, .cancel_ime => editor.imeCancel(),
        .key => |k| switch (k.code) {
            .a => if (k.mods.ctrl) {
                editor.selectAll();
            },
            .v => if (k.mods.ctrl) {
                const paste = if (c.clipboard) |cb| try cb.read(cb.context, c.a) else if (c.window) |window| try window.clipboardRead(c.a) else null;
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
        },
        else => {},
    };
    const focused = c.layout.focused == key;
    if (!focused) editor.imeCancel();
    try c.border(r, 8, c.palette.surface, if (focused) c.palette.focus else c.palette.border, 1);
    const inner = r.inset(.symmetric(9, 4));
    const count = try std.unicode.utf8CountCodepoints(editor.text());
    const before = try std.unicode.utf8CountCodepoints(editor.text()[0..editor.caret]);
    const capacity: usize = @intFromFloat(@max(0, (inner.w - 2) / 9));
    const offset = if (focused) before -| capacity else 0;
    if (count == 0) try c.label(inner, placeholder, 13, c.palette.text_subtle, false);
    for (0..@min(capacity, count - offset)) |i| try c.box(rect(inner.x + 2 + b.num(i) * 9, r.y + r.h / 2 - 2.5, 5, 5), 2.5, c.palette.text);
    if (focused) {
        const caret = rect(inner.x + b.num(before - offset) * 9, r.y + 7, 1, r.h - 14);
        try c.box(caret, 0, c.palette.accent);
        c.caret_screen_rect = c.pixels(caret);
    }
}

pub fn paintApproval(f: *b.Frame, state: *AskState, r: b.R, a: b.p.Approval) !f32 {
    const c = f.c;
    const qs = try questions(c.temp(), a.Summary);
    const id = b.keyId(b.id("ask"), a.ID);
    const key = b.keyId(id, a.Digest);
    if (qs.len == 0) return toolApproval(f, r, a, key);
    const draft = try state.get(id, key);
    draft.active = @min(draft.active, qs.len - 1);
    const x = r.x + 12;
    const width = @max(1, r.w - 24);
    var y = r.y;
    const p = c.palette;
    try b.thinking_orb.paintPhase(f, rect(x, y + 10, 19, 19), f.thread_model.runtime, .confirm, f.run != null);
    try c.labelWeight(rect(x + 28, y, width - 83, 38), f.s.tr("Question from the agent", "智能体的提问"), 14, .semibold, p.text, false);
    const count = try std.fmt.allocPrint(c.temp(), "{d} / {d}", .{ draft.active + 1, qs.len });
    try b.w.badge(c, rect(r.right() - 64, y + 9, 52, 20), count, .accent);
    y += 38;
    if (qs.len > 1) {
        const columns = @min(qs.len, @as(usize, @intFromFloat(@max(1, @floor((width + 5) / 82)))));
        const tw = (width + 5) / b.num(columns) - 5;
        for (qs, 0..) |q, i| {
            const tab = rect(x + b.num(i % columns) * (tw + 5), y + b.num(i / columns) * 27, tw, 23);
            const v = try c.control(b.w.childId(b.keyId(key, "tab"), i), tab, true);
            if (v.clicked) {
                draft.active = i;
                c.requestFrame();
            }
            try c.border(tab, 11, if (draft.active == i) p.accent_surface else p.surface, if (draft.active == i) p.accent else p.border_subtle, 1);
            const qid = try questionId(c.temp(), q, i);
            if (answered(draft, b.keyId(key, qid), q)) try c.box(rect(tab.x + 6, tab.y + 9, 5, 5), 3, p.success);
            const label = if (q.header.len > 0) q.header else try std.fmt.allocPrint(c.temp(), "{d}", .{i + 1});
            try c.label(tab.inset(.symmetric(11, 0)), label, 11, p.text, false);
        }
        y += 27 * b.num((qs.len + columns - 1) / columns);
    }
    const q = qs[draft.active];
    const qkey = b.keyId(key, try questionId(c.temp(), q, draft.active));
    const slot = try draft.answers.getOrPut(state.allocator, qkey);
    if (!slot.found_existing) slot.value_ptr.* = .{};
    const answer = slot.value_ptr;
    var question = try wrapped(c, b.fallback(q.question, q.header), width, 14, .semibold, false);
    defer question.deinit();
    try question.emitGlyphs(c.scene, x * c.scale, (y + 4) * c.scale, p.text);
    y += question.metrics.height / c.scale + 13;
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
    var footer_x = x;
    if (qs.len > 1) {
        const nav_width: f32 = if (width < 310) 56 else 72;
        if ((try b.w.button(c, b.keyId(key, "prev"), rect(x, y, nav_width, 30), .{ .label = f.s.tr("Back", "上一题"), .disabled = draft.active == 0 })).clicked) {
            draft.active -= 1;
            c.requestFrame();
        }
        if ((try b.w.button(c, b.keyId(key, "next"), rect(x + nav_width + 4, y, nav_width, 30), .{ .label = f.s.tr("Next", "下一题"), .disabled = draft.active + 1 >= qs.len })).clicked) {
            draft.active += 1;
            c.requestFrame();
        }
        footer_x += 2 * nav_width + 10;
        if (width < 360) {
            y += 36;
            footer_x = x;
        }
    }
    var ready = true;
    for (qs, 0..) |item, i| if (!answered(draft, b.keyId(key, try questionId(c.temp(), item, i)), item)) {
        ready = false;
        break;
    };
    const right = x + width;
    const submit_w = @min(108, width * 0.57);
    const deny_w = @min(67, width - submit_w - 4);
    const sx = @max(footer_x, right - submit_w - deny_w - 5);
    if ((try b.w.button(c, b.keyId(key, "submit"), rect(sx, y, submit_w, 30), .{ .label = f.s.tr("Submit answer", "提交回答"), .variant = .primary, .disabled = !ready })).clicked) try submit(f, a, key, draft, qs);
    if ((try b.w.button(c, b.keyId(key, "decline"), rect(sx + submit_w + 4, y, deny_w, 30), .{ .label = f.s.tr("Skip", "跳过"), .variant = .ghost })).clicked) try decision(f, a, "decline");
    const height = y + 40 - r.y;
    try c.border(rect(r.x, r.y, r.w, height), 12, @splat(0), p.border, 1);
    return height;
}
