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
    context_full_text: std.ArrayList(u8) = .empty,
    context_link: std.ArrayList(u8) = .empty,
    context_has_selection: bool = false,
    context_first_block_id: u64 = 0,
    context_last_block_id: u64 = 0,
    context_opened_serial: u64 = 0,
    context_rel_x: f32 = 8,
    context_rel_y: f32 = 6,
    sel_entry_id: std.ArrayList(u8) = .empty,
    sel_entry_key: u64 = 0,
    sel_row_rect: b.R = .{},
    sel_seen_serial: u64 = 0,
    dismissed_sel_revision: u64 = std.math.maxInt(u64),

    pub fn deinit(self: *AnnotationState, a: A) void {
        self.clear(a);
        self.items.deinit(a);
        if (self.quote_list) |*list| list.deinit();
        if (self.note_editor) |*ed| ed.deinit();
        self.context_entry_id.deinit(a);
        self.context_quote.deinit(a);
        self.context_full_text.deinit(a);
        self.context_link.deinit(a);
        self.sel_entry_id.deinit(a);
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

    pub fn recordSelectionOwner(self: *AnnotationState, a: A, serial: u64, entry_id: []const u8, entry_key: u64, row_rect: b.R) !void {
        self.sel_entry_id.clearRetainingCapacity();
        try self.sel_entry_id.appendSlice(a, entry_id);
        self.sel_entry_key = entry_key;
        self.sel_row_rect = row_rect;
        self.sel_seen_serial = serial;
    }

    pub fn openContext(
        self: *AnnotationState,
        a: A,
        serial: u64,
        pt: b.Point,
        row_rect: b.R,
        entry_id: []const u8,
        entry_key: u64,
        selected_text: []const u8,
        full_text: []const u8,
        link: []const u8,
        first_block_id: u64,
        last_block_id: u64,
    ) !void {
        const trimmed_sel = std.mem.trim(u8, selected_text, " \t\r\n");
        const trimmed_full = std.mem.trim(u8, full_text, " \t\r\n");
        if (trimmed_sel.len == 0 and trimmed_full.len == 0) return;
        self.context_entry_id.clearRetainingCapacity();
        try self.context_entry_id.appendSlice(a, entry_id);
        self.context_quote.clearRetainingCapacity();
        try self.context_quote.appendSlice(a, trimmed_sel);
        self.context_full_text.clearRetainingCapacity();
        try self.context_full_text.appendSlice(a, trimmed_full);
        self.context_link.clearRetainingCapacity();
        if (canOpenWithDefault(link)) try self.context_link.appendSlice(a, link);
        self.context_has_selection = trimmed_sel.len > 0;
        self.context_first_block_id = first_block_id;
        self.context_last_block_id = last_block_id;
        self.context_entry_key = entry_key;
        self.context_anchor = rect(pt.x, pt.y, 1, 1);
        self.context_rel_x = @max(4, pt.x - row_rect.x);
        self.context_rel_y = @max(4, pt.y - row_rect.y);
        self.context_opened_serial = serial;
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
            const trap = b.keyId(pin_key, "backdrop");
            var dismiss = false;
            for (c.events.items) |ev| {
                if ((ev.target == trap and (ev.input == .down or ev.input == .context)) or
                    (c.layout.focus_trap == trap and ev.input == .key and ev.input.key.code == .escape))
                {
                    dismiss = true;
                    break;
                }
            }
            if (dismiss) {
                st.active_pin_id = null;
                c.requestFrame();
            } else {
                var qlines = try c.text.layoutLines(c.temp(), ann.quote_text, .{ .px = 11.5 * c.scale }, 268 * c.scale, .word, false);
                defer qlines.deinit();
                const q_rows = @min(@as(usize, 3), @max(@as(usize, 1), qlines.lines.items.len));
                const q_lh: f32 = 11.5 * 1.42;
                const q_h: f32 = b.num(q_rows) * q_lh + 6;
                const pop_h: f32 = 36 + q_h + 12 + 30 + 12;
                const pop = w.placePopover(c.viewport, pin_r, 300, pop_h);
                try c.pushOverlay(trap, false);
                defer c.popOverlay();
                try c.region(trap, c.viewport, false, .default);
                try c.region(b.keyId(pin_key, "pop"), pop, false, .default);
                try b.ui.glass.paintOverlayGlass(c, pop, 12, .popover);
                try numberedPin(c, rect(pop.x + 10, pop.y + 10, 18, 18), 2, pin_blue, idx + 1, 10);
                try c.labelWeight(rect(pop.x + 34, pop.y + 9, pop.w - 110, 20), f.s.tr("Annotation", "引用批注"), 12, b.weight(600), c.palette.text, false);
                const rm_r = rect(pop.right() - 64, pop.y + 8, 54, 22);
                const rm = try c.control(b.keyId(pin_key, "rm"), rm_r, true);
                if (rm.hovered) try c.box(rm_r, 6, c.palette.danger_surface);
                try c.labelWeight(rm_r, f.s.tr("Remove", "移除"), 11.5, .medium, if (rm.hovered) c.palette.danger else c.palette.text_muted, true);
                if (rm.clicked) remove_id = ann.id;
                // Auto-height 3-line quote preview
                try c.box(rect(pop.x + 10, pop.y + 36, 2, q_h), 1, b.ui.theme.withAlpha(pin_blue, 0.75));
                for (qlines.lines.items[0..q_rows], 0..) |ln, li| {
                    try c.label(rect(pop.x + 18, pop.y + 38 + b.num(li) * q_lh, pop.w - 28, q_lh), ann.quote_text[ln.from..ln.to], 11.5, c.palette.text_muted, false);
                }
                if (st.note_editor == null) st.note_editor = try Editor.init(f.s.allocator, .{ .multiline = false });
                const ed = try w.textInput(c, b.keyId(pin_key, "note"), rect(pop.x + 10, pop.bottom() - 40, pop.w - 20, 30), &st.note_editor.?, .{
                    .placeholder = f.s.tr("Add a note (optional)…", "添加批注说明（可选）…"),
                });
                if (ed.changed) try st.updateNote(f.s.allocator, ann.id, st.note_editor.?.text());
                if (ed.submitted) st.active_pin_id = null;
            }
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
    try c.labelWeight(rect(r.x + 31, r.y + 10, @max(0, clear_r.x - r.x - 37), 22), title, 12.5, .medium, c.palette.text, false);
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

/// Paints the floating Liquid Glass selection action pill ("Add to conversation | Copy")
/// directly above selected text once the pointer drag releases, matching MyGo 1:1.
pub fn paintSelectionPill(f: *b.Frame) !void {
    const c = f.c;
    const st = &f.s.timeline.annotations;
    const pill_id = b.id("chat.sel.pill");
    const raw_sel = if (c.hasReadOnlySelection()) (try c.selectedText(c.temp())) orelse "" else "";
    const sel_text = std.mem.trim(u8, raw_sel, " \t\r\n");
    const sel_bounds = if (sel_text.len > 0) try c.selectionBounds(c.temp()) else null;
    const rev = c.selectionRevision();
    const show = !c.isSelecting() and
        !st.context_open and
        c.layout.focus_trap == null and
        sel_text.len > 0 and
        rev != st.dismissed_sel_revision and
        sel_bounds != null and
        !sel_bounds.?.intersect(f.s.content_rect).isEmpty();

    const trans = try w.CornerTransition.sample(c, pill_id, show) orelse return;
    const anchor_bounds = sel_bounds orelse return;
    const can_add = f.thread.ID.len > 0;
    const add_lbl = f.s.tr("Add to conversation", "添加到对话");
    const copy_lbl = f.s.tr("Copy", "复制");
    const add_w: f32 = if (can_add) 22 + @ceil(try b.textWidth(c, add_lbl, 12.5, b.weight(540))) else 0;
    const copy_w: f32 = 22 + @ceil(try b.textWidth(c, copy_lbl, 12.5, b.weight(540)));
    const pad: f32 = 3;
    const sep_w: f32 = if (can_add) 5 else 0;
    const pill_w = pad * 2 + add_w + sep_w + copy_w;
    const pill_h: f32 = 34;

    const min_x = c.viewport.x + 8;
    const max_x = @max(min_x, c.viewport.right() - pill_w - 8);
    const px = std.math.clamp(anchor_bounds.x + (anchor_bounds.w - pill_w) * 0.5, min_x, max_x);
    const above_y = anchor_bounds.y - pill_h - 8;
    const below_y = anchor_bounds.bottom() + 8;
    const clip_top = @max(c.viewport.y + 8, f.s.content_rect.y + 4);
    const py = if (above_y >= clip_top) above_y else std.math.clamp(below_y, c.viewport.y + 8, @max(c.viewport.y + 8, c.viewport.bottom() - pill_h - 8));
    const pill = rect(px, py, pill_w, pill_h);

    try c.pushOverlay(null, false);
    defer c.popOverlay();
    c.layer.topmost = true;
    c.layer.interactive = show;
    c.layer.keep_selection = true;

    const first_item = c.scene.items.items.len;
    const first_clip = c.scene.clips.items.len;

    // Frosted Liquid Glass selection capsule (full pill radius = h/2) matching GlassMenu & floating pills.
    const pill_rad = pill.h * 0.5;
    try b.ui.glass.paintOverlayGlass(c, pill, pill_rad, .dropdown);

    var x = pill.x + pad;
    if (can_add) {
        const add_r = rect(x, pill.y + pad, add_w, 28);
        const add_hit = try c.control(b.id("chat.sel.pill.add"), add_r, show);
        if (add_hit.hovered or (add_hit.focused and c.focus_visible)) {
            try b.ui.glass.paintLiquidMenuHighlight(c, add_r, add_r.h * 0.5, 0, 1);
        }
        try c.labelWeight(add_r, add_lbl, 12.5, b.weight(540), c.palette.text, true);
        if (add_hit.clicked) {
            var pin_x: f32 = 8;
            var pin_y: f32 = 6;
            const owner_key = if (st.sel_seen_serial == c.serial) st.sel_entry_key else 0;
            const owner_id = if (st.sel_seen_serial == c.serial) st.sel_entry_id.items else "";
            if (st.sel_seen_serial == c.serial) {
                if (try c.selectionAnchorEnd(c.temp())) |end_pt| {
                    pin_x = @max(4, end_pt.x - st.sel_row_rect.x + 6);
                    pin_y = @max(0, end_pt.y - st.sel_row_rect.y - 10);
                }
            }
            _ = try st.add(f.s.allocator, owner_id, owner_key, sel_text, "", pin_x, pin_y);
            st.dismissed_sel_revision = rev;
            _ = c.layout.setFocus(b.id("composer.editor"));
            c.requestFrame();
        }
        x += add_w;
        try c.box(rect(x + 2, pill.y + 9, 1, 16), 0.5, b.ui.theme.withAlpha(c.palette.text, if (c.palette.dark) 0.14 else 0.11));
        x += sep_w;
    }

    const copy_r = rect(x, pill.y + pad, copy_w, 28);
    const copy_hit = try c.control(b.id("chat.sel.pill.copy"), copy_r, show);
    if (copy_hit.hovered or (copy_hit.focused and c.focus_visible)) {
        try b.ui.glass.paintLiquidMenuHighlight(c, copy_r, copy_r.h * 0.5, 0, 1);
    }
    try c.labelWeight(copy_r, copy_lbl, 12.5, b.weight(540), c.palette.text, true);
    if (copy_hit.clicked) {
        try f.emit(.{ .copy_text = try c.temp().dupe(u8, sel_text) });
        st.dismissed_sel_revision = rev;
        c.requestFrame();
    }

    trans.apply(c, pill, anchor_bounds, first_item, first_clip);
}

fn canOpenWithDefault(link: []const u8) bool {
    if (link.len == 0 or std.mem.indexOfAny(u8, link, "\x00\r\n") != null) return false;
    for ([_][]const u8{ "https://", "http://", "mailto:" }) |prefix| {
        if (std.ascii.startsWithIgnoreCase(link, prefix)) return link.len > prefix.len;
    }
    return b.markdown_view.fileTarget(link) != null;
}

/// The link belongs to the clicked fragment, independent of any text selection.
pub fn paintContextMenu(f: *b.Frame) !void {
    const c = f.c;
    const st = &f.s.timeline.annotations;
    const menu_id = b.id("chat.ann.menu");
    if (c.hasModal()) st.context_open = false;
    if (!st.context_open and !w.popoverMounted(c, menu_id)) return;

    const Action = enum { open_external, reveal, add_to_chat, copy_sel, select_all, copy_full };
    var items_buf: [5]w.RichMenuItem = undefined;
    var actions_buf: [5]Action = undefined;
    var count: usize = 0;

    const copy_shortcut = if (@import("builtin").os.tag == .macos) "⌘C" else "Ctrl+C";
    const can_add = f.thread.ID.len > 0;
    const has_full = st.context_full_text.items.len > 0;

    if (st.context_link.items.len > 0) {
        items_buf[count] = .{
            .label = f.s.tr("Open with default app", "使用默认程序打开"),
            .icon = .external_link,
        };
        actions_buf[count] = .open_external;
        count += 1;
        if (b.markdown_view.fileTarget(st.context_link.items) != null) {
            items_buf[count] = .{
                .label = f.s.tr("Show in folder", "打开目录"),
                .icon = .folder_open,
            };
            actions_buf[count] = .reveal;
            count += 1;
        }
    }

    if (st.context_has_selection) {
        if (can_add) {
            items_buf[count] = .{ .label = f.s.tr("Add to conversation", "添加到对话"), .icon = .message_square, .separator_before = count > 0 };
            actions_buf[count] = .add_to_chat;
            count += 1;
        }
        items_buf[count] = .{
            .label = f.s.tr("Copy", "复制"),
            .icon = .copy,
            .shortcut = copy_shortcut,
            .separator_before = count > 0,
        };
        actions_buf[count] = .copy_sel;
        count += 1;

        if (has_full and !b.same(st.context_full_text.items, st.context_quote.items)) {
            items_buf[count] = .{
                .label = f.s.tr("Copy full text", "复制全文"),
                .icon = .file_text,
                .separator_before = true,
            };
            actions_buf[count] = .copy_full;
            count += 1;
        }
    } else {
        items_buf[count] = .{
            .label = f.s.tr("Copy", "复制"),
            .icon = .copy,
            .shortcut = copy_shortcut,
            .enabled = false,
            .separator_before = count > 0,
        };
        actions_buf[count] = .copy_sel;
        count += 1;

        items_buf[count] = .{
            .label = f.s.tr("Select all", "全选"),
            .icon = .list_checks,
            .enabled = st.context_first_block_id != 0 and st.context_last_block_id != 0,
        };
        actions_buf[count] = .select_all;
        count += 1;

        if (has_full) {
            items_buf[count] = .{
                .label = f.s.tr("Copy full text", "复制全文"),
                .icon = .file_text,
                .separator_before = true,
            };
            actions_buf[count] = .copy_full;
            count += 1;
        }
    }

    const choice = try w.richContextMenu(c, menu_id, st.context_anchor, items_buf[0..count], &st.context_open, .{
        .min_width = 184,
        .keep_selection = true,
        .opened_this_frame = st.context_opened_serial == c.serial,
    });
    if (!choice.changed or choice.index >= count) return;
    switch (actions_buf[choice.index]) {
        .open_external => try f.emit(.{ .open_external_link = try c.temp().dupe(u8, st.context_link.items) }),
        .reveal => try f.emit(.{ .reveal_link = try c.temp().dupe(u8, st.context_link.items) }),
        .add_to_chat => {
            var pin_x = st.context_rel_x;
            var pin_y = st.context_rel_y;
            if (try c.selectionAnchorEnd(c.temp())) |end_pt| {
                if (st.sel_seen_serial == c.serial and st.sel_entry_key == st.context_entry_key) {
                    pin_x = @max(4, end_pt.x - st.sel_row_rect.x + 6);
                    pin_y = @max(0, end_pt.y - st.sel_row_rect.y - 10);
                }
            }
            _ = try st.add(
                f.s.allocator,
                st.context_entry_id.items,
                st.context_entry_key,
                st.context_quote.items,
                "",
                pin_x,
                pin_y,
            );
            st.dismissed_sel_revision = c.selectionRevision();
            _ = c.layout.setFocus(b.id("composer.editor"));
            c.requestFrame();
        },
        .copy_sel => {
            try f.emit(.{ .copy_text = try c.temp().dupe(u8, st.context_quote.items) });
            st.dismissed_sel_revision = c.selectionRevision();
            c.requestFrame();
        },
        .select_all => {
            _ = c.selectBlockRange(st.context_first_block_id, st.context_last_block_id);
            c.requestFrame();
        },
        .copy_full => {
            try f.emit(.{ .copy_text = try c.temp().dupe(u8, st.context_full_text.items) });
            if (c.hasReadOnlySelection()) st.dismissed_sel_revision = c.selectionRevision();
            c.requestFrame();
        },
    }
}
