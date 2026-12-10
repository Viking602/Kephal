//! Message quote-annotations: right-click "Quote & Annotate", numbered message pin badges,
//! composer annotation strip, and automatic Markdown blockquote injection on send.
const std = @import("std");
const b = @import("mod.zig");
const w = b.w;
const rect = b.rect;
const Editor = b.core.editor_core.EditorCore;
const A = std.mem.Allocator;

pub const Annotation = struct {
    id: u64,
    entry_id: []u8,
    entry_key: u64,
    quote_text: []u8,
    note: []u8,
    list_editor: ?Editor = null,
    anchor_x: f32 = 8,
    anchor_y: f32 = 6,

    pub fn deinit(self: *Annotation, a: A) void {
        if (self.list_editor) |*editor| editor.deinit();
        a.free(self.entry_id);
        a.free(self.quote_text);
        a.free(self.note);
    }
};

pub const AnnotationState = struct {
    items: std.ArrayList(Annotation) = .empty,
    next_id: u64 = 1,
    active_pin_id: ?u64 = null,
    note_editor: ?Editor = null,
    quotes_open: bool = false,
    quote_list: ?b.core.virtual_list.VirtualList = null,
    remove_quote: ?u64 = null,
    context_open: bool = false,
    context_anchor: b.R = .{},
    context_entry_id: std.ArrayList(u8) = .empty,
    context_entry_key: u64 = 0,
    context_quote: std.ArrayList(u8) = .empty,
    context_rel_x: f32 = 8,
    context_rel_y: f32 = 6,

    pub fn deinit(self: *AnnotationState, a: A) void {
        self.clear(a);
        self.items.deinit(a);
        if (self.quote_list) |*list| list.deinit();
        if (self.note_editor) |*ed| ed.deinit();
        self.context_entry_id.deinit(a);
        self.context_quote.deinit(a);
        self.* = .{};
    }

    pub fn clear(self: *AnnotationState, a: A) void {
        for (self.items.items) |*item| item.deinit(a);
        self.items.clearRetainingCapacity();
        self.active_pin_id = null;
        self.quotes_open = false;
        self.remove_quote = null;
        if (self.quote_list) |*list| list.scrollTo(0);
    }

    pub fn add(self: *AnnotationState, a: A, entry_id: []const u8, entry_key: u64, quote: []const u8, note: []const u8, anchor_x: f32, anchor_y: f32) !u64 {
        const trimmed = std.mem.trim(u8, quote, " \t\r\n");
        if (trimmed.len == 0) return 0;
        var px = @max(4, anchor_x);
        const py = @max(4, anchor_y);
        for (self.items.items) |existing| {
            if (existing.entry_key == entry_key and @abs(px - existing.anchor_x) < 22 and @abs(py - existing.anchor_y) < 22) {
                px = existing.anchor_x + 24;
            }
        }
        const id = self.next_id;
        self.next_id += 1;
        const eid = try a.dupe(u8, entry_id);
        errdefer a.free(eid);
        const qt = try a.dupe(u8, trimmed);
        errdefer a.free(qt);
        const nt = try a.dupe(u8, std.mem.trim(u8, note, " \t\r\n"));
        errdefer a.free(nt);
        try self.items.append(a, .{
            .id = id,
            .entry_id = eid,
            .entry_key = entry_key,
            .quote_text = qt,
            .note = nt,
            .anchor_x = px,
            .anchor_y = py,
        });
        return id;
    }

    pub fn remove(self: *AnnotationState, a: A, id: u64) bool {
        for (self.items.items, 0..) |*item, i| {
            if (item.id == id) {
                item.deinit(a);
                _ = self.items.orderedRemove(i);
                if (self.active_pin_id == id) self.active_pin_id = null;
                if (self.items.items.len == 0) self.quotes_open = false;
                return true;
            }
        }
        return false;
    }

    pub fn updateNote(self: *AnnotationState, a: A, id: u64, note: []const u8) !void {
        for (self.items.items) |*item| {
            if (item.id == id) {
                const next = try a.dupe(u8, note);
                a.free(item.note);
                item.note = next;
                return;
            }
        }
    }

    pub fn openContext(self: *AnnotationState, a: A, pt: b.Point, row_rect: b.R, entry_id: []const u8, entry_key: u64, quote: []const u8) !void {
        const trimmed = std.mem.trim(u8, quote, " \t\r\n");
        if (trimmed.len == 0) return;
        self.context_entry_id.clearRetainingCapacity();
        try self.context_entry_id.appendSlice(a, entry_id);
        self.context_quote.clearRetainingCapacity();
        const max_len = @min(trimmed.len, 600);
        var valid_len = max_len;
        while (valid_len > 0 and valid_len < trimmed.len and (trimmed[valid_len] & 0xc0) == 0x80) valid_len -= 1;
        try self.context_quote.appendSlice(a, trimmed[0..valid_len]);
        self.context_entry_key = entry_key;
        self.context_anchor = rect(pt.x, pt.y, 1, 1);
        self.context_rel_x = @max(4, pt.x - row_rect.x);
        self.context_rel_y = @max(4, pt.y - row_rect.y);
        self.context_open = true;
    }
};

