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
    anchor_x: f32 = 8,
    anchor_y: f32 = 6,

    pub fn deinit(self: *Annotation, a: A) void {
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
        if (self.note_editor) |*ed| ed.deinit();
        self.context_entry_id.deinit(a);
        self.context_quote.deinit(a);
        self.* = .{};
    }

    pub fn clear(self: *AnnotationState, a: A) void {
        for (self.items.items) |*item| item.deinit(a);
        self.items.clearRetainingCapacity();
        self.active_pin_id = null;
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
        const px = row_rect.x + std.math.clamp(ann.anchor_x, 4, @max(4, row_rect.w - 26));
        const py = row_rect.y + std.math.clamp(ann.anchor_y, 2, @max(2, row_rect.h - 24));
        const pin_r = rect(px, py, 20, 20);
        const pin_key = b.keyId(b.id("ann.pin"), std.mem.asBytes(&ann.id));
        const hit = try c.control(pin_key, pin_r, true);
        const is_open = st.active_pin_id == ann.id;
        try c.box(pin_r, 10, if (hit.hovered or is_open) pin_blue_hover else pin_blue);
        const num_lbl = try std.fmt.allocPrint(c.temp(), "{d}", .{idx + 1});
        try c.labelWeight(pin_r, num_lbl, 10.5, .bold, .{ 1, 1, 1, 1 }, true);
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
            const pop = w.placePopover(c.viewport, pin_r, 290, 128);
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

/// Height needed for the composer annotation strip (0 when empty).
pub fn stripHeight(st: *const AnnotationState) f32 {
    return if (st.items.items.len > 0) 32 else 0;
}

/// Paints the removable annotation chips strip inside the composer above the editor.
pub fn paintComposerStrip(f: *b.Frame, r: b.R) !void {
    const c = f.c;
    const st = &f.s.timeline.annotations;
    if (st.items.items.len == 0 or r.isEmpty()) return;

    const pin_blue = b.ui.theme.hex(0x0A84FF);
    const clear_lbl = f.s.tr("Clear", "清空");
    const clear_w = 14 + try b.textWidth(c, clear_lbl, 11, .medium);
    const clear_r = rect(r.right() - clear_w, r.y + 3, clear_w, 24);
    const clear_hit = try c.control(b.id("ann.strip.clear"), clear_r, true);
    if (clear_hit.hovered or clear_hit.focused) try c.box(clear_r, 6, c.palette.danger_surface);
    try c.labelWeight(clear_r, clear_lbl, 11, .medium, if (clear_hit.hovered) c.palette.danger else c.palette.text_subtle, true);
    if (clear_hit.clicked) {
        st.clear(f.s.allocator);
        c.requestFrame();
        return;
    }

    var x = r.x;
    const max_x = clear_r.x - 6;
    var remove_id: ?u64 = null;
    for (st.items.items, 0..) |ann, i| {
        if (x + 48 > max_x) break;
        const snippet = if (ann.quote_text.len > 28) ann.quote_text[0..28] else ann.quote_text;
        const lbl = try std.fmt.allocPrint(c.temp(), "{d} · {s}", .{ i + 1, snippet });
        const chip_w = @min(max_x - x, @min(190, 34 + try b.textWidth(c, lbl, 11.5, .medium)));
        const chip = rect(x, r.y + 3, chip_w, 24);
        const key = b.keyId(b.id("ann.chip"), std.mem.asBytes(&ann.id));
        const rm_r = rect(chip.right() - 20, chip.y + 3, 18, 18);
        const rm_hit = try c.control(b.keyId(key, "x"), rm_r, true);
        const chip_hit = try c.control(key, rect(chip.x, chip.y, @max(0, chip.w - 20), chip.h), true);
        try c.border(chip, 12, if (chip_hit.hovered) c.palette.surface_hover else b.ui.theme.withAlpha(pin_blue, 0.12), b.ui.theme.withAlpha(pin_blue, 0.35), 1);
        try c.labelWeight(rect(chip.x + 8, chip.y, @max(0, chip.w - 28), chip.h), lbl, 11.5, .medium, c.palette.text, false);
        try c.icon(.x, rm_r.inset(.all(3)), if (rm_hit.hovered) c.palette.danger else c.palette.text_muted);
        if (rm_hit.clicked) remove_id = ann.id;
        if (chip_hit.clicked) {
            st.active_pin_id = if (st.active_pin_id == ann.id) null else ann.id;
            c.requestFrame();
        }
        x += chip_w + 6;
    }
    if (remove_id) |rid| {
        _ = st.remove(f.s.allocator, rid);
        c.requestFrame();
    }
}

/// Paints the message right-click context menu ("Quote & Annotate", "Copy").
pub fn paintContextMenu(f: *b.Frame) !void {
    const st = &f.s.timeline.annotations;
    if (!st.context_open) return;
    const choice = try w.contextMenu(
        f.c,
        b.id("chat.ann.menu"),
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
