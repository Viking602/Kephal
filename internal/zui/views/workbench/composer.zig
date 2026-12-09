const std = @import("std");
const b = @import("mod.zig");
const w = b.w;
const rect = b.rect;
const models = @import("model_catalog.zig");
const picker = @import("model_picker.zig");
const marquee = @import("composer_marquee.zig");
const Editor = b.core.editor_core.EditorCore;
const A = std.mem.Allocator;
const Draft = struct {
    editor: Editor,
    files: std.ArrayList(b.p.Attachment) = .empty,
    storage: std.heap.ArenaAllocator,
    model_storage: std.heap.ArenaAllocator,
    effort_bytes: std.ArrayList(u8) = .empty,
    effort_pending: bool = false,
    hydrated: bool = false,
    model: ?b.Model = null,
    fn init(a: A, initial: []const u8) !Draft {
        var e = try Editor.init(a, .{});
        errdefer e.deinit();
        try e.setText(initial);
        e.moveDocEnd(false);
        return .{ .editor = e, .storage = .init(a), .model_storage = .init(a) };
    }
    fn setModel(d: *Draft, choice: b.Model) !void {
        var next = std.heap.ArenaAllocator.init(d.editor.allocator);
        errdefer next.deinit();
        const chosen = try copyModel(next.allocator(), choice);
        d.model_storage.deinit();
        d.model_storage = next;
        d.model = chosen;
    }
    fn deinit(d: *Draft) void {
        d.effort_bytes.deinit(d.editor.allocator);
        d.editor.deinit();
        d.storage.deinit();
        d.model_storage.deinit();
    }
};
const default_brands = [_][]const u8{ "gemini", "codex", "claude", "agy", "dim", "pi" };
pub fn modelKey(m: b.Model) u64 {
    return b.keyId(b.keyId(b.keyId(b.id("model"), models.canonical(m.runtime)), m.provider), m.model);
}
fn copyModel(a: A, m: b.Model) !b.Model {
    return .{ .runtime = try a.dupe(u8, m.runtime), .model = try a.dupe(u8, m.model), .provider = try a.dupe(u8, m.provider) };
}
fn copyFile(a: A, file: b.p.Attachment) !b.p.Attachment {
    var owned = file;
    inline for (.{ "id", "path", "name", "mimeType" }) |field| @field(owned, field) = try a.dupe(u8, @field(file, field));
    return owned;
}
pub const State = struct {
    marquee: marquee.MarqueeState = .{},
    drafts: std.AutoHashMapUnmanaged(u64, Draft) = .empty,
    current: ?u64 = null,
    search: Editor,
    model_list: b.core.virtual_list.VirtualList,
    favorites: std.AutoHashMapUnmanaged(u64, void) = .empty,
    picker_open: bool = false,
    effort_open: bool = false,
    effort_rect: b.R = .{},
    send_on_enter: bool = true,
    trigger_index: usize = 0,
    hidden_trigger: ?u64 = null,
    trigger_key: ?u64 = null,
    picker: picker.State,
    dock_rect: b.R = .{},
    editor_rect: b.R = .{},
    model_rect: b.R = .{},
    pub fn init(a: A) !State {
        var list = b.core.virtual_list.VirtualList.init(a);
        list.setEstimatedHeight(44);
        return .{ .search = try Editor.init(a, .{ .multiline = false }), .model_list = list, .picker = picker.State.init(a) };
    }
    pub fn deinit(s: *State, a: A) void {
        var iter = s.drafts.valueIterator();
        while (iter.next()) |d| d.deinit();
        s.drafts.deinit(a);
        s.search.deinit();
        s.model_list.deinit();
        s.picker.rail.deinit();
        s.picker.card_scroll.deinit();
        s.favorites.deinit(a);
    }
    pub fn bind(s: *State, f: *b.Frame) !void {
        f.thread_model = threadModel(f);
        const key = b.keyId(b.keyId(b.id("draft"), f.store.active_project), f.store.active_thread);
        if (!s.drafts.contains(key)) {
            var d = try Draft.init(f.s.allocator, f.thread.Draft);
            errdefer d.deinit();
            d.hydrated = f.thread.ID.len > 0;
            try s.drafts.put(f.s.allocator, key, d);
        }
        const draft_state = s.drafts.getPtr(key).?;
        if (!draft_state.hydrated and f.thread.ID.len > 0) {
            if (draft_state.editor.text().len == 0 and !draft_state.editor.canUndo()) {
                try draft_state.editor.setText(f.thread.Draft);
                draft_state.editor.moveDocEnd(false);
            }
            draft_state.hydrated = true;
        }
        if (draft_state.model) |m| if (modelKey(m) == modelKey(f.thread_model)) {
            draft_state.model = null;
        };
        if (draft_state.model == null and b.same(draft_state.effort_bytes.items, f.thread.Effort)) {
            draft_state.effort_pending = false;
            draft_state.effort_bytes.clearRetainingCapacity();
        }
        if (s.current == key) return;
        s.current = key;
        s.picker.row_effort = null;
        if (f.thread.Model.len != 0) s.picker.remember(modelKey(selection(f)));
        s.trigger_key = null;
        s.hidden_trigger = null;
        s.picker_open = false;
        s.effort_open = false;
    }
    pub fn draft(s: *State) *Draft {
        return s.drafts.getPtr(s.current.?).?;
    }
    /// Return a rejected submission to its original editor, preserving newer typing.
    pub fn restore(s: *State, allocator: A, project: []const u8, msg: b.p.TextParams) !void {
        const key = b.keyId(b.keyId(b.id("draft"), project), msg.ThreadID);
        if (!s.drafts.contains(key)) {
            var fresh = try Draft.init(allocator, "");
            errdefer fresh.deinit();
            try s.drafts.put(allocator, key, fresh);
        }
        const d = s.drafts.getPtr(key).?;
        const current = d.editor.text();
        if (current.len == 0) try d.editor.setText(msg.Text) else {
            const combined = try std.mem.join(allocator, "\n", &.{ msg.Text, current });
            defer allocator.free(combined);
            try d.editor.setText(combined);
        }
        const a = d.storage.allocator();
        for (msg.Attachments orelse &.{}) |file| try d.files.append(a, try copyFile(a, file));
        d.hydrated = true;
    }
    /// Called for a native file drop or a completed file-picker intent.
    pub fn addAttachment(s: *State, file: b.p.Attachment) !void {
        if (s.current == null) return error.NoActiveComposer;
        const d = s.draft();
        const a = d.storage.allocator();
        try d.files.append(a, try copyFile(a, file));
    }
};
fn threadModel(f: *b.Frame) b.Model {
    const runtime = models.canonical(b.fallback(f.thread.Runtime, b.fallback(f.project.DefaultRuntime, "codex")));
    var model = b.fallback(f.thread.Model, f.project.DefaultModel);
    if (model.len == 0) {
        if (f.store.settings) |state| if (state.value.settings.runtimes) |configs| if (configs.map.get(runtime)) |config| {
            model = config.model;
        };
    }
    // ProviderID also carries the native conversation ID on resumed threads.
    // A custom binding is established by catalog metadata or a qualified ID.
    var provider: []const u8 = "";
    if (f.store.settings) |state| for (state.value.settings.model_providers orelse &.{}) |p| {
        if (b.same(p.id, f.thread.ProviderID) or qualifiedBy(model, p.id)) {
            provider = p.id;
            break;
        }
    };
    if (provider.len == 0 or model.len == 0) for (f.s.runtimes) |rt| {
        if (!b.same(models.runtimeID(rt), runtime)) continue;
        const catalog = rt.Models orelse &.{};
        if (model.len == 0 and catalog.len > 0) {
            const default = for (catalog) |m| {
                if (m.is_default) break m;
            } else catalog[0];
            model = default.id;
            provider = default.custom_provider_id;
        }
        for (catalog) |m| {
            if (m.custom_provider_id.len > 0 and (b.same(m.custom_provider_id, f.thread.ProviderID) or b.same(m.id, model) and qualifiedBy(model, m.custom_provider_id))) {
                provider = m.custom_provider_id;
                break;
            }
        }
        break;
    };
    return .{ .runtime = runtime, .model = model, .provider = provider };
}