fn appendBlockquote(a: A, out: *std.ArrayList(u8), quote: []const u8) !void {
    const trimmed = std.mem.trim(u8, quote, " \t\r\n");
    var lines = std.mem.splitScalar(u8, trimmed, '\n');
    var first = true;
    while (lines.next()) |line| {
        if (!first) try out.append(a, '\n');
        first = false;
        try out.appendSlice(a, "> ");
        try out.appendSlice(a, std.mem.trimEnd(u8, line, "\r"));
    }
}

/// Formats quote annotations as Markdown blockquotes prepended to the outgoing prompt.
pub fn formatForPrompt(a: A, annotations: []const Annotation, draft_text: []const u8) ![]const u8 {
    const body = std.mem.trim(u8, draft_text, " \t\r\n");
    if (annotations.len == 0) return try a.dupe(u8, body);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    if (annotations.len == 1) {
        try appendBlockquote(a, &out, annotations[0].quote_text);
        const note = std.mem.trim(u8, annotations[0].note, " \t\r\n");
        if (note.len > 0) {
            try out.append(a, '\n');
            try out.appendSlice(a, note);
        }
    } else {
        for (annotations, 0..) |ann, i| {
            if (i > 0) try out.appendSlice(a, "\n\n");
            var hbuf: [24]u8 = undefined;
            const header = std.fmt.bufPrint(&hbuf, "[{d}]\n", .{i + 1}) catch "";
            try out.appendSlice(a, header);
            try appendBlockquote(a, &out, ann.quote_text);
            const note = std.mem.trim(u8, ann.note, " \t\r\n");
            if (note.len > 0) {
                try out.append(a, '\n');
                try out.appendSlice(a, note);
            }
        }
    }
    if (body.len > 0) {
        if (out.items.len > 0) try out.appendSlice(a, "\n\n");
        try out.appendSlice(a, body);
    }
    return try out.toOwnedSlice(a);
}