fn qualifiedBy(model: []const u8, provider: []const u8) bool {
    return provider.len > 0 and model.len > provider.len and model[provider.len] == '/' and std.mem.startsWith(u8, model, provider);
}

pub fn selection(f: *b.Frame) b.Model {
    return f.s.compose.draft().model orelse f.thread_model;
}
fn savedEffort(f: *b.Frame, row: models.Row) !?[]const u8 {
    const saved = f.thread.ModelEfforts orelse return null;
    const key = try std.fmt.allocPrint(f.c.temp(), "{s}/{s}", .{ row.choice.runtime, row.choice.model });
    return saved.map.get(key);
}

/// Preserve the automatic setting in the composer. The model card shows its
/// resolved concrete detent, including the built-in default ring.
pub fn composerEffort(f: *b.Frame, row: models.Row) []const u8 {
    const d = f.s.compose.draft();
    const configured = if (d.effort_pending) d.effort_bytes.items else blk: {
        if (d.model == null and f.thread.Effort.len != 0) break :blk f.thread.Effort;
        if (f.store.settings) |sets| if (sets.value.settings.runtimes) |rts| if (rts.map.get(row.choice.runtime)) |rt| break :blk rt.effort;
        break :blk "";
    };
    for (row.levels) |level| if (!models.isDefault(level) and b.same(level, configured)) return level;
    return "";
}

pub fn rowEffort(f: *b.Frame, row: models.Row) ![]const u8 {
    const d = f.s.compose.draft();
    const selected = row.matches(selection(f));
    if (selected and d.effort_pending) return row.effort(d.effort_bytes.items);
    if (selected and d.model == null and f.thread.Effort.len != 0) return row.effort(f.thread.Effort);
    if (try savedEffort(f, row)) |level| return row.effort(level);
    return row.effort(if (selected and f.thread.Model.len == 0) f.project.DefaultEffort else "");
}
pub fn bounds(f: *b.Frame, pane: b.R) b.R {
    const d = f.s.compose.draft();
    const width = b.columnWidth(pane);
    const metrics = d.editor.visualMetrics(1, 8, @intFromFloat(@max(1, (width - 44) / 8)), 20);
    var flow = b.image_lightbox.AttachmentLayout{ .area = rect(0, 0, width - 20, 0) };
    for (d.files.items) |file| _ = flow.next(f.s.images != null and b.image_lightbox.isImage(file));
    const chip_h = if (d.files.items.len != 0) flow.heightUsed() + 6 else 0;
    const bottom = @min(16, pane.h / 8);
    const height = @min(pane.h - bottom, @max(108, metrics.height + 80) + chip_h);
    return rect(pane.x + (pane.w - width) / 2, pane.bottom() - height - bottom, width, height);
}
fn submit(f: *b.Frame) !void {
    const d = f.s.compose.draft();
    if (d.editor.composition() != null) return;
    const src = std.mem.trim(u8, d.editor.text(), " \n\r\t");
    if (src.len == 0 and d.files.items.len == 0) return;
    const a = f.c.temp();
    const files = try a.alloc(b.p.Attachment, d.files.items.len);
    for (files, d.files.items) |*dst, file| dst.* = try copyFile(a, file);
    const msg = b.p.TextParams{ .ThreadID = f.store.active_thread, .RunID = if (f.run) |run| run.ID else "", .Text = try a.dupe(u8, src), .Attachments = if (files.len > 0) files else null };
    try f.emit(if (f.run != null) .{ .steer_run = msg } else .{ .send_message = msg });
    try d.editor.setText("");
    d.files = .empty;
    _ = d.storage.reset(.free_all);
    d.hydrated = true;
    f.c.requestFrame();
}
const Choice = struct {
    name: []const u8,
    description: []const u8,
    kind: enum { agent, file, command },
    icon: w.IconId = .slash,
};
fn addChoice(a: A, items: *std.ArrayList(Choice), choice: Choice, query: []const u8) !void {
    if (choice.name.len == 0 or !b.contains(choice.name, query)) return;
    for (items.items) |existing| if (b.same(existing.name, choice.name)) return;
    try items.append(a, choice);
}
fn candidates(f: *b.Frame, tr: b.core.editor_core.Trigger) ![]const Choice {
    var items: std.ArrayList(Choice) = .empty;
    const a = f.c.temp();
    if (tr.kind == .mention) {
        const tag = f.s.tr("Agent", "智能体");
        for (default_brands) |rt| try addChoice(a, &items, .{ .name = rt, .description = tag, .kind = .agent }, tr.query);
        for (f.s.runtimes) |rt| try addChoice(a, &items, .{ .name = models.runtimeID(rt), .description = tag, .kind = .agent }, tr.query);
        for (f.s.mention_files) |path| if (b.contains(path, tr.query)) try items.append(a, .{ .name = path, .description = f.s.tr("File", "文件"), .kind = .file });
    } else {
        for (f.s.runtimes) |rt| if (b.same(models.runtimeID(rt), selection(f).runtime)) for (rt.Commands orelse &.{}) |cmd|
            try addChoice(a, &items, .{ .name = std.mem.trimStart(u8, cmd.name, "/"), .description = b.fallback(cmd.description, cmd.argumentHint), .kind = .command }, tr.query);
        const builtins = [_]Choice{
            .{ .name = "plan", .description = f.s.tr("Create an execution plan", "制定执行计划"), .kind = .command, .icon = .list_checks },
            .{ .name = "review", .description = f.s.tr("Review the changes", "审查代码变更"), .kind = .command, .icon = .file_diff },
            .{ .name = "compact", .description = f.s.tr("Summarize this conversation", "压缩当前对话"), .kind = .command, .icon = .layers },
            .{ .name = "help", .description = f.s.tr("Show available commands", "查看可用命令"), .kind = .command, .icon = .circle_help },
        };
        for (builtins) |cmd| try addChoice(a, &items, cmd, tr.query);
    }
    return items.items;
}
fn triggerStamp(tr: b.core.editor_core.Trigger) u64 {
    return b.keyId(w.childId(@backingInt(tr.kind), tr.range.start), tr.query);
}
fn acceptTrigger(f: *b.Frame, tr: b.core.editor_core.Trigger, name: []const u8) !void {
    const e = &f.s.compose.draft().editor;
    const value = try std.fmt.allocPrint(f.c.temp(), "{s}{s} ", .{ if (tr.kind == .mention) "@" else "/", name });
    e.setSelection(tr.range.start, tr.range.end);
    try e.insertText(value);
    f.s.compose.trigger_index = 0;
    _ = f.c.layout.setFocus(b.id("composer.editor"));
    f.c.requestFrame();
}
fn intercept(f: *b.Frame, k: w.Key, mods: w.Mods) !bool {
    const s = &f.s.compose;
    const e = &s.draft().editor;
    if (e.composition() != null) return false;
    if (e.activeTrigger()) |tr| {
        const stamp = triggerStamp(tr);
        if (s.hidden_trigger != stamp) {
            const opts = try candidates(f, tr);
            if (opts.len > 0) {
                if (s.trigger_key != stamp) {
                    s.trigger_index = 0;
                    s.trigger_key = stamp;
                }
                const i = @min(s.trigger_index, opts.len - 1);
                switch (k) {
                    .escape => s.hidden_trigger = stamp,
                    .up => s.trigger_index = (i + opts.len - 1) % opts.len,
                    .down => s.trigger_index = (i + 1) % opts.len,
                    .enter, .tab => if (!mods.ctrl and !mods.shift and !mods.alt) {
                        try acceptTrigger(f, tr, opts[i].name);
                        return true;
                    } else if (k == .enter and mods.ctrl) {
                        try submit(f);
                        return true;
                    } else return false,
                    else => return false,
                }
                return true;
            }
        }
    }
    if (k == .enter and !mods.shift and (mods.ctrl or s.send_on_enter)) {
        try submit(f);
        return true;
    }
    return false;
}
fn textArea(f: *b.Frame, r: b.R) !void {
    const c = f.c;
    const s = &f.s.compose;
    const routed = c.events.items;
    defer c.events.items = routed;
    const editor_id = b.id("composer.editor");
    const options = w.EditorOptions{ .borderless = true, .placeholder = f.s.tr("Message the agent...", "给智能体发送消息…") };
    // Native callbacks can batch text, IME and Enter before a paint. Apply the
    // preceding editor events before interpreting each shortcut. Discard the
    // intermediate drawing layer and publish a single final editor and hit.
    var start: usize = 0;
    for (routed, 0..) |ev, i| {
        if (ev.target != editor_id or ev.input != .key) continue;
        const k = ev.input.key;
        if (k.code != .enter and k.code != .tab and k.code != .escape and k.code != .up and k.code != .down) continue;
        if (i > start) {
            const parent = c.layer;
            try c.pushOverlay(null, false);
            defer {
                c.popOverlay();
                _ = parent.children.pop();
            }
            c.events.items = routed[start..i];
            _ = try w.textArea(c, editor_id, r, &s.draft().editor, options);
        }
        start = if (try intercept(f, k.code, k.mods)) i + 1 else i;
    }
    c.events.items = routed[start..];
    const result = try w.textArea(c, editor_id, r, &s.draft().editor, options);
    if (result.changed) c.requestFrame();
}
fn mentionMenu(f: *b.Frame, anchor: b.R) !void {
    const c = f.c;
    const s = &f.s.compose;
    const tr = s.draft().editor.activeTrigger() orelse {
        s.hidden_trigger = null;
        s.trigger_key = null;
        return;
    };
    const stamp = triggerStamp(tr);
    if (s.hidden_trigger == stamp or s.picker_open or s.effort_open) return;
    const opts = try candidates(f, tr);
    if (opts.len == 0) return;
    const menu_key = b.id("composer.suggestions");
    var choosing = false;
    for (c.events.items) |ev| if (ev.clicked) {
        for (0..opts.len) |i| if (ev.target == w.childId(menu_key, i)) {
            choosing = true;
            break;
        };
    };
    if (c.layout.focused != b.id("composer.editor") and !choosing) return;
    if (s.trigger_key != stamp) {
        s.trigger_index = 0;
        s.trigger_key = stamp;
    }
    const index = @min(s.trigger_index, opts.len - 1);
    c.completion_editor = b.id("composer.editor");
    const available = @max(anchor.y - c.viewport.y, c.viewport.bottom() - anchor.bottom());
    const available_rows: usize = @intFromFloat(@max(1, @floor((available - 40) / 36)));
    const n = @min(6, opts.len, available_rows);
    const first = index -| (n - 1);
    const h = 32 + b.num(n) * 36;
    const menu = w.placePopover(c.viewport, anchor, @min(400, anchor.w), h);
    try c.pushOverlay(null, false);
    defer c.popOverlay();
    try w.glassCard(c, menu, .{});
    for (opts[first .. first + n], first..) |choice, i| {
        const row = rect(menu.x + 4, menu.y + 4 + 36 * b.num(i - first), menu.w - 8, 36);
        const hit = try c.control(w.childId(menu_key, i), row, true);
        if (i == index or hit.hovered) try c.box(row, 8, if (i == index) c.palette.accent_surface else c.palette.surface_hover);
        const mark = rect(row.x + 9, row.y + 9, 18, 18);
        switch (choice.kind) {
            .agent => try c.runtimeBrand(choice.name, mark, null),
            .file => try c.fileIcon(choice.name, mark),
            .command => try c.icon(choice.icon, mark, c.palette.accent),
        }
        const label = try std.fmt.allocPrint(c.temp(), "{s}{s}", .{ if (tr.kind == .mention) "@" else "/", choice.name });
        const label_w = @min(row.w * (if (choice.kind == .command) @as(f32, 0.46) else 0.74), 2 + try b.textWidth(c, label, 13, .semibold));
        try c.labelWeight(rect(mark.right() + 8, row.y, label_w, row.h), label, 13, .semibold, c.palette.text, false);
        const x = mark.right() + 16 + label_w;
        try c.labelStyled(rect(x, row.y, @max(0, row.right() - x - 8), row.h), choice.description, .{ .px = 12, .color = c.palette.text_muted, .align_x = if (choice.kind == .command) .left else .right });
        if (hit.clicked) try acceptTrigger(f, tr, choice.name);
    }
    try c.label(rect(menu.x + 12, menu.bottom() - 25, menu.w - 24, 22), "↑↓ · Enter/Tab · Esc", 11, c.palette.text_muted, false);
}
pub fn selectRow(f: *b.Frame, row: models.Row, explicit_effort: ?[]const u8) !void {
    const s = &f.s.compose;
    const changing = !row.matches(selection(f));
    const inherited = (try savedEffort(f, row)) orelse b.fallback(s.draft().effort_bytes.items, f.thread.Effort);
    const level = explicit_effort orelse try rowEffort(f, row);
    const set_level = explicit_effort != null or (changing and inherited.len != 0 and level.len != 0 and !b.same(inherited, level));
    if (changing) {
        try s.draft().setModel(row.choice);
        s.draft().effort_bytes.clearRetainingCapacity();
        s.draft().effort_pending = false;
    }
    s.picker.remember(modelKey(row.choice));
    try f.emit(.{ .select_model = row.choice });
    if (set_level) try chooseEffort(f, level);
    f.c.requestFrame();
}