/// Paints numbered pin badges for annotations attached to `entry_key`, plus active pin editor popover.
pub fn paintMessagePins(f: *b.Frame, entry_key: u64, row_rect: b.R) !void {
    const c = f.c;
    const st = &f.s.timeline.annotations;
    if (st.items.items.len == 0) return;

    const pin_blue = b.ui.theme.hex(0x0A84FF);
    const pin_blue_hover = b.ui.theme.hex(0x0070E0);

    var remove_id: ?u64 = null;
    for (st.items.items, 0..) |ann, idx| {
        if (ann.entry_key != entry_key) continue;
        const px = row_rect.x + (if (row_rect.w > 32) std.math.clamp(ann.anchor_x, 6, row_rect.w - 26) else ann.anchor_x);
        const py = row_rect.y + (if (row_rect.h > 28) std.math.clamp(ann.anchor_y, 0, row_rect.h - 24) else ann.anchor_y);
        const pin_r = rect(px, py, 22, 22);
        const pin_key = b.keyId(b.id("ann.pin"), std.mem.asBytes(&ann.id));
        const hit = try c.control(pin_key, pin_r, true);
        const is_open = st.active_pin_id == ann.id;
        const raised = hit.hovered or is_open;
        const q = c.pixels(pin_r);
        var shadow = q;
        shadow[1] += c.scale * (if (raised) @as(f32, 4) else 2);
        try c.scene.shadow(shadow, 11 * c.scale, b.ui.theme.withAlpha(pin_blue, if (raised) 0.48 else 0.35), c.scale * (if (raised) @as(f32, 6) else 4), q, false);
        c.scene.items.items[c.scene.items.items.len - 1].i.radii[3] = 3 * c.scale;
        c.scene.items.items[c.scene.items.items.len - 1].i.inner[3] = 3 * c.scale;
        try numberedPin(c, pin_r, 3, if (raised) pin_blue_hover else pin_blue, idx + 1, 11);
        const num_lbl = try std.fmt.allocPrint(c.temp(), "{d}", .{idx + 1});
        if (hit.clicked) {
            if (is_open) {
                st.active_pin_id = null;
            } else {
                st.active_pin_id = ann.id;
                if (st.note_editor == null) st.note_editor = try Editor.init(f.s.allocator, .{ .multiline = false });
                try st.note_editor.?.setText(ann.note);
            }
            c.requestFrame();
        }
        if (is_open) {
            const pop = w.placePopover(c.viewport, pin_r, 300, 128);
            try c.pushOverlay(null, false);
            defer c.popOverlay();
            try b.ui.glass.paintOverlayGlass(c, pop, 12, .popover);
            try c.box(rect(pop.x + 10, pop.y + 10, 18, 18), 9, pin_blue);
            try c.labelWeight(rect(pop.x + 10, pop.y + 10, 18, 18), num_lbl, 10, .bold, .{ 1, 1, 1, 1 }, true);
            try c.labelWeight(rect(pop.x + 34, pop.y + 9, pop.w - 110, 20), f.s.tr("Annotation", "引用批注"), 12, .semibold, c.palette.text, false);
            const rm = try w.button(c, b.keyId(pin_key, "rm"), rect(pop.right() - 68, pop.y + 7, 58, 24), .{ .label = f.s.tr("Remove", "移除"), .variant = .ghost });
            if (rm.clicked) remove_id = ann.id;
            // Quote preview bar
            try c.box(rect(pop.x + 10, pop.y + 36, 2.5, 34), 1, pin_blue);
            try c.label(rect(pop.x + 18, pop.y + 36, pop.w - 28, 34), ann.quote_text, 11.5, c.palette.text_muted, false);
            if (st.note_editor == null) st.note_editor = try Editor.init(f.s.allocator, .{ .multiline = false });
            const ed = try w.textInput(c, b.keyId(pin_key, "note"), rect(pop.x + 10, pop.bottom() - 40, pop.w - 20, 30), &st.note_editor.?, .{
                .placeholder = f.s.tr("Add a note (optional)…", "添加批注说明（可选）…"),
            });
            if (ed.changed) try st.updateNote(f.s.allocator, ann.id, st.note_editor.?.text());
            if (ed.submitted) st.active_pin_id = null;
        }
    }
    if (remove_id) |rid| {
        _ = st.remove(f.s.allocator, rid);
        c.requestFrame();
    }
}

fn numberedPin(c: *b.C, r: b.R, tail: f32, color: w.Color, number: usize, px: f32) !void {
    try c.scene.box(c.pixels(r), r.h / 2 * c.scale, color);
    c.scene.items.items[c.scene.items.items.len - 1].i.radii[3] = tail * c.scale;
    const label = try std.fmt.allocPrint(c.temp(), "{d}", .{number});
    var digits = try c.text.layoutLines(c.temp(), label, .{ .px = px * c.scale, .weight = .bold, .tnum = true }, 0, .none, false);
    defer digits.deinit();
    try digits.emitGlyphs(c.scene, (r.x + r.w / 2) * c.scale - digits.metrics.width / 2, (r.y + r.h / 2) * c.scale - digits.line_height / 2, .{ 1, 1, 1, 1 });
}

pub fn settingsGlassTint(c: *b.C, light: f32, dark: f32) w.Color {
    const p = c.palette;
    const white = b.ui.theme.hex(0xFFFFFF);
    const base = if (p.dark) (if (p.surface[3] >= 200.0 / 255.0) p.surface else b.ui.theme.mix(p.panel_opaque, white, 0.06)) else if (p.surface_raised[3] >= 200.0 / 255.0) p.surface_raised else white;
    return b.ui.theme.withAlpha(base, b.ui.theme.glassTint(if (p.dark) dark else light, p.glass_level));
}

pub fn stripHeight(st: *const AnnotationState) f32 {
    return if (st.items.items.len > 0) 32 else 0;
}

fn quoteListRow(c: *b.C, index: usize, r: b.R) !void {
    const f = b.Frame.get(c);
    const st = &f.s.timeline.annotations;
    const ann = &st.items.items[index];
    const key = b.keyId(b.id("ann.list.item"), std.mem.asBytes(&ann.id));
    const blue = b.ui.theme.hex(0x0A84FF);
    const card = r.inset(.{ .right = 6, .bottom = if (index + 1 == st.items.items.len) 0 else 8 });
    try c.border(card, 10, settingsGlassTint(c, 0.56, 0.34), c.palette.border_subtle, 1);
    const inner = card.inset(.symmetric(10, 8));
    try numberedPin(c, rect(inner.x, inner.y, 18, 18), 2, blue, index + 1, 10);
    const preview = rect(inner.x + 25, inner.y, @max(1, inner.w - 52), 34);
    try c.box(rect(preview.x, preview.y, 2, preview.h), 0, b.ui.theme.withAlpha(blue, 0.75));
    const text_x = preview.x + 10;
    const text_w = @max(1, preview.w - 10);
    var lines = try c.text.layoutLines(c.temp(), ann.quote_text, .{ .px = 11.5 * c.scale }, text_w * c.scale, .word, false);
    defer lines.deinit();
    if (lines.lines.items.len > 0) {
        const first = lines.lines.items[0];
        try c.label(rect(text_x, preview.y, text_w, 16.33), ann.quote_text[first.from..first.to], 11.5, c.palette.text_muted, false);
        if (lines.lines.items.len > 1) {
            const second = lines.lines.items[1];
            const rest = if (lines.lines.items.len > 2) try std.mem.concat(c.temp(), u8, &.{ ann.quote_text[second.from..second.to], "…" }) else ann.quote_text[second.from..second.to];
            try c.label(rect(text_x, preview.y + 16.33, text_w, 16.33), rest, 11.5, c.palette.text_muted, false);
        }
    }
    const rm = rect(inner.right() - 20, inner.y, 20, 20);
    const remove = try c.control(b.keyId(key, "remove"), rm, true);
    if (remove.hovered) try c.box(rm, 6, c.palette.danger_surface);
    try c.icon(.x, rm.inset(.all(4.25)), if (remove.hovered) c.palette.danger else c.palette.text_subtle);
    if (remove.clicked) st.remove_quote = ann.id;
    if (ann.list_editor == null) ann.list_editor = try Editor.init(f.s.allocator, .{ .multiline = false });
    const ed = &ann.list_editor.?;
    if (!b.same(ed.text(), ann.note)) try ed.setText(ann.note);
    const input = try w.textInput(c, b.keyId(key, "note"), rect(inner.x, preview.bottom() + 6, inner.w, 26), ed, .{ .placeholder = f.s.tr("Add a note (optional)…", "添加批注说明（可选）…"), .font = .{ .px = 12 } });
    if (input.changed) {
        try st.updateNote(f.s.allocator, ann.id, ed.text());
        if (st.active_pin_id == ann.id and st.note_editor != null) try st.note_editor.?.setText(ed.text());
    }
}

const quote_row_height = 90;
fn quotePanelHeight(count: usize) f32 {
    return 50 + @min(260, b.num(count) * quote_row_height - 8);
}

fn paintQuotes(c: *b.C, r: b.R) !void {
    const f = b.Frame.get(c);
    const st = &f.s.timeline.annotations;
    const clear_text = f.s.tr("Clear all", "清空");
    const clear_w = 16 + try b.textWidth(c, clear_text, 11, b.weight(540));
    const clear_r = rect(r.right() - 12 - clear_w, r.y + 10, clear_w, 22);
    try c.icon(.message_square, rect(r.x + 12, r.y + 14.5, 13, 13), b.ui.theme.hex(0x0A84FF));
    const title = try std.fmt.allocPrint(c.temp(), "{s} ({d})", .{ f.s.tr("Quoted comments", "已添加的注释"), st.items.items.len });
    try c.labelWeight(rect(r.x + 31, r.y + 10, @max(0, clear_r.x - r.x - 37), 22), title, 12.5, b.weight(620), c.palette.text, false);
    const clear = try c.control(b.id("ann.strip.clear"), clear_r, true);
    if (clear.hovered) try c.box(clear_r, 6, c.palette.surface_hover);
    try c.labelWeight(clear_r, clear_text, 11, b.weight(540), c.palette.text_muted, true);
    if (clear.clicked) {
        st.clear(f.s.allocator);
        c.requestFrame();
        return;
    }
    if (st.quote_list == null) {
        st.quote_list = .init(f.s.allocator);
        st.quote_list.?.setEstimatedHeight(quote_row_height);
    }
    const list = &st.quote_list.?;
    try list.setItemCount(st.items.items.len);
    for (0..st.items.items.len) |i| list.updateItemHeight(i, if (i + 1 == st.items.items.len) quote_row_height - 8 else quote_row_height);
    try w.virtualListView(c, b.id("ann.list"), r.inset(.{ .top = 40, .left = 12, .right = 12, .bottom = 10 }), list, st.items.items.len, quoteListRow);
    if (st.remove_quote) |id| {
        _ = st.remove(f.s.allocator, id);
        st.remove_quote = null;
        c.requestFrame();
    }
}