pub fn chooseEffort(f: *b.Frame, level: []const u8) !void {
    const d = f.s.compose.draft();
    const owned = try f.c.temp().dupe(u8, level);
    try d.effort_bytes.ensureTotalCapacity(f.s.allocator, owned.len);
    d.effort_bytes.clearRetainingCapacity();
    d.effort_bytes.appendSliceAssumeCapacity(owned);
    d.effort_pending = true;
    try f.emit(.{ .select_effort = owned });
    f.c.requestFrame();
}
pub fn paint(f: *b.Frame, r: b.R) !void {
    const c = f.c;
    const s = &f.s.compose;
    const d = s.draft();
    s.dock_rect = r;
    try c.region(b.id("composer.dock"), r, false, .default);
    try b.ui.glass.paintFloatingGlass(c, r, 20, true);
    try marquee.paint(f, r, 20, &s.marquee, c.layout.focused == b.id("composer.editor"), f.run != null);
    var flow = b.image_lightbox.AttachmentLayout{ .area = rect(r.x + 10, r.y + 8, r.w - 20, 0) };
    var removal: ?usize = null;
    for (d.files.items, 0..) |file, i| {
        const image = f.s.images != null and b.image_lightbox.isImage(file);
        const chip = flow.next(image);
        const key = w.childId(b.id("attachment"), i);
        if (image) {
            try b.image_lightbox.attachmentThumbnail(f, key, chip, file);
            const close = rect(chip.right() - 15, chip.y - 2, 17, 17);
            const hit = try c.control(b.keyId(key, "remove"), close, true);
            try c.border(close, 8.5, c.palette.panel_opaque, c.palette.border_subtle, 1);
            try c.icon(.x, close.inset(.all(3)), if (hit.hovered) c.palette.danger else c.palette.text);
            if (hit.clicked) removal = i;
        } else if ((try w.button(c, key, chip, .{ .label = b.fallback(file.name, file.path), .mark = .{ .file = b.fallback(file.path, file.name) }, .trailing = .x, .variant = .accent_pill })).clicked) removal = i;
    }
    const top = r.y + 10 + (if (d.files.items.len > 0) flow.heightUsed() + 6 else 0);
    if (removal) |i| {
        _ = d.files.orderedRemove(i);
        if (d.files.items.len == 0) {
            d.files = .empty;
            _ = d.storage.reset(.free_all);
        }
        c.requestFrame();
    }
    s.editor_rect = rect(r.x + 10, top, r.w - 20, r.bottom() - top - 49);
    try textArea(f, s.editor_rect);
    if (c.events.items.len != 0 and bounds(f, f.s.content_rect).h != r.h) c.requestFrame();
    const y = r.bottom() - 39;
    if ((try w.iconButton(c, b.id("attachments.add"), rect(r.x + 10, y, 30, 30), .plus, .{ .pill = true, .tooltip = f.s.tr("Attach files", "添加附件") })).clicked) try f.emit(.pick_attachments);
    const selected = selection(f);
    const full_catalog = s.picker_open;
    const catalog = try models.Catalog.init(f, selected, full_catalog);
    const current = catalog.find(selected);
    const label = if (current) |row| row.label else models.runtimeName(selected.runtime);
    const level = if (current) |row| composerEffort(f, row) else "";
    const effort_label = models.effortLabel(f.s, level);
    const actions_left = r.right() - (if (f.run != null) @as(f32, 88) else 48);
    const model_x = r.x + 44;
    const available = @max(0, actions_left - model_x - 5);
    const has_effort = current != null and current.?.levels.len >= 2;
    const effort_text = try b.textWidth(c, effort_label, 11.5, .semibold);
    const effort_w = if (has_effort) @min(available * 0.55, effort_text + 46) else 0;
    const natural = 54 + try b.textWidth(c, label, 13.5, .semibold);
    const compact = available < effort_w + 65;
    const model_w = @min(natural, @max(0, available - effort_w - 4));
    s.model_rect = rect(model_x, y + 1, model_w, 28);
    const model_key = b.id("model.open");
    const open = try c.control(model_key, s.model_rect, true);
    const pill = s.model_rect;
    try c.border(pill, 15, if (open.hovered) c.palette.surface_hover else c.palette.surface, if (open.focused) c.palette.focus else c.palette.border_subtle, 1 / c.scale);
    if (pill.w >= 22) {
        const mark = rect(pill.x + 7, y + 6, 18, 18);
        if (selected.model.len == 0) {
            try c.runtimeBrand(selected.runtime, mark, null);
        } else if (current) |row| {
            try c.brandSlug(row.brandSlug(), mark, null);
        } else try c.modelBrand(selected.runtime, selected.model, mark, null);
    }
    if (compact and open.hovered and c.now - c.hover_since >= 0.5) try w.tooltip(c, pill, label);
    if (!compact) {
        try c.labelWeight(rect(pill.x + 32, y, pill.w - 52, 30), label, 13.5, .semibold, c.palette.text, false);
        try c.icon(.chevron_down, rect(pill.right() - 19, y + 9, 13, 13), c.palette.icon_muted);
    }
    var toggle_picker = open.clicked;
    for (c.events.items) |ev| {
        if (ev.input == .key and ev.input.key.mods.ctrl and @backingInt(ev.input.key.code) == 'M' and
            (c.layout.focus_trap == null or (s.picker_open and !c.scheduler.modal_occludes_workbench)))
            toggle_picker = true;
    }
    if (toggle_picker) {
        s.picker_open = !s.picker_open;
        s.effort_open = false;
        s.picker.row_effort = null;
        if (s.picker_open) {
            try s.search.setText("");
            s.picker.filter = b.id("rail.all");
            s.picker.reveal_selected = true;
            s.model_list.scrollTo(0);
        }
    }
    if (has_effort) {
        const er = rect(pill.right() + 4, pill.y, effort_w, pill.h);
        s.effort_rect = er;
        const v = try c.control(b.id("composer.effort"), er, true);
        if (v.clicked) {
            s.effort_open = !s.effort_open;
            s.picker_open = false;
        }
        const tinted = level.len != 0 and !b.same(level, "default");
        const ink = if (b.same(level, "ultra")) b.ui.theme.hex(if (c.palette.dark) 0xf472b6 else 0xbe185d) else if (tinted) c.palette.accent else c.palette.text_muted;
        try c.border(er, 14, if (v.hovered) c.palette.surface_hover else if (tinted) b.ui.theme.withAlpha(ink, 0.12) else c.palette.surface, if (v.focused and c.focus_visible) c.palette.focus else if (tinted) b.ui.theme.withAlpha(ink, 0.35) else c.palette.border_subtle, 1 / c.scale);
        if (er.w >= 20) try b.ui.kubai_motion.paintIcon(c, .brain, rect(er.x + 7, er.y + 7.5, 13, 13), 0, .{ .primary = ink, .secondary = ink, .tint = b.ui.theme.withAlpha(ink, 0.14) }, 1, false);
        if (er.w >= 43) {
            try c.labelWeight(rect(er.x + 24, er.y, er.w - 42, er.h), effort_label, 11.5, .semibold, ink, false);
            try c.icon(if (s.effort_open) .chevron_up else .chevron_down, rect(er.right() - 17, er.y + 8, 12, 12), ink);
        }
        if (s.effort_open) try picker.effortMenu(f, current.?, s.effort_rect);
    } else {
        s.effort_open = false;
        s.effort_rect = .{};
    }
    const ready = std.mem.trim(u8, d.editor.text(), " \t\r\n").len > 0 or d.files.items.len > 0;
    const send = rect(r.right() - if (f.run != null) @as(f32, 83) else 46, y - 1, 34, 32);
    const v = try c.control(b.id("send"), send, ready);
    if (ready) {
        const q = c.pixels(send);
        try c.scene.gradient(q, 14 * c.scale, false, .{ q[0], q[1], q[0] + q[2], q[1] + q[3] }, &.{ .{ .at = 0, .color = c.palette.send_grad[0] }, .{ .at = 1, .color = c.palette.send_grad[1] } });
    } else try c.box(send, 14, c.palette.surface);
    try c.icon(if (f.run != null) .corner_down_right else .arrow_up, send.inset(.all(7)), if (ready) c.palette.primary_fg else c.palette.text_subtle);
    if (v.focused) try c.border(send, 14, @splat(0), c.palette.focus, 1.5);
    if (v.clicked) try submit(f);
    if (f.run) |run| if ((try w.button(c, b.id("stop"), rect(r.right() - 43, y - 1, 32, 32), .{ .leading = .stop, .variant = .danger })).clicked) try f.emit(.{ .cancel_run = .{ .RunID = run.ID } });
    try mentionMenu(f, r);
    if (s.picker_open) try picker.paint(f, if (full_catalog) catalog else try models.Catalog.init(f, selected, true));
}