pub fn paintComposerStrip(f: *b.Frame, r: b.R) !void {
    const c = f.c;
    const st = &f.s.timeline.annotations;
    if (st.items.items.len == 0 or r.isEmpty()) return;
    const n = st.items.items.len;
    const label = if (n == 1) f.s.tr("1 comment", "1 条注释") else if (f.s.language == .en) try std.fmt.allocPrint(c.temp(), "{d} comments", .{n}) else try std.fmt.allocPrint(c.temp(), "{d} 条注释", .{n});
    const width = 20 + 13 + 6 + try b.textWidth(c, label, 12, b.weight(560));
    const button = rect(r.x, r.y + (r.h - 28) / 2, @min(width, r.w), 28);
    const hit = try c.control(b.id("ann.strip.count"), button, true);
    if (hit.clicked) {
        st.quotes_open = !st.quotes_open;
        c.requestFrame();
    }
    const active = hit.hovered or st.quotes_open;
    if (!active) {
        var q = c.pixels(button);
        q[1] += c.scale;
        try c.scene.shadow(q, 10 * c.scale, b.ui.theme.withAlpha(c.palette.shadow, 0.35), 1.5 * c.scale, c.pixels(button), false);
    }
    try c.border(button, 10, if (active) c.palette.surface_hover else settingsGlassTint(c, 0.72, 0.42), if (active) b.ui.theme.withAlpha(c.palette.accent, 0.45) else c.palette.border, 1);
    try c.icon(.message_square, rect(button.x + 10, button.y + 7.5, 13, 13), if (active) c.palette.accent else c.palette.text_muted);
    try c.labelWeight(rect(button.x + 29, button.y, @max(0, button.w - 39), 28), label, 12, b.weight(560), c.palette.text, false);
    _ = try w.popover(c, b.id("ann.quotes.pop"), button, .{ .w = 364, .h = quotePanelHeight(n), .radius = 14 }, &st.quotes_open, paintQuotes);
}

test "quoted comment popup reserves the header and caps the scroll region at 260" {
    try std.testing.expectEqual(@as(f32, 132), quotePanelHeight(1));
    try std.testing.expectEqual(@as(f32, 310), quotePanelHeight(8));
}

/// Paints the message right-click context menu ("Quote & Annotate", "Copy").
pub fn paintContextMenu(f: *b.Frame) !void {
    const st = &f.s.timeline.annotations;
    const menu_id = b.id("chat.ann.menu");
    if (!st.context_open and !w.popoverMounted(f.c, menu_id)) return;
    const choice = try w.contextMenu(
        f.c,
        menu_id,
        st.context_anchor,
        &.{ f.s.tr("Quote & Annotate", "引用并批注"), f.s.tr("Copy", "复制") },
        std.math.maxInt(usize),
        &st.context_open,
    );
    if (!choice.changed) return;
    if (choice.index == 0) {
        _ = try st.add(
            f.s.allocator,
            st.context_entry_id.items,
            st.context_entry_key,
            st.context_quote.items,
            "",
            st.context_rel_x,
            st.context_rel_y,
        );
        _ = f.c.layout.setFocus(b.id("composer.editor"));
        f.c.requestFrame();
    } else if (choice.index == 1) {
        try f.emit(.{ .copy_text = try f.c.temp().dupe(u8, st.context_quote.items) });
    }
}
